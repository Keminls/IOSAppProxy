//
//  YTPProbe.m
//  后台自检：计数器心跳 + 并发隧道探测。
//
//  设计取舍：
//  1. 只在「代理已启用且 Hook 范围不为关闭」时跑，否则纯属浪费；
//  2. 心跳按「起步密、后期疏」的节奏，全程约 10 分钟就停 —— 用户不可能
//     永远开着 App，日志轮转只有 512 KB，写太多会把有用的东西挤掉；
//  3. 并发探测分别打「疑似目标」和「已知正常目标」，两者的差异比绝对值
//     更有信息量：只有 x.com 慢，说明慢在上游按域名选路，不在我们这层。
//

#import "YTPProbe.h"

#import "YTPHookConfig.h"
#import "YTPGestureController.h"
#import "YTPLocalProxy.h"
#import "YTPLog.h"
#import "YTPMediaRelay.h"
#import "YTPRuntime.h"
#import "YTPSessionProxy.h"
#import "YTPTunnel.h"

#import <dispatch/dispatch.h>
#import <pthread.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/qos.h>

// 并发探测的两个目标：都是中性的连通性端点（只做 TLS 握手，不发应用层数据），
// 不绑任何具体 App。两条的差异比绝对值更有信息量：
// 只有一条慢，说明慢在上游按域名选路，不在我们这层。
#define YTP_PROBE_HOST_BAD   "cp.cloudflare.com"
#define YTP_PROBE_PORT_BAD   443
#define YTP_PROBE_HOST_GOOD  "www.gstatic.com"
#define YTP_PROBE_PORT_GOOD  443

// 单条探测超时。给到 15 秒：既是「60 秒卡顿」的采样窗口下限，
// 又不至于让一轮探测把后台线程占太久。
#define YTP_PROBE_TIMEOUT    15.0

// 每轮并发条数。3 条足够看出「一慢全慢」还是「只慢一条」，
// 又不至于让上游觉得被扫。
#define YTP_PROBE_BURST      3

static dispatch_queue_t ytp_probe_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.iosappproxy.probe", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

#pragma mark - 并发探测

typedef struct {
    double minMs;
    double maxMs;
    double sumMs;
    int    ok;
    int    fail;
    char   firstErr[96];
} ytp_probe_result;

