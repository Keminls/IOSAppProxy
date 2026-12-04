//
//  Tweak.xm
//  把 connect / getaddrinfo / sendto / sendmsg 改写成 SOCKS5 隧道。
//
//  v1.7.0 双层架构：
//   ① 会话层（YTPSessionProxy）：ctor 里同步 swizzle NSURLSessionConfiguration /
//      NSURLSession，把代理字典塞进每一个 session。首页 API / 列表 / 缩略图
//      全走 NSURLSession，这一层 100% 生效、不依赖任何符号重绑定。
//   ② 隧道层（本文件）：后台队列延后 0.25 秒扫 __got 槽位、接管
//      127.0.0.1:1082 的 CONNECT。Cronet / AVPlayer 的视频流量走这条路。
//  两层互补：只在 C 层 connect 上打转，首页永远空白；只在高层做，视频不通。
//
//  v1.5.0 起的启动安全约束（仍然有效）：
//   1) 低层 hook 装到后台串行队列：读 NSUserDefaults 是 cfprefsd 的同步 XPC，
//      扫几百个 image 又是重活，放主队列会把首屏堵死（= 打开 App 卡住进不去）。
//      高层 swizzle 是纯 ObjC runtime 操作、不碰网络，所以放 ctor 同步执行。
//   2) hook 里不碰任何 ObjC 对象，只读 YTPHookConfig 的纯 C 快照。
//      否则会在 XPC 自己发包时递归进 cfprefsd，轻则卡顿重则死锁。
//   3) 扫 Mach-O 一律用 vm_read_overwrite：读的是内核拷出来的副本，
//      地址算错了也只是返回失败，不会 EXC_BAD_ACCESS。
//   4) 没有 inline hook 引擎时的兜底：改 __got / __auth_got 槽位。
//      不再用 facebook fishhook（iOS 15+ 的 chained fixups 会让它越界）。
//   5) hook 范围可配（全部镜像 / 仅主程序 / 关闭）。出问题可以自己收窄，
//      不需要换 dylib 重新注入。
//   6) v1.7.0：DNS 中继已停用。把 UDP 53 的 connect 改到本机端口，
//      会让 App 带地址 sendto 拿到 EISCONN，DNS 彻底断掉（啥都打不开）。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <SystemConfiguration/SystemConfiguration.h>

#import <dlfcn.h>
#import <dispatch/dispatch.h>
#import <mach/mach.h>
#import <mach/vm_map.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/getsect.h>

#if __has_include(<ptrauth.h>)
#import <ptrauth.h>
#endif

#import "YTProxyConfig.h"
#import "YTPGestureController.h"
#import "YTPHookConfig.h"
#import "YTPLinkProbe.h"
#import "YTPLocalProxy.h"
#import "YTPLog.h"
#import "YTPNotifier.h"
#import "YTPProbe.h"
#import "YTPMediaRelay.h"
#import "YTPRuntime.h"
#import "YTPSessionProxy.h"
#import "YTPTunnel.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#ifndef YTP_SAFE_MODE
#define YTP_SAFE_MODE 0
#endif

// 启动提示里量延迟用的目标：随便挑一个中性的公网 HTTPS 端点。
// 不指向任何具体业务，所以注入到哪个 App，这句提示都成立。
#define YTP_NOTICE_PROBE_HOST "cp.cloudflare.com"
#define YTP_NOTICE_PROBE_PORT 443

#define YTP_VERSION "2.3.6"

#ifndef S_ATTR_AUTHENTICATED
#define S_ATTR_AUTHENTICATED 0x80000000u
#endif

#pragma mark - 运行期状态

static NSString *g_engineName   = @"未挂载";
static NSString *g_engineDetail = @"";

NSString *YTPHookEngineName(void)  { return g_engineName; }
NSString *YTPCurrentBundleID(void) { return [NSBundle mainBundle].bundleIdentifier ?: @"未知应用"; }

NSString *YTPHookSummary(void) {
    if (g_engineDetail.length == 0) return g_engineName;
    return [NSString stringWithFormat:@"%@（%@）", g_engineName, g_engineDetail];
}

static NSString *ytp_scope_name(int scope) {
    switch (scope) {
        case YTP_SCOPE_OFF:  return @"关闭";
        case YTP_SCOPE_MAIN: return @"仅主程序";
        default:             return @"全部镜像";
    }
}

#pragma mark - Hook 引擎（运行时解析，不硬依赖 libsubstrate）

typedef void (*ytp_MSHookFunction_t)(void *symbol, void *replace, void **result);

static ytp_MSHookFunction_t pMSHookFunction = NULL;

static BOOL ytp_resolve_hook_engine(void) {
    static const char *candidates[] = {
        "/var/jb/usr/lib/libellekit.dylib",     // rootless + ElleKit（TrollStore 常见）
        "/usr/lib/libellekit.dylib",
        "/var/jb/usr/lib/libsubstrate.dylib",   // rootless 越狱
        "/usr/lib/libsubstrate.dylib",          // rootful 越狱
        "/var/jb/usr/lib/libhooker.dylib",
        "/usr/lib/libhooker.dylib",
        NULL
    };
    for (int i = 0; candidates[i]; i++) {
        void *h = dlopen(candidates[i], RTLD_NOW | RTLD_NOLOAD);
        if (!h) h = dlopen(candidates[i], RTLD_NOW);
        if (!h) continue;
        YTPLogDebug("hook: dlopen 成功 %s", candidates[i]);
        if (!pMSHookFunction) pMSHookFunction = (ytp_MSHookFunction_t)dlsym(h, "MSHookFunction");
        if (pMSHookFunction) return YES;
    }
    if (!pMSHookFunction) pMSHookFunction = (ytp_MSHookFunction_t)dlsym(RTLD_DEFAULT, "MSHookFunction");
    return (pMSHookFunction != NULL);
}

#pragma mark - 原函数指针

static int     (*orig_connect)(int, const struct sockaddr *, socklen_t) = NULL;
static int     (*orig_getaddrinfo)(const char *, const char *, const struct addrinfo *, struct addrinfo **) = NULL;
static ssize_t (*orig_sendto)(int, const void *, size_t, int, const struct sockaddr *, socklen_t) = NULL;
static ssize_t (*orig_sendmsg)(int, const struct msghdr *, int) = NULL;
static CFDictionaryRef (*orig_CFNetworkCopySystemProxySettings)(void) = NULL;

#pragma mark - 系统代理查询拦截（v1.8.0）

//  iOS 上「帖子和图片能看、视频不能播」的根因就在这一层：
//
//    · NSURLSession 读 NSURLSessionConfiguration.connectionProxyDictionary
//      → 会话层注入就够了，这是帖子/图片能通的原因；
//    · AVPlayer / AVFoundation 不读那个字典，它读**系统代理**，
//      入口是 CFNetworkCopySystemProxySettings()。
//
//  1.7.x 的日志给了铁证：X 里 connect 命中 0、getaddrinfo 命中 0，
//  说明 CFNetwork 的网络栈是自包含的 —— 它内部直接调 socket / DNS，
//  根本不经过我们替换的任何 __got 槽位，槽位重绑定对视频永远无效。
//
//  但 CFNetworkCopySystemProxySettings 是**跨镜像**调用的，走 __got，
//  槽位重绑定能改到。改掉它，CFNetwork 就会认为系统配置了代理，
//  视频的 TCP 连接会主动连到我们的代理端口，而不是直连目标 IP。
//  v1.8.1：不再把系统代理指向上游，而是指向**我们自己的监听端口**。
//
//  1.8.0 的日志证明 CFNetwork 确实来问过系统代理（8 次都返回了 192.168.3.9:7890），
//  但之后 connect 命中 0、隧道 0，视频依旧失败 —— 三种完全不同的原因在日志上
//  长得一模一样：没采纳 / 采纳了但上游转发有问题 / 媒体加载根本不在本进程。
//
//  指向 127.0.0.1:<我们的端口> 能把它们彻底分开：
//    · 有连接进来 → 采纳了，问题出在转发，我们能看到 CONNECT 的目标域名并修；
//    · 一条都没有 → 没采纳（或媒体在 mediaplaybackd 里），进程内无解。
static int gSysProxyHits = 0;
static int gSysProxyListenerMissed = 0;

int YTPSystemProxyHitCount(void) { return __sync_fetch_and_add(&gSysProxyHits, 0); }
int YTPSystemProxyListenerMissed(void) { return __sync_fetch_and_add(&gSysProxyListenerMissed, 0); }

static CFDictionaryRef ytp_CFNetworkCopySystemProxySettings(void) {
    NSDictionary *upstream = YTPSessionProxyDictionary();
    if (upstream) {
        int n = __sync_fetch_and_add(&gSysProxyHits, 1);

        // 让系统代理指向自己：视频的每条 TCP 连接都会先进到这里。
        int port = YTPLocalProxyEnsureListener();
        if (port > 0) {
            NSString *host = @"127.0.0.1";
            NSNumber *pnum = @(port);
            NSMutableDictionary *d = [NSMutableDictionary dictionary];
            d[@"HTTPEnable"]  = @1;
            d[@"HTTPProxy"]   = host;
            d[@"HTTPPort"]    = pnum;
            d[@"HTTPSEnable"] = @1;
            d[@"HTTPSProxy"]  = host;
            d[@"HTTPSPort"]   = pnum;
            // 关掉 PAC / WPAD / 简单主机名例外，避免系统绕开我们的端口
            d[@"ProxyAutoConfigEnable"]    = @0;
            d[@"ProxyAutoDiscoveryEnable"] = @0;
            d[@"ExcludeSimpleHostnames"]   = @0;

            if (n < 12 || (n % 100) == 0) {
                ytp_hook_config c;
                YTPHookConfigSnapshot(&c);
                YTPLogDebug("sysproxy: 返回本机 127.0.0.1:%d（第 %d 次，出口 %s %s:%u）",
                           port, n + 1,
                           c.type == YTPProxyTypeHTTP ? "http" : "socks5",
                           c.host, (unsigned int)c.port);
            }
            return (CFDictionaryRef)CFRetain((__bridge CFTypeRef)d);
        }

        // 监听起不来（端口耗尽等极端情况）才退回直连上游，保持原有行为。
        __sync_fetch_and_add(&gSysProxyListenerMissed, 1);
        if (n < 12) {
            ytp_hook_config c;
            YTPHookConfigSnapshot(&c);
            YTPLogLine("sysproxy: 监听不可用，退回直连上游 %s %s:%u（第 %d 次）",
                       c.type == YTPProxyTypeHTTP ? "http" : "socks5",
                       c.host, (unsigned int)c.port, n + 1);
        }
        return (CFDictionaryRef)CFRetain((__bridge CFTypeRef)upstream);
    }
    if (orig_CFNetworkCopySystemProxySettings)
        return orig_CFNetworkCopySystemProxySettings();
    return NULL;
}

// 线程级重入闸门：hook 里任何可能回到网络栈的动作都要挡住
static __thread int t_in_ytp = 0;

void YTPSetBypassHook(BOOL bypass) {
    t_in_ytp = bypass ? 1 : 0;
}

// ---- fail-open 计数（日志别刷屏）----
static int gFailOpenCount = 0;

