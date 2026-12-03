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
#import "YTPLocalProxy.h"
#import "YTPLog.h"
#import "YTPRuntime.h"
#import "YTPSessionProxy.h"
#import "YTPTunnel.h"

#import <dispatch/dispatch.h>
#import <pthread.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/qos.h>

// 疑似出问题的目标（X 的 API）与已知正常目标（YouTube）。
// 只发 CONNECT、不发任何应用层数据，对服务器无副作用。
#define YTP_PROBE_HOST_BAD   "api.x.com"
#define YTP_PROBE_PORT_BAD   443
#define YTP_PROBE_HOST_GOOD  "www.youtube.com"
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
                snprintf(out->firstErr, sizeof(out->firstErr), "%s",
                         ms[i] == -2.0 ? "thread not run" : errs[i]);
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
        YTPLogLine("probe: %s %s:%u 并发 %d 条全通，最小 %.0f / 平均 %.0f / 最大 %.0f ms",
                   label, host, (unsigned int)port, r->ok,
                   r->minMs, r->sumMs / (double)r->ok, r->maxMs);
    } else {
        YTPLogLine("probe: %s %s:%u 成功 %d 失败 %d，最小 %.0f / 最大 %.0f ms，首个失败原因=%s",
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

#pragma mark - 心跳

static void ytp_probe_heartbeat(void) {
    YTPLogLine("stat: 注入=%d 读字典=%d connect命中=%d gai命中=%d 隧道累计=%d",
               YTPSessionProxyInjectCount(),
               YTPSessionProxyGetterReads(),
               YTPConnectHitCount(),
               YTPGetAddrInfoHitCount(),
               YTPLocalProxyTotalCount());
}

#pragma mark - 调度

// 秒级时间表：起步密（看启动期的爆发），之后逐步拉疏（看稳态）。
// 合计约 10 分钟，之后彻底安静。
static const double kYTPProbeTimes[] = { 8, 20, 35, 65, 125, 245, 485, 600 };
#define YTP_PROBE_STEPS ((int)(sizeof(kYTPProbeTimes) / sizeof(kYTPProbeTimes[0])))

static void ytp_probe_step(int step);

static void ytp_probe_schedule_next(int step) {
    if (step + 1 >= YTP_PROBE_STEPS) {
        YTPLogLine("probe: 自检结束（共 %d 轮）", step + 1);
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
            YTPLogLine("probe: 代理未启用或范围=关闭，自检不启动");
        }
        return;
    }

    ytp_probe_heartbeat();

    // 第 2 轮（约 20 秒）给出「低层到底参没参与」的明确结论。
    // 用户之前每份日志都要靠人肉数 conn 行，这里替他数完。
    if (step == 1) {
        int hits = YTPConnectHitCount();
        if (hits == 0) {
            YTPLogLine("stat: ⚠️ 启动 20 秒内 connect 命中 0 次 —— 本进程流量完全不走"
                       " connect hook，代理只依赖会话层字典（这是 X 的正常形态，不是故障）");
        } else {
            YTPLogLine("stat: connect 命中 %d 次，低层 hook 参与了转发", hits);
        }
    }

    // 第 2、5 轮做并发探测：第一次看启动期，第二次看稳态。
    if (step == 1 || step == 4) {
        ytp_probe_result bad, good;

        ytp_probe_burst(&cfg, YTP_PROBE_HOST_BAD, YTP_PROBE_PORT_BAD, &bad);
        ytp_probe_report("疑似", YTP_PROBE_HOST_BAD, YTP_PROBE_PORT_BAD, &bad);

        ytp_probe_burst(&cfg, YTP_PROBE_HOST_GOOD, YTP_PROBE_PORT_GOOD, &good);
        ytp_probe_report("基线", YTP_PROBE_HOST_GOOD, YTP_PROBE_PORT_GOOD, &good);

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
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(kYTPProbeTimes[0] * NSEC_PER_SEC)),
                       ytp_probe_queue(), ^{
            ytp_probe_step(0);
        });
    });
}