/// 同时发 YTP_PROBE_BURST 条「连代理 + 握手到 host:port」，统计快慢分布。
static void ytp_probe_burst(const ytp_hook_config *cfg,
                            const char *host, uint16_t port,
                            ytp_probe_result *out) {
    memset(out, 0, sizeof(*out));
    out->minMs = -1.0;
    out->maxMs = -1.0;

    double *ms   = (double *)calloc(YTP_PROBE_BURST, sizeof(double));
    char   *errs = (char *)calloc(YTP_PROBE_BURST, 96);
    if (!ms || !errs) { free(ms); free(errs); return; }

    // -2 表示「线程没跑起来」，和「跑起来但失败」(-1) 区分开
    for (int i = 0; i < YTP_PROBE_BURST; i++) ms[i] = -2.0;

    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t global = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);

    for (int i = 0; i < YTP_PROBE_BURST; i++) {
        dispatch_group_async(group, global, ^{
            char e[96] = {0};
            double v = YTPProbeOnce(cfg->host, cfg->port, cfg->type,
                                    host, port, YTP_PROBE_TIMEOUT,
                                    e, sizeof(e));
            ms[i] = v;
            if (v < 0) snprintf(errs + i * 96, 96, "%s", e[0] ? e : "?");
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);

    for (int i = 0; i < YTP_PROBE_BURST; i++) {
        if (ms[i] >= 0) {
            out->ok++;
            out->sumMs += ms[i];
            if (out->minMs < 0 || ms[i] < out->minMs) out->minMs = ms[i];
            if (out->maxMs < 0 || ms[i] > out->maxMs) out->maxMs = ms[i];
        } else {
            out->fail++;
            if (out->firstErr[0] == '\0') {
                // errs 是一整块 calloc 出来的缓冲区，按 96 字节一条切；
                // 写 errs[i] 拿到的是 char 而不是字符串（编译告警指的就是这里）。
                snprintf(out->firstErr, sizeof(out->firstErr), "%s",
                         ms[i] == -2.0 ? "thread not run" : (errs + i * 96));
            }
        }
    }

    free(ms);
    free(errs);
}

/// 打一行探测结果，并在「快慢差距悬殊」时给出明确结论。
static void ytp_probe_report(const char *label, const char *host, uint16_t port,
                             const ytp_probe_result *r) {
    if (r->ok == 0 && r->fail == 0) {
        YTPLogLine("probe: %s %s:%u 一条都没跑起来", label, host, (unsigned int)port);
        return;
    }

    if (r->fail == 0) {
        YTPLogDebug("probe: %s %s:%u 并发 %d 条全通，最小 %.0f / 平均 %.0f / 最大 %.0f ms",
                   label, host, (unsigned int)port, r->ok,
                   r->minMs, r->sumMs / (double)r->ok, r->maxMs);
    } else {
        YTPLogDebug("probe: %s %s:%u 成功 %d 失败 %d，最小 %.0f / 最大 %.0f ms，首个失败原因=%s",
                   label, host, (unsigned int)port, r->ok, r->fail,
                   r->minMs, r->maxMs, r->firstErr[0] ? r->firstErr : "?");
    }

    // 慢的一条比快的一条大 5 倍、且绝对值超过 2 秒 —— 这就是「串行化」的指纹：
    // 同一时刻发出的请求本不该差这么多。
    if (r->ok >= 2 && r->maxMs > 2000 && r->minMs > 0 &&
        r->maxMs > r->minMs * 5.0) {
        YTPLogLine("probe: ⚠️ %s 同一批里最慢是最快的 %.1f 倍（%.0f vs %.0f ms）"
                   " —— 隧道建立被串行化，或上游按连接排队",
                   host, r->maxMs / MAX(r->minMs, 1.0), r->maxMs, r->minMs);
    }
}

#pragma mark - 端到端自检（真实 HTTPS）

// 前面那个 YTPProbeOnce 只能证明「到代理的 CONNECT 握手通」，证明不了
// 「数据能不能真的流过去」。而用户遇到的恰恰是后者：握手 90 ms，页面照样白屏。
// 所以这里直接用 NSURLSession 发一条真实 HTTPS 请求 —— 和 X 走的完全是
// 同一条路（CFNetwork + 同一份代理字典），再用 task metrics 把时间拆开：
// DNS / 连接 / TLS / 首包，哪一段炸了一眼就能看到。

typedef struct {
    int    ok;          // 1 = 拿到响应
    int    status;
    double totalMs;
    double dnsMs;       // -1 表示该阶段没记录
    double connMs;
    double tlsMs;
    double ttfbMs;
    char   err[160];
    char   proto[16];
    char   body[512];   // 前 511 字节，用来解析 trace 这类纯文本接口
} ytp_http_result;

@interface YTPProbeHTTPDelegate : NSObject <NSURLSessionTaskDelegate>
@property (nonatomic, strong) NSURLSessionTaskMetrics *metrics;
@end

@implementation YTPProbeHTTPDelegate
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didFinishCollectingMetrics:(NSURLSessionTaskMetrics *)metrics {
    self.metrics = metrics;
}
@end

static void ytp_http_get(NSString *url, NSDictionary *proxy,
                         NSTimeInterval timeout, ytp_http_result *out) {
    memset(out, 0, sizeof(*out));
    out->dnsMs = out->connMs = out->tlsMs = out->ttfbMs = -1.0;
    snprintf(out->proto, sizeof(out->proto), "?");

    NSURLSessionConfiguration *c = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    if (proxy) c.connectionProxyDictionary = proxy;
    c.timeoutIntervalForRequest  = timeout;
    c.timeoutIntervalForResource = timeout;
    c.waitsForConnectivity       = NO;
    c.requestCachePolicy         = NSURLRequestReloadIgnoringLocalCacheData;

    YTPProbeHTTPDelegate *del = [YTPProbeHTTPDelegate new];
    NSOperationQueue *q = [NSOperationQueue new];
    q.maxConcurrentOperationCount = 1;

    NSURLSession *session = [NSURLSession sessionWithConfiguration:c
                                                          delegate:del
                                                     delegateQueue:q];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSInteger status = 0;
    __block NSError  *gerr   = nil;
    __block NSData   *payload = nil;

    NSURLRequest *req = [NSURLRequest requestWithURL:[NSURL URLWithString:url]
                                         cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                     timeoutInterval:timeout];

    NSTimeInterval begin = [NSDate timeIntervalSinceReferenceDate];
    [[session dataTaskWithRequest:req
                completionHandler:^(NSData *data, NSURLResponse *resp, NSError *e) {
        if ([resp isKindOfClass:[NSHTTPURLResponse class]]) {
            status = [(NSHTTPURLResponse *)resp statusCode];
        }
        payload = data;
        gerr = e;
        dispatch_semaphore_signal(sem);
    }] resume];

    // 多等 3 秒兜底：CFNetwork 自己也会超时，但别让自检卡死在这个线程上
    long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
                                    (int64_t)((timeout + 3.0) * NSEC_PER_SEC)));
    out->totalMs = ([NSDate timeIntervalSinceReferenceDate] - begin) * 1000.0;

    if (waited != 0) {
        snprintf(out->err, sizeof(out->err), "整体超时（>%.0f 秒）", timeout);
    } else if (gerr) {
        snprintf(out->err, sizeof(out->err), "%s（code=%ld）",
                 gerr.localizedDescription.UTF8String ?: "?",
                 (long)gerr.code);
    } else {
        out->ok = 1;
        out->status = (int)status;
        if (payload.length > 0) {
            NSUInteger n = MIN(payload.length, sizeof(out->body) - 1);
            memcpy(out->body, payload.bytes, n);
            out->body[n] = '\0';
        }
    }

    NSURLSessionTaskTransactionMetrics *tm = del.metrics.transactionMetrics.lastObject;
    if (tm) {
        if (tm.domainLookupStartDate && tm.domainLookupEndDate) {
            out->dnsMs = [tm.domainLookupEndDate timeIntervalSinceDate:tm.domainLookupStartDate] * 1000.0;
        }
        if (tm.connectStartDate && tm.connectEndDate) {
            out->connMs = [tm.connectEndDate timeIntervalSinceDate:tm.connectStartDate] * 1000.0;
        }
        if (tm.secureConnectionStartDate && tm.secureConnectionEndDate) {
            out->tlsMs = [tm.secureConnectionEndDate timeIntervalSinceDate:tm.secureConnectionStartDate] * 1000.0;
        }
        if (tm.requestStartDate && tm.responseStartDate) {
            out->ttfbMs = [tm.responseStartDate timeIntervalSinceDate:tm.requestStartDate] * 1000.0;
        }
        if (tm.networkProtocolName.length) {
            snprintf(out->proto, sizeof(out->proto), "%s", tm.networkProtocolName.UTF8String);
        }
    }

    [session finishTasksAndInvalidate];
}