#pragma mark - 带超时的 connect

// 注意：SO_SNDTIMEO 管不住 connect()。目标不可达又没人回 RST 时，
// 阻塞 connect 会卡到内核默认超时（~75s），启动阶段被这么卡一下就是
// 看门狗 SIGKILL + 0x8badf00d，表现就是「点开图标闪一下没了」。
static BOOL ytp_connect_timeout(int fd, const struct sockaddr *addr, socklen_t len, int timeoutSec) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    int rc = orig_connect(fd, addr, len);
    if (rc != 0 && errno != EINPROGRESS) {
        int e = errno;
        if (flags >= 0) fcntl(fd, F_SETFL, flags);
        errno = e;
        return NO;
    }

    if (rc != 0) {
        struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
        int pr = poll(&pfd, 1, timeoutSec * 1000);
        if (pr <= 0) {
            if (flags >= 0) fcntl(fd, F_SETFL, flags);
            errno = (pr == 0) ? ETIMEDOUT : errno;
            return NO;
        }
        int soErr = 0;
        socklen_t soLen = sizeof(soErr);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0) {
            if (flags >= 0) fcntl(fd, F_SETFL, flags);
            errno = soErr ? soErr : ECONNREFUSED;
            return NO;
        }
    }

    if (flags >= 0) fcntl(fd, F_SETFL, flags);
    return YES;
}

// 新建 socket 连原目标，成功后再 dup2 覆盖回原 fd。
// 原 fd 已经连过代理（失败），BSD 上复用同一个 fd 重连不可靠。
static int ytp_connect_direct(int fd, const struct sockaddr *addr, socklen_t len,
                              int fdFlags, int timeoutSec) {
    int nfd = socket(addr->sa_family, SOCK_STREAM, 0);
    if (nfd < 0) return -1;

    if (!ytp_connect_timeout(nfd, addr, len, timeoutSec)) {
        int e = errno;
        close(nfd);
        errno = e;
        return -1;
    }

    if (fdFlags >= 0) fcntl(nfd, F_SETFL, fdFlags);
    if (dup2(nfd, fd) < 0) {
        int e = errno;
        close(nfd);
        errno = e;
        return -1;
    }
    close(nfd);
    return 0;
}

static int ytp_fail_open(int fd, const struct sockaddr *addr, socklen_t len, int fdFlags) {
    if (gFailOpenCount < 5) {
        gFailOpenCount++;
        YTPLogDebug("connect: 代理不可用，第 %d 次回落直连", gFailOpenCount);
    }
    return ytp_connect_direct(fd, addr, len, fdFlags, 5);
}

#pragma mark - Hook 实现

// ---- 诊断：每条连接走哪条路 ----
// 1.5.3 的日志只看得到「装上了 13 处」，看不到这 13 处到底有没有被调用、
// 被调用时又为什么直连了。没有这些信息，下一步只能靠猜。
// 每进程最多记这么多条连接明细（只有「完整」档会真的写出去）
static int gConnLogLeft = 60;

// 诊断用累加计数（不参与任何决策）：槽位换上了 ≠ 被调用过。
// X 的日志里「替换 24 处、conn 0 条」，只有把调用次数单独记下来，
// 才能一眼区分「没换上」和「换上了但没人调」。
static int gConnHitCount = 0;
static int gGaiHitCount  = 0;

int YTPConnectHitCount(void)   { return __sync_fetch_and_add(&gConnHitCount, 0); }
int YTPGetAddrInfoHitCount(void) { return __sync_fetch_and_add(&gGaiHitCount, 0); }

static void ytp_addr_text(const struct sockaddr *addr, char *out, size_t cap) {
    if (!out || cap == 0) return;
    out[0] = '\0';
    if (!addr) { snprintf(out, cap, "(null)"); return; }

    char ip[64] = {0};
    if (addr->sa_family == AF_INET) {
        const struct sockaddr_in *s = (const struct sockaddr_in *)addr;
        inet_ntop(AF_INET, &s->sin_addr, ip, sizeof(ip));
        snprintf(out, cap, "%s:%u", ip, ntohs(s->sin_port));
    } else if (addr->sa_family == AF_INET6) {
        const struct sockaddr_in6 *s = (const struct sockaddr_in6 *)addr;
        inet_ntop(AF_INET6, &s->sin6_addr, ip, sizeof(ip));
        snprintf(out, cap, "[%s]:%u", ip, ntohs(s->sin6_port));
    } else {
        snprintf(out, cap, "family=%d", addr->sa_family);
    }
}

#define YTP_CONN_NOTE(...)                       \
    do {                                         \
        if (gConnLogLeft > 0) {                  \
            gConnLogLeft--;                      \
            YTPLogDebug(__VA_ARGS__);            \
        }                                        \
    } while (0)

// ---- 代理熔断 ----
// 代理「连得上但握手失败」或者「压根不通」时，原来的逻辑是每条连接都等满 3 秒
// 再回落直连。App 启动阶段几十条连接叠加起来就是几十秒白屏。
// 连续失败 5 次就熔断 2 分钟，期间所有连接直接直连，成功一次立刻恢复。
// （下面两个函数定义在「代理地址解析」一节，这里先声明给熔断看护线程用）
static BOOL ytp_resolve_proxy(const ytp_hook_config *cfg, struct sockaddr_in *out);
static void ytp_dns_cache_clear(void);
static dispatch_queue_t ytp_work_queue(void);   // 定义在文件后面
static void ytp_netwatch_kick(BOOL force, const char *why);
static void ytp_netwatch_check(uint64_t gen);
static void ytp_netwatch_mark_down(void);

static pthread_mutex_t gBreakerLock   = PTHREAD_MUTEX_INITIALIZER;
static int             gFailStreak    = 0;
static time_t          gCoolUntil     = 0;

static BOOL ytp_breaker_open(void) {
    BOOL open = NO;
    pthread_mutex_lock(&gBreakerLock);
    open = (gCoolUntil > time(NULL));
    pthread_mutex_unlock(&gBreakerLock);
    return open;
}

static void ytp_breaker_reset(void) {
    pthread_mutex_lock(&gBreakerLock);
    gFailStreak = 0;
    gCoolUntil  = 0;
    pthread_mutex_unlock(&gBreakerLock);
}

// 熔断期间看护线程：每 8 秒空探一次代理端口，通了就立刻解除。
//
// 不这么做的话，熔断的 120 秒里所有连接都直连 —— 对用户来说就是
// 「代理还在，但一点没生效」。代理其实 5 秒就恢复了，却要白等两分钟。
static volatile int gBreakerProbing = 0;

static void *ytp_breaker_probe_thread(void *arg) {
    (void)arg;
    for (int i = 0; i < 60; i++) {                 // 最多看护 8 分钟
        usleep(8 * 1000 * 1000);
        if (!ytp_breaker_open()) break;

        ytp_hook_config cfg;
        YTPHookConfigSnapshot(&cfg);
        if (!cfg.ready || !cfg.enabled) break;

        struct sockaddr_in paddr;
        if (!ytp_resolve_proxy(&cfg, &paddr)) continue;

        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) continue;
        BOOL ok = ytp_connect_timeout(fd, (struct sockaddr *)&paddr, sizeof(paddr), 2);
        if (!ok) ytp_dns_cache_clear();             // 可能是代理换了地址，下次重解析
        close(fd);

        if (ok) {
            ytp_breaker_reset();
            YTPLogLine("connect: 代理已恢复，熔断提前解除");
            ytp_netwatch_kick(YES, "熔断恢复");   // 由网络监控统一弹带延迟的提示
            break;
        }
    }
    gBreakerProbing = 0;
    return NULL;
}

static void ytp_breaker_note(BOOL success) {
    BOOL opened = NO;
    BOOL closed = NO;
    pthread_mutex_lock(&gBreakerLock);
    if (success) {
        closed = (gCoolUntil > time(NULL));   // 从熔断态恢复，才提示一次
        gFailStreak = 0;
        gCoolUntil  = 0;
    } else {
        gFailStreak++;
        if (gFailStreak >= 5) {
            gFailStreak = 0;
            gCoolUntil  = time(NULL) + 120;
            opened = YES;
        }
    }
    pthread_mutex_unlock(&gBreakerLock);

    if (closed) {
        ytp_netwatch_kick(YES, "代理恢复");   // 同样走带延迟的两行提示
    }
    if (opened) {
        YTPLogLine("connect: 连续失败，熔断 120 秒（这期间全部直连，代理恢复后自动解除）");
        YTPNotifyProxyDown();
        ytp_netwatch_mark_down();             // 恢复提示要等网络监控确认后才发
        ytp_netwatch_kick(NO, "熔断");         // 和退避探测合并，恢复时只提示一次
        if (!gBreakerProbing) {
            gBreakerProbing = 1;
            pthread_attr_t attr;
            pthread_attr_init(&attr);
            pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
            pthread_t th;
            if (pthread_create(&th, &attr, ytp_breaker_probe_thread, NULL) != 0) {
                gBreakerProbing = 0;
            }
            pthread_attr_destroy(&attr);
        }
    }
}

// ---- 代理地址解析（带缓存）----
// host 填域名时，原来每条连接都要 getaddrinfo 一次，等于把 DNS 往返
// 摊到每一次请求上。缓存 60 秒，命中时只拿一把短锁。
static pthread_mutex_t gProxyDnsLock = PTHREAD_MUTEX_INITIALIZER;
static char            gProxyDnsHost[128] = {0};
static struct in_addr  gProxyDnsAddr;
static time_t          gProxyDnsAt = 0;

/// 唤醒 / 熔断后清一次：手机换网（Wi-Fi ↔ 蜂窝、换了 SSID）时，
/// 代理域名对应的局域网 IP 可能已经变了，留着 60 秒的旧缓存等于一直连错地址。
static void ytp_dns_cache_clear(void) {
    pthread_mutex_lock(&gProxyDnsLock);
    gProxyDnsHost[0] = '\0';
    gProxyDnsAt      = 0;
    pthread_mutex_unlock(&gProxyDnsLock);
}

static BOOL ytp_resolve_proxy(const ytp_hook_config *cfg, struct sockaddr_in *out) {
    memset(out, 0, sizeof(*out));
    out->sin_family = AF_INET;
    out->sin_port   = htons(cfg->port);
    if (!cfg->host[0]) return NO;
    if (inet_pton(AF_INET, cfg->host, &out->sin_addr) == 1) return YES;

    pthread_mutex_lock(&gProxyDnsLock);
    if (gProxyDnsHost[0] && strcmp(gProxyDnsHost, cfg->host) == 0 &&
        (time(NULL) - gProxyDnsAt) < 60) {
        out->sin_addr = gProxyDnsAddr;
        pthread_mutex_unlock(&gProxyDnsLock);
        return YES;
    }
    pthread_mutex_unlock(&gProxyDnsLock);

    if (!orig_getaddrinfo) return NO;
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family   = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *res = NULL;
    if (orig_getaddrinfo(cfg->host, NULL, &hints, &res) != 0 || !res) return NO;
    out->sin_addr = ((struct sockaddr_in *)res->ai_addr)->sin_addr;
    freeaddrinfo(res);

    pthread_mutex_lock(&gProxyDnsLock);
    snprintf(gProxyDnsHost, sizeof(gProxyDnsHost), "%s", cfg->host);
    gProxyDnsAddr = out->sin_addr;
    gProxyDnsAt   = time(NULL);
    pthread_mutex_unlock(&gProxyDnsLock);
    return YES;
}