static void ytp_http_report(const char *label, const char *url, const ytp_http_result *r) {
    if (!r->ok) {
        YTPLogLine("self: ❌ %s %s 失败：%s（总耗时 %.0f ms）",
                   label, url, r->err, r->totalMs);
        return;
    }
    YTPLogDebug("self: ✅ %s %s %d，总耗时 %.0f ms（DNS %.0f / 连接 %.0f / TLS %.0f / 首包 %.0f）proto=%s",
               label, url, r->status, r->totalMs,
               r->dnsMs, r->connMs, r->tlsMs, r->ttfbMs, r->proto);

    // 握手快、首包慢 = 代理收下了 CONNECT 但没把数据转过去（常见于上游节点挂了）
    if (r->ttfbMs > 3000) {
        YTPLogLine("self: ⚠️ %s 首包 %.0f ms —— 隧道建起来了但数据迟迟不回，"
                   "问题在上游转发，不在本地建连", url, r->ttfbMs);
    }
}

/// 从 Cloudflare 的 trace 纯文本里抠出「出口 IP · 地区 · 节点」。
/// 格式是每行 k=v：ip=1.2.3.4 / loc=JP / colo=NRT。
static NSString *ytp_exit_summary(const char *body) {
    if (!body || !body[0]) return @"（未获取到出口信息）";

    NSString *text = [NSString stringWithUTF8String:body];
    if (!text.length) return @"（未获取到出口信息）";

    NSMutableDictionary *fields = [NSMutableDictionary dictionaryWithCapacity:4];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *key = [line substringToIndex:eq.location];
        NSString *value = [[line substringFromIndex:eq.location + 1]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (key.length && value.length) fields[key] = value;
    }

    NSString *ip    = fields[@"ip"];
    NSString *loc   = fields[@"loc"];
    NSString *colo  = fields[@"colo"];
    if (!ip.length) return @"（未获取到出口信息）";

    NSMutableArray *bits = [NSMutableArray array];
    [bits addObject:ip];
    if (loc.length) [bits addObject:loc];
    if (colo.length) [bits addObject:colo];
    return [bits componentsJoinedByString:@" · "];
}