#pragma mark - 网络波动自动重连

// 以前代理「启动连不上」以后只有两条恢复路：杀进程重开，或者熔断看护线程
// 每 8 秒探一次（前提是已经熔断）。启动探测失败但还没熔断的那段时间，
// 代理其实通了也不会再试 —— 用户切出去开一下代理，回来还是不通。
//
// 这里补一条常驻监控：
//   · 用 SCNetworkReachability 盯代理地址，网络变化（Wi-Fi ↔ 蜂窝、代理进程起来）
//     立刻检查；
//   · 检查失败按 10/20/30…/60 秒退避重试，不把后台线程和网络耗在长期不通上；
//   · 一旦探测成功：清代理 DNS 缓存、清熔断、重建本机监听、弹一次「代理已恢复」。
// 提示仍走原来的状态翻转 + 60 秒冷却，网络抖动不会刷屏。

static pthread_mutex_t gNetLock       = PTHREAD_MUTEX_INITIALIZER;
static uint64_t        gNetGeneration = 0;      // 每次 kick +1，旧回调自动作废
static int             gNetHealthy    = 1;      // 没探测过之前不猜「断开」
static int             gNetFailStreak = 0;
static time_t          gNetNextAt     = 0;

// 下面三个只在主队列上碰：SCNetworkReachability 必须和 run loop 在同一线程。
static char                     gNetReachHost[128] = {0};
static SCNetworkReachabilityRef gNetReach = NULL;
static NSString *               gPendingReconnectNotice = nil;  // 后台恢复时留到回前台补提示

static void ytp_netwatch_reach_callback(SCNetworkReachabilityRef target,
                                        SCNetworkReachabilityFlags flags,
                                        void *info) {
    (void)target; (void)flags; (void)info;
    ytp_netwatch_kick(YES, "网络变化");
}

/// 代理地址变了才重建可达性引用；数字 IP 用 sockaddr，域名用 name。
static void ytp_netwatch_sync_reachability(const ytp_hook_config *cfg) {
    char hostBuf[128];
    snprintf(hostBuf, sizeof(hostBuf), "%s", cfg->host[0] ? cfg->host : "");

    // block 不能直接捕获 C 数组，捕获标量指针即可
    // （dispatch_sync 在返回前执行，栈上的 hostBuf 始终有效）。
    const char *host = hostBuf;

    void (^setup)(void) = ^{
        if (gNetReach && strcmp(gNetReachHost, host) == 0) return;

        if (gNetReach) {
            SCNetworkReachabilitySetCallback(gNetReach, NULL, NULL);
            SCNetworkReachabilityUnscheduleFromRunLoop(gNetReach,
                                                       CFRunLoopGetMain(),
                                                       kCFRunLoopCommonModes);
            CFRelease(gNetReach);
            gNetReach = NULL;
        }
        gNetReachHost[0] = '\0';
        if (host[0] == '\0') return;

        SCNetworkReachabilityRef r = NULL;
        struct in_addr addr;
        if (inet_pton(AF_INET, host, &addr) == 1) {
            struct sockaddr_in sa;
            memset(&sa, 0, sizeof(sa));
            sa.sin_len    = (uint8_t)sizeof(sa);
            sa.sin_family = AF_INET;
            sa.sin_addr   = addr;
            r = SCNetworkReachabilityCreateWithAddress(kCFAllocatorDefault,
                                                       (const struct sockaddr *)&sa);
        } else {
            r = SCNetworkReachabilityCreateWithName(kCFAllocatorDefault, host);
        }
        if (!r) return;

        SCNetworkReachabilityContext ctx = {0, NULL, NULL, NULL, NULL};
        if (SCNetworkReachabilitySetCallback(r, ytp_netwatch_reach_callback, &ctx) &&
            SCNetworkReachabilityScheduleWithRunLoop(r, CFRunLoopGetMain(),
                                                     kCFRunLoopCommonModes)) {
            gNetReach = r;
            snprintf(gNetReachHost, sizeof(gNetReachHost), "%s", host);
        } else {
            SCNetworkReachabilitySetCallback(r, NULL, NULL);
            CFRelease(r);
        }
    };

    // 代理未启用时 seed() 就在主队列上调用：此时不能 dispatch_sync 自己，否则死锁。
    if ([NSThread isMainThread]) setup();
    else dispatch_sync(dispatch_get_main_queue(), setup);
}

/// 触发一次检查。force=YES 用于「回到前台 / 网络变化 / 熔断」——
/// 不管退避计时到没到，都立刻安排（0.15 秒后）一次探测。
static void ytp_netwatch_kick(BOOL force, const char *why) {
    uint64_t gen;
    time_t next;
    pthread_mutex_lock(&gNetLock);
    gen  = ++gNetGeneration;
    next = gNetNextAt;
    pthread_mutex_unlock(&gNetLock);

    double delay = force ? 0.15 : 0.0;
    if (!force && next > time(NULL)) delay = (double)(next - time(NULL));
    if (delay > 60) delay = 60;

    YTPLogDebug("net: 安排检查（%s，%.1f 秒后）", why ?: "?", delay);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   ytp_work_queue(), ^{
        ytp_netwatch_check(gen);
    });
}

/// 熔断打开时把监控状态标记为 down；提示已经由「代理已断开」发过，别重复。
static void ytp_netwatch_mark_down(void) {
    pthread_mutex_lock(&gNetLock);
    gNetHealthy = 0;
    gNetNextAt  = 0;                  // 下一次 kick 不再等退避
    pthread_mutex_unlock(&gNetLock);
}

/// 代理恢复：和启动成功用同一套两行提示（状态+延迟 / 服务器地址）。
/// 后台看不到屏幕提示，先记下来，回到前台再补一次。
static void ytp_proxy_reconnected(double ms) {
    YTPNotifyProxyStateSilent(YES);   // 状态置 up，并清掉断开提示的冷却

    ytp_hook_config c;
    YTPHookConfigSnapshot(&c);
    NSString *endpoint = [NSString stringWithFormat:@"%@://%s:%u",
                          c.type == YTPProxyTypeHTTP ? @"http" : @"socks5",
                          c.host, (unsigned int)c.port];
    NSString *msg = (ms >= 0)
        ? [NSString stringWithFormat:@"代理已连接，延迟%dms\n%@", (int)ms, endpoint]
        : [NSString stringWithFormat:@"代理已连接\n%@", endpoint];

    dispatch_async(dispatch_get_main_queue(), ^{
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
            YTPNotifyTweakReady(msg);
        } else {
            gPendingReconnectNotice = msg;
            YTPLogDebug("net: 后台恢复，连接提示留到回到前台再显示");
        }
    });
}

static void ytp_netwatch_check(uint64_t gen) {
    pthread_mutex_lock(&gNetLock);
    BOOL stale = (gen != gNetGeneration);
    pthread_mutex_unlock(&gNetLock);
    if (stale) return;

    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);

    if (!cfg.ready || !cfg.enabled || cfg.scope <= YTP_SCOPE_OFF || !cfg.host[0]) {
        pthread_mutex_lock(&gNetLock);
        gNetHealthy = 1;                  // 代理没开，不该说「断开」
        gNetFailStreak = 0;
        gNetNextAt = 0;
        pthread_mutex_unlock(&gNetLock);
        YTPNotifyProxyStateSilent(YES);
        ytp_netwatch_sync_reachability(&cfg);
        return;
    }

    ytp_netwatch_sync_reachability(&cfg);

    char err[96] = {0};
    double ms = YTPProbeOnce(cfg.host, cfg.port, cfg.type,
                             YTP_NOTICE_PROBE_HOST, YTP_NOTICE_PROBE_PORT,
                             2.0, err, sizeof(err));

    if (ms >= 0) {
        BOOL wasDown;
        pthread_mutex_lock(&gNetLock);
        wasDown = !gNetHealthy;
        gNetHealthy = 1;
        gNetFailStreak = 0;
        gNetNextAt = 0;
        pthread_mutex_unlock(&gNetLock);

        if (wasDown) {
            ytp_dns_cache_clear();        // 换网后代理域名可能指向新 IP
            ytp_breaker_reset();          // 立刻恢复代理，不再等熔断冷却
            int port = YTPLocalProxyRebuild();
            YTPLogLine("net: 代理已连接，自动重连（%.0f ms，监听=%d）", ms, port);
            ytp_proxy_reconnected(ms);
        } else {
            YTPLogDebug("net: 代理正常（%.0f ms）", ms);
        }

        // 正常态也每 30 秒复查一次，才能主动发现「代理突然断开」并提示。
        // 后台不排（系统挂起时定时器不可靠），回前台会立刻 kick。
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30ull * NSEC_PER_SEC),
                           ytp_work_queue(), ^{
                ytp_netwatch_check(gen);
            });
        }
        return;
    }

    BOOL wasUp;
    int backoff;
    pthread_mutex_lock(&gNetLock);
    wasUp = gNetHealthy;
    gNetHealthy = 0;
    gNetFailStreak++;
    backoff = MIN(60, 10 * MAX(1, gNetFailStreak));
    gNetNextAt = time(NULL) + backoff;
    pthread_mutex_unlock(&gNetLock);

    YTPLogDebug("net: 代理探测失败（%s），%d 秒后重试", err, backoff);
    if (wasUp) YTPNotifyProxyDown();

    // 沿用同一代排下一次退避重试；任何新的 kick 都会让这次回调作废。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)backoff * NSEC_PER_SEC),
                   ytp_work_queue(), ^{
        ytp_netwatch_check(gen);
    });
}

/// 启动探测的结论直接作为监控初始态：不重复弹提示，
/// 但把状态定成 down，后面恢复时才弹得出「代理已连接」。
static void ytp_netwatch_seed(BOOL healthy) {
    YTPNotifyProxyStateSilent(healthy);

    pthread_mutex_lock(&gNetLock);
    gNetHealthy = healthy ? 1 : 0;
    gNetFailStreak = healthy ? 0 : 1;
    gNetNextAt = healthy ? 0 : (time(NULL) + 15);
    uint64_t gen = gNetGeneration;
    pthread_mutex_unlock(&gNetLock);

    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);
    ytp_netwatch_sync_reachability(&cfg);

    if (!healthy) {
        ytp_netwatch_kick(NO, "启动失败");
    } else if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
        // 正常态也定时复查，代理突然断开时才能主动提示。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30ull * NSEC_PER_SEC),
                       ytp_work_queue(), ^{
            ytp_netwatch_check(gen);
        });
    }
}

static int ytp_connect_impl(int fd, const struct sockaddr *addr, socklen_t len) {
    __sync_fetch_and_add(&gConnHitCount, 1);

    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);

    char txt[128];
    ytp_addr_text(addr, txt, sizeof(txt));

    if (!addr) return orig_connect(fd, addr, len);
    if (cfg.scope <= YTP_SCOPE_OFF) return orig_connect(fd, addr, len);
    if (!cfg.ready || !cfg.enabled) {
        YTP_CONN_NOTE("conn: %s 直连（代理未启用 ready=%d enabled=%d）", txt, cfg.ready, cfg.enabled);
        return orig_connect(fd, addr, len);
    }
    if (addr->sa_family != AF_INET && addr->sa_family != AF_INET6) {
        YTP_CONN_NOTE("conn: %s 直连（地址族 %d 不处理）", txt, addr->sa_family);
        return orig_connect(fd, addr, len);
    }

    // 熔断期内不碰代理，直接直连
    if (ytp_breaker_open()) {
        YTP_CONN_NOTE("conn: %s 直连（熔断中）", txt);
        return orig_connect(fd, addr, len);
    }

    uint16_t dport = (addr->sa_family == AF_INET)
                   ? ntohs(((const struct sockaddr_in *)addr)->sin_port)
                   : ntohs(((const struct sockaddr_in6 *)addr)->sin6_port);

    int type = SOCK_STREAM;
    socklen_t tl = sizeof(type);
    getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &tl);

    if (type == SOCK_DGRAM) {
        // 拒掉 QUIC，逼客户端回落 TCP
        if (cfg.blockQUIC && dport == 443) {
            YTP_CONN_NOTE("conn: %s udp443 → 阻断 QUIC", txt);
            errno = ECONNREFUSED;
            return -1;
        }
        int r = orig_connect(fd, addr, len);
        int e = errno;
        if (dport == 53) {
            // DNS：单独记结果。App 自己发 UDP DNS（Google 系会直连 8.8.8.8）
            // 时，如果这步建不起来，后面就一个域名都解析不了 —— 界面全是骨架屏。
            YTP_CONN_NOTE("conn: %s udp53 直连（%s）", txt,
                          r == 0 ? "建链成功" : strerror(e));
        } else {
            YTP_CONN_NOTE("conn: %s udp 直连", txt);
        }
        errno = e;
        return r;
    }

    // ---- 本机代理接管 ----
    // VPN / 公司代理 / Shadowrocket 这类工具是用 NEProxySettings 给所有 App
    // 下一个系统 HTTP 代理（127.0.0.1:1082 这种）。此时 App 压根不连目标 IP，
    // 而是把 "CONNECT www.youtube.com:443" 发给本机那个端口。
    // 原来「回环一律直连」的规则会把这种连接全放过去 ——
    // hook 装上了却一条外网连接都拦不到，就是这么来的。
    if (addr->sa_family == AF_INET && YTPIsLoopbackAddr(addr) && dport >= 1024) {
        BOOL selfProxy = NO;
        if (cfg.host[0]) {
            struct in_addr ph;
            if (inet_pton(AF_INET, cfg.host, &ph) == 1 && ph.s_addr == ((const struct sockaddr_in *)addr)->sin_addr.s_addr) {
                selfProxy = (cfg.port == dport);
            }
        }
        if (!selfProxy && YTPLocalProxyTakeover(fd, addr, &cfg) == 0) {
            YTP_CONN_NOTE("conn: %s 本机代理 → 接管转发到 %s:%u", txt, cfg.host, (unsigned int)cfg.port);
            return 0;
        }
        YTP_CONN_NOTE("conn: %s 直连（本机端口，未接管）", txt);
        return orig_connect(fd, addr, len);
    }

    struct sockaddr_in paddr;
    if (!ytp_resolve_proxy(&cfg, &paddr)) {
        YTP_CONN_NOTE("conn: %s 直连（代理地址解析失败 host=%s）", txt, cfg.host);
        return orig_connect(fd, addr, len);
    }

    if (addr->sa_family != AF_INET) {
        // IPv6 目标：SOCKS5 握手只实现了 IPv4 / 域名两种 ATYP，暂时走不了代理。
        // 但绝不静默直连 —— getaddrinfo 那边已经在剔除 AAAA，能走到这里
        // 说明是 App 自己拼的地址或者缓存，日志里得留证据。
        YTP_CONN_NOTE("conn: %s 直连（IPv6 目标，暂不支持走代理）", txt);
        return orig_connect(fd, addr, len);
    }

    struct in_addr dst = ((const struct sockaddr_in *)addr)->sin_addr;

    // 连代理自身 / 局域网 / 回环，一律直连
    if (paddr.sin_addr.s_addr == dst.s_addr) {
        YTP_CONN_NOTE("conn: %s 直连（这就是代理自身）", txt);
        return orig_connect(fd, addr, len);
    }
    if (YTPAddressIsLocal(dst)) {
        YTP_CONN_NOTE("conn: %s 直连（局域网/回环）", txt);
        return orig_connect(fd, addr, len);
    }

    char domain[256];
    if (!YTPLookupDomain(dst, domain, sizeof(domain))) {
        if (!inet_ntop(AF_INET, &dst, domain, sizeof(domain))) return orig_connect(fd, addr, len);
    }

    YTP_CONN_NOTE("conn: %s → 代理 %s:%u（域名 %s）", txt, cfg.host, (unsigned int)cfg.port, domain);

    int flags = fcntl(fd, F_GETFL, 0);
    BOOL wasNonBlocking = (flags >= 0) && ((flags & O_NONBLOCK) != 0);
    if (wasNonBlocking) fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);

    if (!ytp_connect_timeout(fd, (struct sockaddr *)&paddr, sizeof(paddr), 3)) {
        YTP_CONN_NOTE("conn: 连代理 %s:%u 失败（%s）", cfg.host, (unsigned int)cfg.port, strerror(errno));
        if (wasNonBlocking) fcntl(fd, F_SETFL, flags);
        ytp_breaker_note(NO);
        return ytp_fail_open(fd, addr, len, flags);
    }

    struct timeval tv = { .tv_sec = 3, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    if (!YTPHandshakeC(fd, cfg.type, domain, dport, cfg.user, cfg.pass)) {
        YTP_CONN_NOTE("conn: %s:%u 握手失败（%s）", domain, (unsigned int)dport,
                      cfg.type == YTPProxyTypeHTTP ? "HTTP CONNECT" : "SOCKS5");
        if (wasNonBlocking) fcntl(fd, F_SETFL, flags);
        errno = ECONNREFUSED;
        ytp_breaker_note(NO);
        return ytp_fail_open(fd, addr, len, flags);
    }

    ytp_breaker_note(YES);

    struct timeval none = { 0, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, sizeof(none));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &none, sizeof(none));
    if (wasNonBlocking) fcntl(fd, F_SETFL, flags);

    return 0;
}

static int ytp_connect(int fd, const struct sockaddr *addr, socklen_t len) {
    if (!orig_connect) {
        for (int i = 0; i < 40 && !orig_connect; i++) usleep(200);   // 最多 8ms
        if (!orig_connect) { errno = EAGAIN; return -1; }
    }
    if (t_in_ytp) return orig_connect(fd, addr, len);
    t_in_ytp = 1;
    int r = ytp_connect_impl(fd, addr, len);
    t_in_ytp = 0;
    return r;
}

static int gAddrLogLeft = 20;

static int ytp_getaddrinfo_impl(const char *node, const char *service,
                                const struct addrinfo *hints, struct addrinfo **res) {
    __sync_fetch_and_add(&gGaiHitCount, 1);

    int r = orig_getaddrinfo(node, service, hints, res);
    if (r != 0 || !res || !*res || !node) return r;

    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);
    BOOL intercepting = (cfg.ready && cfg.enabled && cfg.scope > YTP_SCOPE_OFF);

    // 走代理时把 AAAA 记录摘掉，只留 A。
    // YouTube / Google 系 App 默认优先 IPv6，而 connect 目前只能把 IPv4 目标
    // 塞进 SOCKS5。留着 AAAA，App 会直接拿 IPv6 连出去 —— 拦不到、不报错，
    // 表现就是「hook 装上了但代理一点没生效」。
    // 例外：调用方点名只要 AF_INET6，或者这个域名压根没有 A 记录，就别动。
    if (intercepting && !(hints && hints->ai_family == AF_INET6)) {
        BOOL hasV4 = NO;
        for (struct addrinfo *ai = *res; ai; ai = ai->ai_next) {
            if (ai->ai_family == AF_INET) { hasV4 = YES; break; }
        }
        if (hasV4) {
            struct addrinfo *prev = NULL, *cur = *res, *next = NULL;
            int dropped = 0;
            for (; cur; cur = next) {
                next = cur->ai_next;
                if (cur->ai_family != AF_INET6) { prev = cur; continue; }
                // 只摘链不 free：Darwin 每个节点独立分配，但逐个 free 依赖实现细节，
                // 摘掉这点内存（每条几十字节）比赌实现安全得多。
                if (prev) prev->ai_next = next; else *res = next;
                cur->ai_next = NULL;
                dropped++;
            }
            if (dropped > 0 && gAddrLogLeft > 0) {
                gAddrLogLeft--;
                YTPLogDebug("dns: %s 摘掉 %d 条 IPv6（走代理只能走 IPv4）", node, dropped);
            }
        }
    }

    for (struct addrinfo *ai = *res; ai; ai = ai->ai_next) {
        if (ai->ai_family == AF_INET && ai->ai_addr) {
            YTPRememberDomain(((struct sockaddr_in *)ai->ai_addr)->sin_addr, node);
        }
    }
    return r;
}

static int ytp_getaddrinfo(const char *node, const char *service,
                           const struct addrinfo *hints, struct addrinfo **res) {
    if (!orig_getaddrinfo) {
        for (int i = 0; i < 40 && !orig_getaddrinfo; i++) usleep(200);   // 最多 8ms
        if (!orig_getaddrinfo) return EAI_AGAIN;
    }
    if (t_in_ytp) return orig_getaddrinfo(node, service, hints, res);
    t_in_ytp = 1;
    int r = ytp_getaddrinfo_impl(node, service, hints, res);
    t_in_ytp = 0;
    return r;
}

static int gUdpLogLeft = 40;

static ssize_t ytp_sendto_impl(int fd, const void *buf, size_t len, int flags,
                               const struct sockaddr *to, socklen_t tolen) {
    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);

    // QUIC 走的是 sendto/connect(UDP)，不经过 TCP 的 connect。
    // 记下 443/53 这两个端口，就能判断「视频流量到底有没有被 QUIC 绕开」。
    if (to && to->sa_family == AF_INET && gUdpLogLeft > 0) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)to;
        uint16_t p = ntohs(a->sin_port);
        if (p == 443 || p == 53) {
            gUdpLogLeft--;
            char ip[64] = {0};
            inet_ntop(AF_INET, &a->sin_addr, ip, sizeof(ip));
            YTPLogDebug("udp: %s:%u len=%zu%s", ip, p, len,
                       (cfg.blockQUIC && p == 443) ? " → 阻断 QUIC" : "");
        }
    }

    if (cfg.scope > YTP_SCOPE_OFF && cfg.enabled && cfg.blockQUIC &&
        to && to->sa_family == AF_INET) {
        if (ntohs(((const struct sockaddr_in *)to)->sin_port) == 443) {
            errno = ECONNREFUSED;
            return -1;
        }
    }
    return orig_sendto(fd, buf, len, flags, to, tolen);
}