/// 启动 3 秒后自动跑一次：把「代理到底生不生效」变成一条明确的结论。
///
/// 两个端点都是中性的连通性检查（generate_204，几十字节），不绑任何具体 App；
/// 任意 App 走的都是同一条 CFNetwork 路径，所以这条结论对所有 App 都成立。
static void ytp_quick_self_test(BOOL notify) {
    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);
    if (!cfg.ready || !cfg.enabled) return;

    NSDictionary *d = YTPSessionProxyDictionaryIgnoringScope();
    if (!d) return;

    YTPLogDebug("self: 开始端到端自检（%s %s:%u，范围=%s）",
               cfg.type == YTPProxyTypeHTTP ? "http" : "socks5",
               cfg.host, (unsigned int)cfg.port,
               cfg.scope > YTP_SCOPE_OFF ? "参与注入" : "关闭（仅测试配置）");

    ytp_http_result base, second, trace;
    ytp_http_get(@"https://cp.cloudflare.com/generate_204", d, 12.0, &base);
    ytp_http_report("基线", "cp.cloudflare.com", &base);

    ytp_http_get(@"https://www.gstatic.com/generate_204", d, 12.0, &second);
    ytp_http_report("对照", "www.gstatic.com", &second);

    ytp_http_get(@"https://www.cloudflare.com/cdn-cgi/trace", d, 12.0, &trace);
    if (trace.ok) {
        YTPLogDebug("self: 出口信息 %s（%.0f ms）",
                   ytp_exit_summary(trace.body).UTF8String, trace.totalMs);
    }

    NSString *msg;
    if (base.ok && second.ok) {
        msg = [NSString stringWithFormat:@"✅ 代理可用 · 出口 %@ · 往返 %.0f ms",
               ytp_exit_summary(trace.body), base.totalMs];
    } else if (base.ok) {
        msg = [NSString stringWithFormat:
               @"⚠️ 部分站点不可达（%.0f ms 成功，另一条失败：%s）\n可能是上游按域名选路",
               base.totalMs, second.err];
    } else {
        msg = [NSString stringWithFormat:
               @"❌ 代理不可用：%s\n请核对协议与端口（HTTP 通常为 7890，SOCKS5 通常为 7891）",
               base.err];
    }

    YTPLogDebug("self: 结论 %s", msg.UTF8String);

    // 自动跑的那一次不弹提示：启动时已经有一条「已连接代理：…」了，
    // 再来一条「代理可用 · 出口 …」就是重复打扰。手动点自检才需要结果反馈。
    if (!notify) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        YTPShowNotice(msg);
    });
}

void YTPProbeFetchExitInfo(void (^completion)(NSString *summary)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSDictionary *d = YTPSessionProxyDictionaryIgnoringScope();
            ytp_http_result r;
            ytp_http_get(@"https://www.cloudflare.com/cdn-cgi/trace", d, 10.0, &r);

            NSString *text;
            if (r.ok) {
                text = [NSString stringWithFormat:
                        @"出口 %@ · 往返 %.0f ms（DNS %.0f / 连接 %.0f / TLS %.0f / 首包 %.0f）proto=%s",
                        ytp_exit_summary(r.body), r.totalMs, r.dnsMs, r.connMs, r.tlsMs, r.ttfbMs,
                        r.proto];
            } else {
                text = [NSString stringWithFormat:@"检测失败：%s", r.err];
            }

            YTPLogDebug("speed: %s", text.UTF8String);
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(text); });
            }
        }
    });
}

void YTPProbeSelfTestNow(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            ytp_quick_self_test(YES);
        }
    });
}

#pragma mark - 心跳

static void ytp_probe_heartbeat(void) {
    YTPLogDebug("stat: 注入=%d 读字典=%d connect命中=%d gai命中=%d 隧道累计=%d "
               "sysproxy命中=%d 监听端口=%d 回退上游=%d "
               "媒体入口=%d 改写=%d 收请求=%d 成功=%d 失败=%d 清单=%d",
               YTPSessionProxyInjectCount(),
               YTPSessionProxyGetterReads(),
               YTPConnectHitCount(),
               YTPGetAddrInfoHitCount(),
               YTPLocalProxyTotalCount(),
               YTPSystemProxyHitCount(),
               YTPLocalProxyListenerPort(),
               YTPSystemProxyListenerMissed(),
               YTPMediaRelayHookCount(),
               YTPMediaRelayRewriteCount(),
               YTPMediaRelayServeCount(),
               YTPMediaRelayOKCount(),
               YTPMediaRelayFailCount(),
               YTPMediaRelayPlaylistCount());
}

#pragma mark - 调度

// 秒级时间表：起步密（看启动期的爆发），之后逐步拉疏（看稳态）。
// 合计约 10 分钟，之后彻底安静。
static const double kYTPProbeTimes[] = { 8, 20, 35, 65, 125, 245, 485, 600 };
#define YTP_PROBE_STEPS ((int)(sizeof(kYTPProbeTimes) / sizeof(kYTPProbeTimes[0])))

static void ytp_probe_step(int step);

static void ytp_probe_schedule_next(int step) {
    if (step + 1 >= YTP_PROBE_STEPS) {
        YTPLogDebug("probe: 自检结束（共 %d 轮）", step + 1);
        return;
    }
    double now  = kYTPProbeTimes[step];
    double next = kYTPProbeTimes[step + 1];
    int64_t ns  = (int64_t)(MAX(1.0, next - now) * NSEC_PER_SEC);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ns), ytp_probe_queue(), ^{
        ytp_probe_step(step + 1);
    });
}