static ssize_t ytp_sendto(int fd, const void *buf, size_t len, int flags,
                          const struct sockaddr *to, socklen_t tolen) {
    if (!orig_sendto) {
        for (int i = 0; i < 40 && !orig_sendto; i++) usleep(200);   // 最多 8ms
        if (!orig_sendto) { errno = EAGAIN; return -1; }
    }
    if (t_in_ytp) return orig_sendto(fd, buf, len, flags, to, tolen);
    t_in_ytp = 1;
    ssize_t r = ytp_sendto_impl(fd, buf, len, flags, to, tolen);
    t_in_ytp = 0;
    return r;
}

static ssize_t ytp_sendmsg_impl(int fd, const struct msghdr *msg, int flags) {
    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);

    if (msg && msg->msg_name && gUdpLogLeft > 0) {
        const struct sockaddr *to = (const struct sockaddr *)msg->msg_name;
        if (to->sa_family == AF_INET) {
            const struct sockaddr_in *a = (const struct sockaddr_in *)to;
            uint16_t p = ntohs(a->sin_port);
            if (p == 443 || p == 53) {
                gUdpLogLeft--;
                char ip[64] = {0};
                inet_ntop(AF_INET, &a->sin_addr, ip, sizeof(ip));
                YTPLogDebug("udp(sendmsg): %s:%u%s", ip, p,
                           (cfg.blockQUIC && p == 443) ? " → 阻断 QUIC" : "");
            }
        }
    }

    if (cfg.scope > YTP_SCOPE_OFF && cfg.enabled && cfg.blockQUIC && msg && msg->msg_name) {
        const struct sockaddr *to = (const struct sockaddr *)msg->msg_name;
        if (to->sa_family == AF_INET &&
            ntohs(((const struct sockaddr_in *)to)->sin_port) == 443) {
            errno = ECONNREFUSED;
            return -1;
        }
    }
    return orig_sendmsg(fd, msg, flags);
}

static ssize_t ytp_sendmsg(int fd, const struct msghdr *msg, int flags) {
    if (!orig_sendmsg) {
        for (int i = 0; i < 40 && !orig_sendmsg; i++) usleep(200);   // 最多 8ms
        if (!orig_sendmsg) { errno = EAGAIN; return -1; }
    }
    if (t_in_ytp) return orig_sendmsg(fd, msg, flags);
    t_in_ytp = 1;
    ssize_t r = ytp_sendmsg_impl(fd, msg, flags);
    t_in_ytp = 0;
    return r;
}

#pragma mark - 兜底：Mach-O 槽位重绑定

// 原理：dyld 解析完导入符号后，__DATA_CONST,__got / __AUTH_CONST,__auth_got
// 里存的就是真实函数地址。把「值等于真实 connect」的槽位置换成我们的函数即可。
//
// 与 fishhook 的区别：
//   • 不解析 LC_DYSYMTAB 的间接符号表，iOS 15+ 的 chained fixups 不会越界；
//   • 所有读取都走 vm_read_overwrite（内核拷副本），地址算错只会返回失败；
//   • 写入前先按 4KB 页粒度 vm_protect，失败就跳过，绝不对只读页硬写。

typedef struct {
    const char *name;
    void       *target;
    void       *replacement;
    int         hits;      // 本进程内实际替换掉的槽位数，用来判断要不要 inline 兜底
} ytp_rebind_spec;

static ytp_rebind_spec gSpecs[8];
static int  gSpecCount     = 0;
static int  gPatched       = 0;
static int  gScannedImages = 0;
static int  gAuthSections  = 0;
static int  gAuthBlocked   = 0;

// iOS 15+ / LC_DYLD_CHAINED_FIXUPS 覆盖率诊断
static int  gGotSections     = 0;   // 扫过的 got 类 section 数
static int  gChainedSections = 0;   // 其中 type=S_REGULAR（chained fixups）的
static int  gChainedAuthSkip = 0;   // chained 认证槽：diversity 未知，跳过以免验签崩
static long gGotSlots        = 0;   // 读过的槽位总数
static long gGotNonzero      = 0;   // 其中非零的
static int  gGotImgLogLeft   = 20;  // 前 N 个「扫到 got 段」的镜像明细
static int  gKeyImgLogLeft   = 15;  // Cronet / Google / Network 等重点镜像额外明细

static uint32_t gNextImage = 0;
static BOOL gViaGot        = NO;
static pthread_mutex_t gScanLock = PTHREAD_MUTEX_INITIALIZER;

static BOOL ytp_read_mem(uintptr_t addr, void *dst, size_t len) {
    if (!addr || !dst || len == 0) return NO;
    vm_size_t out = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(),
                                         (vm_address_t)addr,
                                         (vm_size_t)len,
                                         (vm_address_t)(uintptr_t)dst,
                                         &out);
    return (kr == KERN_SUCCESS && out == (vm_size_t)len);
}

static void *ytp_strip(void *p) {
    if (!p) return NULL;
#if defined(__arm64e__) && __has_include(<ptrauth.h>)
    return ptrauth_strip(p, ptrauth_key_asia);
#else
    // arm64 版 dylib 注入到 arm64e 进程时，槽位里是带 PAC 的指针。
    // 用户态地址在 47 位内，清高位 + 符号扩展 bit46 就能还原成原地址。
    uint64_t v = (uint64_t)(uintptr_t)p;
    v &= 0x00007FFFFFFFFFFFULL;
    if (v & 0x0000400000000000ULL) v |= 0xFFFF800000000000ULL;
    return (void *)(uintptr_t)v;
#endif
}

static void *ytp_sign_for_slot(void *p) {
#if defined(__arm64e__) && __has_include(<ptrauth.h>)
    return ptrauth_sign_unauthenticated(p, ptrauth_key_asia, 0);
#else
    (void)p;
    return NULL;  // arm64 版无法为认证槽位签名，只能跳过
#endif
}

static BOOL ytp_write_slot(uintptr_t addr, void *value) {
    size_t pageSize = (size_t)getpagesize();
    if (pageSize == 0) pageSize = 4096;
    uintptr_t page = addr & ~(uintptr_t)(pageSize - 1);

    kern_return_t kr = vm_protect(mach_task_self(),
                                  (vm_address_t)page,
                                  (vm_size_t)pageSize,
                                  FALSE,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) {
        kr = vm_protect(mach_task_self(),
                        (vm_address_t)page,
                        (vm_size_t)pageSize,
                        FALSE,
                        VM_PROT_READ | VM_PROT_WRITE);
    }
    if (kr != KERN_SUCCESS) return NO;

    *(void **)addr = value;
    return YES;
}

static int gHitLogLeft = 40;

// iOS 15+ 用 LC_DYLD_CHAINED_FIXUPS 的镜像，__got / __auth_got 的 section
// type 是 S_REGULAR(0)，不再是 S_NON_LAZY_SYMBOL_POINTERS(6)。上一版只按
// flags 过滤，把这些镜像整片跳过了 —— 783 个镜像只换到 7 处，Cronet 和
// 各种网络 SDK 的 connect/sendto/sendmsg 根本没被拦到。表现就是：
//   · 系统代理 1082 的 CONNECT 隧道通了（CFNetwork 的槽位是老格式）
//   · 首页 API 一条请求都没有（Cronet 自己建连，没被拦）
//   · DNS connect 改写到本机中继成功，但 sendto 带原始地址发走，中继收不到
// 现在按 section 名字认，名字里带 got / symbol_ptr 的一律扫。
// dyld 在加载时已经把 chained fixups 槽位写成最终指针（arm64e 带 PAC），
// 运行时不会再动这些槽位，所以读出来 strip 后直接替换是安全的。
static BOOL ytp_is_got_section_name(const char *n) {
    if (!n) return NO;
    if (!strncmp(n, "__got", 5))            return YES;
    if (!strncmp(n, "__auth_got", 10))      return YES;
    if (!strncmp(n, "__la_symbol_ptr", 15)) return YES;
    if (!strncmp(n, "__nl_symbol_ptr", 15)) return YES;
    if (!strncmp(n, "__auth_ptr", 10))      return YES;
    return NO;
}

static void ytp_scan_section(const struct section_64 *sect, intptr_t slide, uint32_t imgIndex) {
    uint32_t type = sect->flags & SECTION_TYPE;
    BOOL byType   = (type == S_NON_LAZY_SYMBOL_POINTERS || type == S_LAZY_SYMBOL_POINTERS);
    BOOL byName   = ytp_is_got_section_name(sect->sectname);
    if (!byType && !byName) return;
    if (sect->size < sizeof(void *) || sect->size > (8u << 20)) return;

    BOOL auth = (strncmp(sect->sectname, "__auth_got", 10) == 0) ||
                (strncmp(sect->sectname, "__auth_ptr", 10) == 0) ||
                ((sect->flags & S_ATTR_AUTHENTICATED) != 0);

    gGotSections++;
    if (!byType) gChainedSections++;

    // chained fixups 的认证槽，dyld 签名时可能带槽位地址作 diversity。
    // 我们不知道那个值，写 div=0 的签名会让调用方验签失败直接 SIGILL，
    // 所以这一类整段跳过（只统计）。Cronet 等第三方库是 arm64 非认证槽，
    // 正是这次要补的那一批，不受影响。
    if (auth && !byType) {
        gChainedAuthSkip++;
        return;
    }
    if (auth) gAuthSections++;

    size_t bytes  = (size_t)sect->size;
    size_t count  = bytes / sizeof(void *);
    uintptr_t base = (uintptr_t)slide + (uintptr_t)sect->addr;
    if (!base) return;
    gGotSlots += (long)count;

    uintptr_t *buf = (uintptr_t *)malloc(bytes);
    if (!buf) return;
    if (!ytp_read_mem(base, buf, bytes)) {
        free(buf);
        return;
    }

    for (size_t k = 0; k < count; k++) {
        uintptr_t raw = buf[k];
        if (!raw) continue;
        gGotNonzero++;

        void *cur = ytp_strip((void *)raw);
        for (int i2 = 0; i2 < gSpecCount; i2++) {
            if (cur != gSpecs[i2].target) continue;

            void *value = gSpecs[i2].replacement;
            if (auth) {
                value = ytp_sign_for_slot(value);
                if (!value) { gAuthBlocked++; break; }
            }
            if (ytp_write_slot(base + k * sizeof(void *), value)) {
                gPatched++;
                gSpecs[i2].hits++;
                if (gHitLogLeft > 0) {
                    gHitLogLeft--;
                    const char *img   = _dyld_get_image_name(imgIndex);
                    const char *slash = img ? strrchr(img, '/') : NULL;
                    YTPLogDebug("got: 命中 %s %s %s -> %s%s",
                               slash ? slash + 1 : (img ? img : "?"),
                               sect->sectname,
                               gSpecs[i2].name,
                               auth ? "auth 槽" : "普通槽",
                               byType ? "" : "（chained）");
                }
            }
            break;
        }
    }

    free(buf);
}