static void ytp_probe_step(int step) {
    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);

    if (!cfg.ready || !cfg.enabled || cfg.scope <= YTP_SCOPE_OFF ||
        cfg.host[0] == '\0' || cfg.port == 0) {
        if (step == 0) {
            YTPLogDebug("probe: 代理未启用或范围=关闭，自检不启动");
        }
        return;
    }

    ytp_probe_heartbeat();

    // v1.8.1 判据：系统代理被问了多少次 vs 我们自己的监听端口收到多少连接。
    // 这两个数字的关系，直接决定视频这条线还有没有戏：
    //   查询涨 + 连接涨 → 采纳了，问题在转发，可以继续修；
    //   查询涨 + 连接 0 → 没采纳（或媒体加载在 mediaplaybackd），进程内无解。
    {
        static int sSaidOk = 0, sSaidNo = 0;
        int q  = YTPSystemProxyHitCount();
        int lp = YTPLocalProxyTotalCount();

        if (lp > 0 && !sSaidOk) {
            sSaidOk = 1;
            YTPLogDebug("sysproxy: ✅ 监听端口已收到 %d 条连接 —— 系统代理层被采纳，"
                       "视频流量确实从这里走", lp);
        } else if (step >= 2 && lp == 0 && !sSaidNo) {
            sSaidNo = 1;
            YTPLogDebug("sysproxy: ⚠️ 系统代理被查询 %d 次，但监听端口 0 连接 —— "
                       "本 App 没有采纳我们给的系统代理（很多 App 如此，"
                       "视频走的是 AVURLAsset 转发层，不受影响）", q);
        }
    }

    // 第 2 轮（约 20 秒）给出「低层到底参没参与」的明确结论。
    // 用户之前每份日志都要靠人肉数 conn 行，这里替他数完。
    if (step == 1) {
        int hits = YTPConnectHitCount();
        if (hits == 0) {
            YTPLogDebug("stat: connect 命中 0 次 —— 本进程流量不走 connect hook，代理靠会话层\n"
                       "      字典生效（很多 App 都这样，不是故障）");
        } else {
            YTPLogDebug("stat: connect 命中 %d 次，低层 hook 参与了转发", hits);
        }

        // 视频转发按「哪一级先变 0」判读，不用把整份日志读完：
        // 入口 0 → 没播放过或媒体不在本进程；改写 0 → 域名不在白名单；
        // 收请求 0 → 播放器没来取（最常见是 ATS 拦了明文 loopback）。
        int entry   = YTPMediaRelayHookCount();
        int rewrite = YTPMediaRelayRewriteCount();
        int serve   = YTPMediaRelayServeCount();
        if (entry == 0) {
            YTPLogDebug("stat: 视频转发 · AVURLAsset 入口 0 次 —— 还没播放过视频，"
                       "或媒体加载不在本进程");
        } else if (rewrite == 0) {
            YTPLogDebug("stat: 视频转发 · 入口 %d 次但改写 0 —— 地址没被判定成媒体"
                       "（可试「全量改写视频地址」）", entry);
        } else if (serve == 0) {
            YTPLogDebug("stat: 视频转发 · 改写 %d 次但本地服务 0 请求 —— 播放器没来取，"
                       "多为 ATS 拦了 http://127.0.0.1（看 video: 行）", rewrite);
        } else {
            YTPLogDebug("stat: 视频转发 · 改写 %d · 收请求 %d · 成功 %d · 失败 %d",
                       rewrite, serve, YTPMediaRelayOKCount(), YTPMediaRelayFailCount());
        }
    }

    // 第 2、5 轮做并发探测：第一次看启动期，第二次看稳态。
    if (step == 1 || step == 4) {
        ytp_probe_result bad, good;

        ytp_probe_burst(&cfg, YTP_PROBE_HOST_BAD, YTP_PROBE_PORT_BAD, &bad);
        ytp_probe_report("对照A", YTP_PROBE_HOST_BAD, YTP_PROBE_PORT_BAD, &bad);

        ytp_probe_burst(&cfg, YTP_PROBE_HOST_GOOD, YTP_PROBE_PORT_GOOD, &good);
        ytp_probe_report("对照B", YTP_PROBE_HOST_GOOD, YTP_PROBE_PORT_GOOD, &good);

        // 最有用的一条结论：同一个代理、同一时刻，只有某个域名慢。
        // 那就不是我们的代码问题，是上游按域名选路 / 规则匹配 / 节点故障。
        if (bad.ok > 0 && good.ok > 0 &&
            bad.maxMs > 2000 && bad.maxMs > good.maxMs * 3.0) {
            YTPLogLine("probe: ⚠️ 同一代理下 %s 比 %s 慢 %.1f 倍（%.0f vs %.0f ms）"
                       " —— 上游按域名选路，与本次注入无关",
                       YTP_PROBE_HOST_BAD, YTP_PROBE_HOST_GOOD,
                       bad.maxMs / MAX(good.maxMs, 1.0), bad.maxMs, good.maxMs);
        }
    }

    ytp_probe_schedule_next(step);
}

void YTPProbeStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // ① 3 秒：先跑端到端自检，用真实 HTTPS 请求判定「这个代理到底通不通」。
        //    用户反馈「设置了代理但不生效」时，这一条结论比任何日志都直接。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                ytp_quick_self_test(NO);
            }
        });

        // ② 8 秒起：心跳 + 并发握手探测
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(kYTPProbeTimes[0] * NSEC_PER_SEC)),
                       ytp_probe_queue(), ^{
            ytp_probe_step(0);
        });
    });
}