static void ytp_scan_image_at(uint32_t index) {
    const struct mach_header *header = _dyld_get_image_header(index);
    intptr_t slide = _dyld_get_image_vmaddr_slide(index);
    if (!header) return;

    // 跳过自己。改自己的 __got 没有任何意义，还会让本 dylib 内部的调用
    // 绕回 ytp_connect，白白占日志、扰乱判断。
    const char *imgPath = _dyld_get_image_name(index);
    if (imgPath && strstr(imgPath, "IOSAppProxy") != NULL) return;

    uint32_t magic = 0;
    if (!ytp_read_mem((uintptr_t)header, &magic, sizeof(magic))) return;
    if (magic != MH_MAGIC_64) return;

    struct mach_header_64 mh;
    if (!ytp_read_mem((uintptr_t)header, &mh, sizeof(mh))) return;
    if (mh.ncmds == 0 || mh.sizeofcmds == 0 || mh.sizeofcmds > (32u << 20)) return;

    uint8_t *cmds = (uint8_t *)malloc(mh.sizeofcmds);
    if (!cmds) return;
    if (!ytp_read_mem((uintptr_t)header + sizeof(mh), cmds, mh.sizeofcmds)) {
        free(cmds);
        return;
    }

    gScannedImages++;
    int gotBefore = gGotSections;
    int hitBefore = gPatched;

    uint8_t *cursor = cmds;
    size_t remain = mh.sizeofcmds;
    for (uint32_t i = 0; i < mh.ncmds; i++) {
        if (remain < sizeof(struct load_command)) break;
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmdsize < sizeof(struct load_command) || lc->cmdsize > remain) break;

        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            size_t need = sizeof(*seg) + (size_t)seg->nsects * sizeof(struct section_64);
            if (need <= lc->cmdsize && seg->nsects <= 4096) {
                const struct section_64 *sect = (const struct section_64 *)(seg + 1);
                for (uint32_t j = 0; j < seg->nsects; j++) {
                    ytp_scan_section(&sect[j], slide, index);
                }
            }
        }

        cursor += lc->cmdsize;
        remain -= lc->cmdsize;
    }

    free(cmds);

    int gotHere = gGotSections - gotBefore;
    int hitHere = gPatched - hitBefore;
    if (gotHere > 0) {
        const char *nm = imgPath ? strrchr(imgPath, '/') : NULL;
        nm = nm ? nm + 1 : (imgPath ? imgPath : "?");
        BOOL key = (strstr(nm, "Cronet") || strstr(nm, "cronet") ||
                    strstr(nm, "Google") || strstr(nm, "Network") ||
                    strstr(nm, "grpc")   || strstr(nm, "quic")   ||
                    strstr(nm, "boringssl"));
        if (key && gKeyImgLogLeft > 0) {
            gKeyImgLogLeft--;
            YTPLogDebug("got: 镜像 %s → %d 个 got 段，命中 %d 处（重点）", nm, gotHere, hitHere);
        } else if (!key && gGotImgLogLeft > 0) {
            gGotImgLogLeft--;
            YTPLogDebug("got: 镜像 %s → %d 个 got 段，命中 %d 处", nm, gotHere, hitHere);
        }
    }
}

// 只在 App 自己的 bundle 里找（MAIN 模式）
static const char *ytp_bundle_path(void) {
    static char path[PATH_MAX] = {0};
    if (!path[0]) {
        NSString *bp = [NSBundle mainBundle].bundlePath;
        if (bp.length) snprintf(path, sizeof(path), "%s", bp.UTF8String);
    }
    return path;
}

static BOOL ytp_image_in_scope(uint32_t index, int scope) {
    if (scope <= YTP_SCOPE_OFF) return NO;
    if (scope >= YTP_SCOPE_ALL) return YES;
    if (index == 0) return YES;

    const char *path = _dyld_get_image_name(index);
    const char *bundle = ytp_bundle_path();
    if (!path || !bundle[0]) return NO;
    return strncmp(path, bundle, strlen(bundle)) == 0;
}

static void ytp_prepare_specs(void) {
    struct {
        const char *name;
        void *replacement;
    } table[] = {
        { "connect",     (void *)ytp_connect     },
        { "getaddrinfo", (void *)ytp_getaddrinfo },
        { "sendto",      (void *)ytp_sendto      },
        { "sendmsg",     (void *)ytp_sendmsg     },
        // v1.8.0：视频 / AVPlayer 唯一的入口。见 ytp_CFNetworkCopySystemProxySettings。
        { "CFNetworkCopySystemProxySettings", (void *)ytp_CFNetworkCopySystemProxySettings },
    };

    // CFNetwork 在 ctor 时通常已由主程序加载，但 dlsym 拿不到就白搭一次。
    // 显式 dlopen 一次，代价可忽略，能避免「第一次扫不到、之后再也不重试」。
    if (!dlsym(RTLD_DEFAULT, "CFNetworkCopySystemProxySettings")) {
        void *cf = dlopen("/System/Library/Frameworks/CFNetwork.framework/CFNetwork",
                          RTLD_NOW | RTLD_GLOBAL);
        YTPLogDebug("got: 预加载 CFNetwork %s", cf ? "成功" : "失败");
    }

    gSpecCount = 0;
    for (size_t i = 0; i < sizeof(table) / sizeof(table[0]); i++) {
        void *target = dlsym(RTLD_DEFAULT, table[i].name);
        if (!target) {
            YTPLogLine("got: dlsym 找不到 %s", table[i].name);
            continue;
        }
        gSpecs[gSpecCount].name        = table[i].name;
        gSpecs[gSpecCount].target      = target;
        gSpecs[gSpecCount].replacement = table[i].replacement;
        gSpecCount++;

        if (!strcmp(table[i].name, "connect"))
            orig_connect = (int (*)(int, const struct sockaddr *, socklen_t))target;
        if (!strcmp(table[i].name, "getaddrinfo"))
            orig_getaddrinfo = (int (*)(const char *, const char *, const struct addrinfo *, struct addrinfo **))target;
        if (!strcmp(table[i].name, "sendto"))
            orig_sendto = (ssize_t (*)(int, const void *, size_t, int, const struct sockaddr *, socklen_t))target;
        if (!strcmp(table[i].name, "sendmsg"))
            orig_sendmsg = (ssize_t (*)(int, const struct msghdr *, int))target;
        if (!strcmp(table[i].name, "CFNetworkCopySystemProxySettings"))
            orig_CFNetworkCopySystemProxySettings = (CFDictionaryRef (*)(void))target;
    }
}

// 扫描「还没扫过」的镜像。返回本轮新替换的数量。
static int ytp_scan_new_images(void) {
    int before = gPatched;

    pthread_mutex_lock(&gScanLock);
    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);
    int scope = cfg.scope;

    uint32_t total = _dyld_image_count();
    if (gNextImage > total) gNextImage = 0;
    for (uint32_t i = gNextImage; i < total; i++) {
        if (!ytp_image_in_scope(i, scope)) continue;
        ytp_scan_image_at(i);
    }
    gNextImage = total;
    pthread_mutex_unlock(&gScanLock);

    return gPatched - before;
}

static void ytp_reset_scan_cursor(void) {
    pthread_mutex_lock(&gScanLock);
    gNextImage = 0;
    gScannedImages = 0;
    gGotSections = 0;
    gChainedSections = 0;
    gChainedAuthSkip = 0;
    gGotSlots = 0;
    gGotNonzero = 0;
    gGotImgLogLeft = 20;
    gKeyImgLogLeft = 15;
    pthread_mutex_unlock(&gScanLock);
}

static dispatch_queue_t ytp_work_queue(void);   // 定义在文件后面

// 用户改完「Hook 范围」后手动触发：把游标归零，按新范围把全部镜像重扫一遍。
// 之前按「仅主程序」跳过的系统框架，这一轮才会被检查。
// 注意：这里会重扫几百个 image，必须异步到后台队列，否则设置界面直接卡死。
void YTPHookRescan(void) {
    dispatch_async(ytp_work_queue(), ^{
        @autoreleasepool {
            if (!gSpecCount) ytp_prepare_specs();
            if (!gSpecCount) return;

            // inline hook 是全局的，已经生效就不用再扫
            if (pMSHookFunction && orig_connect && !gViaGot) return;

            gViaGot = YES;
            ytp_reset_scan_cursor();
            int added = ytp_scan_new_images();
            YTPLogDebug("got: 手动重扫，新替换 %d 处（累计 %d）", added, gPatched);

            if (gPatched > 0) {
                g_engineName   = @"槽位重绑定";
                g_engineDetail = [NSString stringWithFormat:@"%d 处", gPatched];
            } else {
                g_engineName   = @"未挂载";
                g_engineDetail = @"未找到可改写的导入表项";
            }
        }
    });
}

#pragma mark - 安装

static BOOL ytp_try_inline_hooks(void);
static BOOL ytp_ensure_system_proxy_hook(void);

static void ytp_install_hooks(void) {
    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);

    if (!cfg.ready) {
        YTPLogLine("hook: 配置快照还没就绪，跳过安装");
        g_engineName = @"未挂载";
        g_engineDetail = @"配置未就绪";
        return;
    }

    YTPLogLine("hook: 开始安装（范围=%s enabled=%d %s %s:%u）",
               ytp_scope_name(cfg.scope).UTF8String, cfg.enabled,
               cfg.type == YTPProxyTypeHTTP ? "http" : "socks5",
               cfg.host, (unsigned int)cfg.port);

    if (cfg.scope <= YTP_SCOPE_OFF) {
        g_engineName   = @"未挂载";
        g_engineDetail = @"Hook 已手动关闭";
        YTPLogLine("hook: 范围=关闭，本进程不拦截任何网络");
        return;
    }

    // ① 先走槽位重绑定。
    // 只改 __got / __auth_got 里指向 connect 的那几个 8 字节槽位，不碰代码段，
    // 不依赖任何 hook 框架，也不可能卡死。绝大多数 App 的第三方库（Cronet、
    // 各种网络 SDK）都是通过导入槽位调 libsystem 的，覆盖率够用。
    gViaGot = YES;
    ytp_prepare_specs();

    uint32_t total = _dyld_image_count();
    YTPLogDebug("got: 开始扫描（共 %u 个镜像）", total);
    ytp_scan_new_images();

    YTPLogDebug("got: 扫描 %d 个镜像，替换 %d 处；got 段 %d 个（chained %d 个），槽位 %ld 个/非零 %ld，认证段 %d 个，认证槽位跳过 %d 个，chained 认证段跳过 %d 个",
               gScannedImages, gPatched, gGotSections, gChainedSections,
               gGotSlots, gGotNonzero, gAuthSections, gAuthBlocked, gChainedAuthSkip);

    if (gPatched > 0) {
        g_engineName   = @"槽位重绑定";
        g_engineDetail = [NSString stringWithFormat:@"%d 处", gPatched];
        YTPLogLine("hook: 安装完成，引擎=槽位重绑定（%d 处）", gPatched);
    }

    // v1.8.0：视频 / AVPlayer 只认系统代理，这一层要单独确认挂没挂上。
    // 它和上面的 21 处是两回事：那 21 处都在 X 自己的 dylib 里，
    // 覆盖的是帖子和 API；视频走 CFNetwork 内部的栈，只有这一层能拦。
    int sysHits = 0;
    for (int i2 = 0; i2 < gSpecCount; i2++) {
        if (!strcmp(gSpecs[i2].name, "CFNetworkCopySystemProxySettings")) {
            sysHits = gSpecs[i2].hits;
            break;
        }
    }
    // inline 改的是函数入口，所有调用方（含 CFNetwork / AVFoundation 内部）
    // 都会经过；槽位重绑定只覆盖「显式导入这个符号」的那几个调用点。
    // 所以这里优先 inline，槽位只作补充。
    if (ytp_ensure_system_proxy_hook()) {
        YTPLogDebug("sysproxy: inline 已挂上（槽位命中 %d 处）", sysHits);
    } else if (sysHits > 0) {
        YTPLogDebug("sysproxy: inline 不可用，仅靠槽位命中 %d 处（只覆盖主程序里的直接调用）", sysHits);
    } else {
        YTPLogLine("sysproxy: 本层挂不上（无 MSHookFunction 且槽位为 0），读系统代理的库仍会直连");
    }

    if (gPatched > 0) return;

    // ② 一处都没换上，才拿 inline hook 当兜底（独立线程 + 5 秒超时）。
    YTPLogLine("got: 一处都没换上，尝试 inline hook 兜底");
    if (ytp_resolve_hook_engine() && ytp_try_inline_hooks()) {
        gViaGot        = NO;
        g_engineName   = @"ElleKit / Substrate";
        g_engineDetail = @"inline hook";
        YTPLogLine("hook: 安装完成，引擎=inline hook");
        return;
    }

    // ③ 两条路都没成
    g_engineName = @"未挂载";
    if (gAuthBlocked > 0) {
        g_engineDetail = @"当前进程为 arm64e 架构，请使用 arm64e 版本";
        YTPLogLine("got: 命中的都是 arm64e 认证槽位，arm64 版没法签名 —— 请改用 arm64e 版 dylib");
    } else {
        g_engineDetail = @"未找到可改写的导入表项";
        YTPLogLine("got: 一处都没换上。可以把「Hook 范围」改成「仅主程序」再试，或看上面每个镜像的扫描结果");
    }
}

#pragma mark - 初始化

// 后台串行队列。
// 这里要干的两件事都不能上主队列：
//   1. YTPHookConfigPublish 读 NSUserDefaults，背后是 cfprefsd 的同步 XPC；
//   2. 槽位重绑定要遍历几百个 image，每个 section 都 vm_read + 可能 vm_protect。
// 放在主队列上，首屏就渲染不出来 —— 表现就是「打开 App 卡住进不去」。
static dispatch_queue_t ytp_work_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr =
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        q = dispatch_queue_create("com.keminl.iosappproxy.work", attr);
    });
    return q;
}

// inline hook 兜底：放独立线程里跑，最多等 5 秒。
//
// 为什么必须这么写：1.5.1 的日志每条都 fflush 直写文件，最后一次启动停在
// 「hook: 使用 inline hook（ElleKit / Substrate）」之后就一个字都没有了 ——
// 说明 pMSHookFunction((void*)connect, ...) 这一行没返回。ElleKit 在对
// libsystem 的 connect 做 inline patch 时（首次调用要自己初始化、要改代码段）
// 会卡死，主线程被一起带走，App 完全无响应，20 秒后 watchdog 杀掉。
// 再上层的 @try 也拦不住这种卡死，因为它不是异常，就是不走。
//
// 所以：不再信任它。只在一个可放弃的线程里试，超时就当它不存在。
typedef struct {
    const char *name;
    void       *symbol;
    void       *replace;
    void      **result;
} ytp_inline_job;

// 只调用一次，放静态区，避免分离线程还在跑的时候栈已经回收
static ytp_inline_job gInlineJobs[5];
static dispatch_semaphore_t gInlineSem = NULL;

static void *ytp_inline_thread(void *arg) {
    @autoreleasepool {
        ytp_inline_job *jobs = (ytp_inline_job *)arg;
        for (int i = 0; jobs[i].name; i++) {
            YTPLogDebug("inline: 准备 hook %s", jobs[i].name);
            pMSHookFunction(jobs[i].symbol, jobs[i].replace, jobs[i].result);
            YTPLogDebug("inline: %s 完成（原函数=%p）", jobs[i].name,
                       jobs[i].result ? (void *)*jobs[i].result : NULL);
        }
    }
    dispatch_semaphore_signal(gInlineSem);
    return NULL;
}

static BOOL ytp_try_inline_hooks(void) {
    if (!pMSHookFunction) return NO;

    gInlineJobs[0] = (ytp_inline_job){ "connect",     (void *)connect,     (void *)ytp_connect,     (void **)&orig_connect };
    gInlineJobs[1] = (ytp_inline_job){ "getaddrinfo", (void *)getaddrinfo, (void *)ytp_getaddrinfo, (void **)&orig_getaddrinfo };
    gInlineJobs[2] = (ytp_inline_job){ "sendto",      (void *)sendto,      (void *)ytp_sendto,      (void **)&orig_sendto };
    gInlineJobs[3] = (ytp_inline_job){ "sendmsg",     (void *)sendmsg,     (void *)ytp_sendmsg,     (void **)&orig_sendmsg };
    gInlineJobs[4] = (ytp_inline_job){ NULL, NULL, NULL, NULL };

    gInlineSem = dispatch_semaphore_create(0);

    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    int rc = pthread_create(&th, &attr, ytp_inline_thread, gInlineJobs);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        YTPLogDebug("inline: 起不来线程 rc=%d，放弃 inline hook", rc);
        return NO;
    }

    long timedOut = dispatch_semaphore_wait(
        gInlineSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)));
    if (timedOut != 0) {
        YTPLogDebug("inline: 5 秒没返回，ElleKit 卡住，不等了");
        return NO;
    }

    YTPLogDebug("inline: 全部返回，orig_connect=%p", (void *)orig_connect);
    return (orig_connect != NULL);
}

#pragma mark - 系统代理层兜底（v1.8.0）

//  只对 CFNetworkCopySystemProxySettings 一个符号做 inline。
//
//  为什么需要兜底：iOS 15+ 系统框架（CFNetwork / AVFoundation）的导入槽位是
//  chained fixups 认证槽，diversity 链接时随机生成、我们不知道，硬写会在下次
//  调用时验签失败直接崩，所以扫描整体跳过了它们（日志里「chained 认证段跳过
//  1247 个」）。这个符号很可能就在那批里 —— 此时槽位命中 0，必须另开一条路。
//
//  和 1.5.1 卡死的那次不同：那次一次 hook connect / getaddrinfo / sendto /
//  sendmsg 四个高频符号，connect 每秒被几十个线程调用；这里只 hook 一个低频
//  符号（每条连接查一次代理），同样放可放弃的独立线程 + 3 秒超时。
typedef struct {
    const char *name;
    void       *symbol;
    void       *replace;
    void      **result;
    dispatch_semaphore_t sem;
} ytp_one_job;

static void *ytp_one_thread(void *arg) {
    ytp_one_job *j = (ytp_one_job *)arg;
    @autoreleasepool {
        YTPLogDebug("inline: 准备 hook %s", j->name);
        pMSHookFunction(j->symbol, j->replace, j->result);
        YTPLogDebug("inline: %s 完成（原函数=%p）", j->name,
                   j->result ? (void *)*j->result : NULL);
    }
    dispatch_semaphore_signal(j->sem);
    return NULL;
}

// 超时后线程仍在跑，job 故意不释放（几十字节），避免回调时踩到已回收的内存。
static BOOL ytp_inline_one(const char *name, void *symbol,
                           void *replace, void **result) {
    if (!pMSHookFunction || !symbol) return NO;

    ytp_one_job *j = (ytp_one_job *)calloc(1, sizeof(ytp_one_job));
    if (!j) return NO;
    j->name = name; j->symbol = symbol; j->replace = replace; j->result = result;
    j->sem = dispatch_semaphore_create(0);

    pthread_t th;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    int rc = pthread_create(&th, &attr, ytp_one_thread, j);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        YTPLogDebug("inline: %s 起不来线程 rc=%d", name, rc);
        return NO;
    }

    long timedOut = dispatch_semaphore_wait(
        j->sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)));
    if (timedOut != 0) {
        YTPLogDebug("inline: %s 3 秒没返回，放弃（不阻塞主流程）", name);
        return NO;
    }
    return YES;
}

static BOOL ytp_ensure_system_proxy_hook(void) {
    if (!orig_CFNetworkCopySystemProxySettings) {
        void *target = dlsym(RTLD_DEFAULT, "CFNetworkCopySystemProxySettings");
        if (!target) {
            YTPLogLine("sysproxy: 找不到符号，本层不可用");
            return NO;
        }
        orig_CFNetworkCopySystemProxySettings = (CFDictionaryRef (*)(void))target;
    }

    BOOL ok = ytp_inline_one("CFNetworkCopySystemProxySettings",
                             (void *)orig_CFNetworkCopySystemProxySettings,
                             (void *)ytp_CFNetworkCopySystemProxySettings,
                             (void **)&orig_CFNetworkCopySystemProxySettings);
    if (ok) YTPLogDebug("sysproxy: inline hook 生效，视频请求会走本层");
    return ok;
}

// 真正干活的安装流程（只在后台队列执行）
static void ytp_install_body(void) {
    @autoreleasepool {
        YTPLogLine("bg: 开始安装");

        @try {
            YTPHookConfigPublish();
        } @catch (NSException *e) {
            YTPLogLine("bg: 发布配置异常 %s", e.reason.UTF8String ?: "?");
        }

        ytp_hook_config cfg;
        YTPHookConfigSnapshot(&cfg);
        YTPLogLine("bg: 配置 enabled=%d scope=%s type=%s host=%s port=%u blockQUIC=%d "
                   "video=%d videoAll=%d log=%d",
                   cfg.enabled, ytp_scope_name(cfg.scope).UTF8String,
                   cfg.type == YTPProxyTypeHTTP ? "http" : "socks5",
                   cfg.host, (unsigned int)cfg.port, cfg.blockQUIC,
                   cfg.videoRelay, cfg.videoRelayAll, cfg.logLevel);

        // 装得早（0.25 秒）就可能撞上 cfprefsd 还没把 plist 读出来。
        // 这时候别认命，短间隔重试几次 —— 晚装上几百毫秒，总比一条都拦不到强。
        if (!cfg.ready) {
            static int sReadyRetries = 0;
            if (sReadyRetries < 8) {
                sReadyRetries++;
                YTPLogLine("bg: 配置还没就绪（第 %d 次），0.4 秒后重试", sReadyRetries);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                               ytp_work_queue(), ^{
                    ytp_install_body();
                });
                return;
            }
        }

        @try {
            ytp_install_hooks();
        } @catch (NSException *e) {
            YTPLogLine("bg: 装 hook 异常 %s", e.reason.UTF8String ?: "?");
        }

        YTPLogLine("bg: 引擎=%s", YTPHookSummary().UTF8String ?: "?");

        // 装完就给一次明确反馈：生效了还是没生效，不用再翻日志猜。
        // 同时把启动探测的结论交给网络监控当初始态 —— 提示可以关，自动重连不能关。
        // 延后 1.5 秒再提示，等首屏视图树建好，toast 才挂得上去。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            ytp_hook_config c;
            YTPHookConfigSnapshot(&c);
            BOOL proxyOn = (c.enabled && c.scope > YTP_SCOPE_OFF && c.host[0] != '\0');
            BOOL showNotice = c.launchNotice;

            // 代理没开是用户自己的选择，不提示、也不跑监控（用户明确要求）。
            if (!proxyOn) { ytp_netwatch_seed(YES); return; }

            // 提示只说一件事：**连到哪儿、多快**。
            // 以前这里堆「会话层已启用 · 隧道层 N 处」，那是给自己看的；
            // 对用户而言有用的信息就一句「已连接代理：socks5://…，延迟 25 ms」。
            // 延迟现场量：连代理 + 握手到中性目标，量不到就报连不上，
            // 也顺便把「配置填错」这件事在启动时就暴露出来。
            NSString *endpoint = [NSString stringWithFormat:@"%@://%s:%u",
                                  c.type == YTPProxyTypeHTTP ? @"http" : @"socks5",
                                  c.host, (unsigned int)c.port];
            dispatch_async(ytp_work_queue(), ^{
                char err[96] = {0};
                double ms = YTPProbeOnce(c.host, c.port, c.type,
                                         YTP_NOTICE_PROBE_HOST, YTP_NOTICE_PROBE_PORT,
                                         3.0, err, sizeof(err));
                YTPLogDebug("notice: 启动探测 %s %.0f ms %s",
                            endpoint.UTF8String, ms, ms >= 0 ? "" : err);

                // 无论提不提示，都把探测结论交给监控：连不上就进入退避重试，
                // 用户切出去把代理开起来，回来（甚至不用回来）就能自动恢复。
                ytp_netwatch_seed(ms >= 0);
                if (!showNotice) return;

                // 两行：第一行说状态与延迟，第二行给具体地址。
                // 地址单独一行，窄屏也不会把「ms」挤成孤零零的第三行。
                NSString *msg = (ms >= 0)
                    ? [NSString stringWithFormat:@"代理已连接，延迟%dms\n%@", (int)ms, endpoint]
                    : [NSString stringWithFormat:@"代理连接失败\n%@", endpoint];

                dispatch_async(dispatch_get_main_queue(), ^{
                    ytp_hook_config c2;
                    YTPHookConfigSnapshot(&c2);
                    if (!c2.launchNotice) return;
                    if (ms >= 0) YTPNotifyTweakReady(msg);
                    else         YTPNotifyProxyUnreachable(msg);
                });
            });
        });

        // 后续新加载的框架（Cronet / WebKit 等）补扫几次。
        // 不用 _dyld_register_func_for_add_image：那玩意在 dyld 持有锁的时候
        // 回调进来，在回调里做 vm_protect 很不安全。
        if (gViaGot) {
            static const int kDelays[] = { 2, 5, 10, 20, 40 };
            for (size_t i = 0; i < sizeof(kDelays) / sizeof(kDelays[0]); i++) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                             (int64_t)kDelays[i] * NSEC_PER_SEC),
                               ytp_work_queue(), ^{
                    int added = ytp_scan_new_images();
                    if (added > 0) {
                        YTPLogDebug("got: 补扫 +%d 处（累计 %d）", added, gPatched);
                        g_engineDetail = [NSString stringWithFormat:@"%d 处", gPatched];
                    }
                });
            }
        }

        YTPLogLine("bg: 安装结束");
    }
}

// 只在主线程调用
static BOOL gInstallScheduled = NO;

static void ytp_schedule_install_after(double delay, const char *why) {
    if (gInstallScheduled) return;
    gInstallScheduled = YES;

    YTPLogDebug("ui: 安排安装（%s），%.2f 秒后在后台执行", why, delay);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   ytp_work_queue(), ^{
        ytp_install_body();
    });
}

#pragma mark - 唤醒自愈

//  iOS 锁屏 = 进程挂起。唤醒回来之后有三件事不会自己恢复：
//
//    1. 老的 TCP 连接全死了。代理那头几十秒没心跳早就收了，而 App 还拿着
//       这些 fd 当有效连接复用 —— 请求发出去没有响应，看起来就是「代理挂了」。
//    2. 手机可能换了网络（Wi-Fi → 蜂窝、换了个 SSID）。代理如果填的是域名，
//       缓存里的 IP 已经作废。
//    3. 本机监听套接字可能被内核悄悄收走，accept 线程退出而端口号还留着。
//
//  这里统一做四件事：重读配置、清代理 DNS 缓存、重置熔断、检查并重建监听。
//  监听重建放后台队列 —— 要 bind、要起线程，不该占主线程。
static void ytp_install_wake_observer(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;

    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) {
        // 重读配置：用户可能在设置里改过，或者 App 在后台被系统回收过状态
        [[YTProxyConfig shared] reload];
        YTPHookConfigPublish();
        ytp_dns_cache_clear();
        ytp_breaker_reset();

        // 后台恢复时屏幕提示看不到，留到这一刻补发（和启动成功同一格式）。
        if (gPendingReconnectNotice) {
            NSString *pending = gPendingReconnectNotice;
            gPendingReconnectNotice = nil;
            YTPNotifyTweakReady(pending);
        }

        dispatch_async(ytp_work_queue(), ^{
            // 每次回前台都无条件重建监听，不赌 SO_ACCEPTCONN 的判断：
            // 内核有时会保留 LISTEN 态、accept 却已经永久阻塞，Heal 会看漏。
            int port = YTPLocalProxyRebuild();

            ytp_hook_config c;
            YTPHookConfigSnapshot(&c);
            if (c.ready && c.enabled && c.host[0]) {
                YTPLogLine("wake: 回到前台，监听=%d，代理=%s:%u，立即复查连接",
                           port, c.host, (unsigned int)c.port);
            } else {
                YTPLogDebug("wake: 回到前台，监听=%d（代理未启用）", port);
            }

            // 用户典型场景：原来连不上 → 切出去开代理 → 回来。
            // 复查交给网络监控：通了自动清熔断/重建监听，并按启动格式提示
            // 「代理已连接，延迟 Nms / 服务器地址」；不通则继续退避重试。
            ytp_netwatch_kick(YES, "回到前台");
        });
    }];
}

__attribute__((constructor)) static void ytp_init(void) {
    // 日志等级必须在第一行之前定下来：用户选「无」时，连启动面包屑都不该写。
    // 这里读一次 NSUserDefaults —— 和下面 #else 分支里 ctor 同步 publish 是同一件事，
    // 都发生在 App 建第一个 NSURLSession 之前，不会递归进网络栈。
    @try {
        YTPLogSetLevel((YTPLogLevel)[YTProxyConfig shared].logLevel);
    } @catch (NSException *e) {
    }

    if (YTPLogCurrentLevel() > YTPLogLevelNone) YTPLogOpen();

    YTPLogLine("==== IOSAppProxy %s 启动 ====", YTP_VERSION);
    YTPLogLine("ctor: pid=%d safeMode=%d mainThread=%d",
               (int)getpid(), YTP_SAFE_MODE, (int)[NSThread isMainThread]);

    @autoreleasepool {
#if YTP_SAFE_MODE
        g_engineName   = @"安全模式";
        g_engineDetail = @"未启用任何 Hook";
        YTPLogLine("ctor: SAFE_MODE，跳过全部 hook");
#else
        // ① 高层代理：必须在 App 创建第一个 NSURLSession 之前同步装好。
        //    纯 ObjC method swizzle，不碰 UIKit、不装 C hook、不扫镜像，
        //    构造函数里同步执行是安全的（参考实现 PerAppProxy 也是 ctor install）。
        //    这一层管首页 API / 订阅列表 / 缩略图 —— 它们全走 NSURLSession，
        //    只在 C 层 connect 上打转永远拦不到（chained fixups 覆盖率极低）。
        //    ctor 阶段 C hook 尚未安装，这里同步读一次 NSUserDefaults
        //    不会递归进网络栈；publish 后 getter 立刻能拿到配置。
        @try {
            YTPHookConfigPublish();
            YTPSessionProxyInstall();
        } @catch (NSException *e) {
            YTPLogLine("ctor: 高层代理安装异常 %s", e.reason.UTF8String ?: "?");
        }

        // ② 低层 hook：后台队列延后 0.25 秒装。
        // 越早装越好：1.5.4 的日志证明 YouTube 启动后头 6 秒就把 TCP 连接
        // 全建好了（HTTP/2 长连接复用），之后再也不会调用 connect。
        // 扫描 794 个镜像实测 75ms，放后台队列完全赶得及第一批连接。
        // 这一层管 Cronet / AVPlayer 走 127.0.0.1:1082 的 CONNECT 隧道（视频）。
        ytp_schedule_install_after(0.25, "启动早期");

        // ③ 自检：8 秒后开始记计数器心跳、并发探测隧道建立耗时。
        //    这条路上（CFNetwork 内置代理）我们没有任何日志，只能自己造
        //    几条连接去量上游。代理没启用时它自己会立刻退出。
        YTPProbeStart();

        // ④ 视频转发：只 hook AVURLAsset 的两个 URL 入口，命中媒体地址时
        //    改写成 127.0.0.1 上的本地服务，字节由「带代理字典的 NSURLSession」
        //    拉回来。1.8.2 的探针（IOSAppProxy-19.log）证明视频确实在本进程
        //    用 AVURLAsset 加载，所以这条路能生效；「系统代理指向自己」那条
        //    已被证伪（被查询 14 次、0 连接进来），1.8.1 的监听保留只为诊断。
        //    是否真的改写由配置里的「视频转发」决定，开关可随时切换。
        @try {
            YTPMediaRelayInstall();
        } @catch (NSException *e) {
            YTPLogLine("ctor: 视频转发安装异常 %s", e.reason.UTF8String ?: "?");
        }

        // ⑤ 唤醒自愈 + 监听看护。
        //    锁屏会把进程挂起，唤醒后三件事不会自己恢复：
        //      · 老的 TCP 连接已经死了（代理那头早把连接收了）
        //      · 手机可能换了网络，代理域名对应的 IP 变了
        //      · 本机监听套接字被内核悄悄收走，accept 线程退出
        //    用户看到的就是「锁屏回来代理失效，重启 App 才好」。
        ytp_install_wake_observer();
        YTPLocalProxyWatchStart();

        // ⑥ 外链探针：只记录「App 把哪个链接交给了系统浏览器」。
        //    那些页面在 SafariViewService / Safari 进程里，注入的 dylib
        //    执行不到，所以一定不走本代理。记下来是为了下次不用猜。
        @try {
            YTPLinkProbeInstall();
        } @catch (NSException *e) {
            YTPLogLine("ctor: 外链探针安装异常 %s", e.reason.UTF8String ?: "?");
        }
#endif

        // 手势入口两种模式都要有（安全版就是靠它进设置界面的）。
        // 只在主队列注册，但「挂到哪个窗口」由它自己轮询解决，
        // 不要求此刻已经有窗口 —— App 启动慢的时候窗口要好几秒才出来。
        dispatch_async(dispatch_get_main_queue(), ^{
            @autoreleasepool {
                @try {
                    [[YTPGestureController shared] start];
                    YTPLogDebug("ui: 手势监视已启动");
                } @catch (NSException *e) {
                    YTPLogLine("ui: 挂手势异常 %s", e.reason.UTF8String ?: "?");
                }
            }
        });

        YTPLogLine("ctor: 初始化结束");
    }
}
