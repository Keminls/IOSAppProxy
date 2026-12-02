//
//  Tweak.xm
//  把 connect / getaddrinfo / sendto / sendmsg 改写成 SOCKS5 隧道。
//  配置、隧道、界面都在各自文件里，这里只负责「挂钩 + 初始化」。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>

#import "fishhook.h"

#import "YTProxyConfig.h"
#import "YTPGestureController.h"
#import "YTPRuntime.h"
#import "YTPTunnel.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <pthread.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#pragma mark - 运行期状态

static NSString *g_engineName = @"未挂载";

NSString *YTPHookEngineName(void)  { return g_engineName; }
NSString *YTPCurrentBundleID(void) { return [NSBundle mainBundle].bundleIdentifier ?: @"未知 App"; }

#pragma mark - Hook 引擎（运行时解析，不硬依赖 libsubstrate）

// 关键点：不链接 substrate。注入器只搬 dylib、不搬依赖，
// 一旦 dyld 找不到 /var/jb/usr/lib/libsubstrate.dylib，App 会直接闪退，
// 连日志都来不及打。所以改成运行时 dlopen + dlsym，找不到就安静退出。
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
        if (!pMSHookFunction) pMSHookFunction = (ytp_MSHookFunction_t)dlsym(h, "MSHookFunction");
        if (pMSHookFunction) return YES;
    }
    if (!pMSHookFunction) pMSHookFunction = (ytp_MSHookFunction_t)dlsym(RTLD_DEFAULT, "MSHookFunction");
    return (pMSHookFunction != NULL);
}

#pragma mark - connect / getaddrinfo / sendto / sendmsg 挂钩

static int (*orig_connect)(int, const struct sockaddr *, socklen_t);
static int (*orig_getaddrinfo)(const char *, const char *, const struct addrinfo *, struct addrinfo **);
static ssize_t (*orig_sendto)(int, const void *, size_t, int, const struct sockaddr *, socklen_t);
static ssize_t (*orig_sendmsg)(int, const struct msghdr *, int);

// 线程级重入闸门：钩子里读配置会走 cfprefsd 的 XPC，
// 而 XPC 自己又调 sendmsg/sendto，不挡住就是无限递归 + dispatch_once 死锁。
static __thread int t_in_ytp = 0;

void YTPSetBypassHook(BOOL bypass) {
    t_in_ytp = bypass ? 1 : 0;
}

static int ytp_getaddrinfo_impl(const char *node, const char *service,
                                const struct addrinfo *hints, struct addrinfo **res) {
    int r = orig_getaddrinfo(node, service, hints, res);
    if (r == 0 && res && *res && node) {
        for (struct addrinfo *ai = *res; ai; ai = ai->ai_next) {
            if (ai->ai_family == AF_INET && ai->ai_addr) {
                YTPRememberDomain(((struct sockaddr_in *)ai->ai_addr)->sin_addr, node);
            }
        }
    }
    return r;
}

static int ytp_getaddrinfo(const char *node, const char *service,
                           const struct addrinfo *hints, struct addrinfo **res) {
    if (!orig_getaddrinfo) {
        for (int i = 0; i < 200 && !orig_getaddrinfo; i++) usleep(500);
        if (!orig_getaddrinfo) return EAI_AGAIN;
    }
    if (t_in_ytp) return orig_getaddrinfo(node, service, hints, res);
    t_in_ytp = 1;
    int r = ytp_getaddrinfo_impl(node, service, hints, res);
    t_in_ytp = 0;
    return r;
}

static BOOL ytp_resolve_proxy(YTProxyConfig *cfg, struct sockaddr_in *out) {
    memset(out, 0, sizeof(*out));
    out->sin_family = AF_INET;
    out->sin_port   = htons(cfg.port);
    if (inet_pton(AF_INET, cfg.host.UTF8String, &out->sin_addr) == 1) return YES;

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family   = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *res = NULL;
    if (!orig_getaddrinfo) return NO;
    if (orig_getaddrinfo(cfg.host.UTF8String, NULL, &hints, &res) != 0 || !res) return NO;
    out->sin_addr = ((struct sockaddr_in *)res->ai_addr)->sin_addr;
    freeaddrinfo(res);
    return YES;
}

static int ytp_connect_impl(int fd, const struct sockaddr *addr, socklen_t len) {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    if (!cfg.enabled || !addr) return orig_connect(fd, addr, len);
    if (addr->sa_family != AF_INET) return orig_connect(fd, addr, len);  // IPv6 暂直连

    const struct sockaddr_in *sin = (const struct sockaddr_in *)addr;
    uint16_t dport = ntohs(sin->sin_port);
    struct in_addr dst = sin->sin_addr;

    int type = SOCK_STREAM;
    socklen_t tl = sizeof(type);
    getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &tl);

    if (type == SOCK_DGRAM) {
        // 拒掉 QUIC，逼客户端回落 TCP
        if (cfg.blockQUIC && dport == 443) {
            errno = ECONNREFUSED;
            return -1;
        }
        return orig_connect(fd, addr, len);
    }

    struct sockaddr_in paddr;
    if (!ytp_resolve_proxy(cfg, &paddr)) return orig_connect(fd, addr, len);

    // 连代理自身 / 局域网 / 回环，一律直连
    if (paddr.sin_addr.s_addr == dst.s_addr) return orig_connect(fd, addr, len);
    if (YTPAddressIsLocal(dst))              return orig_connect(fd, addr, len);

    char domain[256];
    if (!YTPLookupDomain(dst, domain, sizeof(domain))) {
        if (!inet_ntop(AF_INET, &dst, domain, sizeof(domain))) return orig_connect(fd, addr, len);
    }

    int flags = fcntl(fd, F_GETFL, 0);
    BOOL wasNonBlocking = (flags >= 0) && ((flags & O_NONBLOCK) != 0);
    if (wasNonBlocking) fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);

    struct timeval tv = { .tv_sec = 6, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    if (orig_connect(fd, (struct sockaddr *)&paddr, sizeof(paddr)) != 0) {
        int err = errno;
        if (wasNonBlocking) fcntl(fd, F_SETFL, flags);
        errno = err;
        return -1;
    }

    if (!YTPSocks5Handshake(fd, domain, dport, cfg.username, cfg.password)) {
        if (wasNonBlocking) fcntl(fd, F_SETFL, flags);
        errno = ECONNREFUSED;
        return -1;
    }

    struct timeval none = { 0, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, sizeof(none));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &none, sizeof(none));
    if (wasNonBlocking) fcntl(fd, F_SETFL, flags);

    return 0;
}

static int ytp_connect(int fd, const struct sockaddr *addr, socklen_t len) {
    // 钩子已装上但原函数指针还没回填的极短窗口：等一下，绝不解引用空指针
    if (!orig_connect) {
        for (int i = 0; i < 200 && !orig_connect; i++) usleep(500);
        if (!orig_connect) { errno = EAGAIN; return -1; }
    }
    if (t_in_ytp) return orig_connect(fd, addr, len);
    t_in_ytp = 1;
    int r = ytp_connect_impl(fd, addr, len);
    t_in_ytp = 0;
    return r;
}

static ssize_t ytp_sendto_impl(int fd, const void *buf, size_t len, int flags,
                               const struct sockaddr *to, socklen_t tolen) {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    if (cfg.enabled && cfg.blockQUIC && to && to->sa_family == AF_INET) {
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
        for (int i = 0; i < 200 && !orig_sendto; i++) usleep(500);
        if (!orig_sendto) { errno = EAGAIN; return -1; }
    }
    if (t_in_ytp) return orig_sendto(fd, buf, len, flags, to, tolen);
    t_in_ytp = 1;
    ssize_t r = ytp_sendto_impl(fd, buf, len, flags, to, tolen);
    t_in_ytp = 0;
    return r;
}

static ssize_t ytp_sendmsg_impl(int fd, const struct msghdr *msg, int flags) {
    YTProxyConfig *cfg = [YTProxyConfig shared];
    if (cfg.enabled && cfg.blockQUIC && msg && msg->msg_name) {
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
        for (int i = 0; i < 200 && !orig_sendmsg; i++) usleep(500);
        if (!orig_sendmsg) { errno = EAGAIN; return -1; }
    }
    if (t_in_ytp) return orig_sendmsg(fd, msg, flags);
    t_in_ytp = 1;
    ssize_t r = ytp_sendmsg_impl(fd, msg, flags);
    t_in_ytp = 0;
    return r;
}

#pragma mark - 兜底：fishhook 符号重绑定

// 没有 substrate / ElleKit 时（纯 TrollStore、自签重打包）走这条路：
// 逐个镜像改符号指针。rebind_symbols 会注册 dyld 回调，
// 之后才加载的框架（Cronet、CFNetwork）也会被自动补上。
static BOOL ytp_install_via_fishhook(void) {
    struct rebinding rebinds[] = {
        { "connect",     (void *)ytp_connect,     (void **)&orig_connect     },
        { "getaddrinfo", (void *)ytp_getaddrinfo, (void **)&orig_getaddrinfo },
        { "sendto",      (void *)ytp_sendto,      (void **)&orig_sendto      },
        { "sendmsg",     (void *)ytp_sendmsg,     (void **)&orig_sendmsg     },
    };
    rebind_symbols(rebinds, sizeof(rebinds) / sizeof(rebinds[0]));
    return (orig_connect != NULL);
}

#pragma mark - 初始化

__attribute__((constructor)) static void ytp_init(void) {
    @autoreleasepool {
        YTProxyConfig *cfg = [YTProxyConfig shared];
        [cfg reload];

        if (ytp_resolve_hook_engine() && pMSHookFunction) {
            pMSHookFunction((void *)connect,     (void *)ytp_connect,     (void **)&orig_connect);
            pMSHookFunction((void *)getaddrinfo, (void *)ytp_getaddrinfo, (void **)&orig_getaddrinfo);
            pMSHookFunction((void *)sendto,      (void *)ytp_sendto,      (void **)&orig_sendto);
            pMSHookFunction((void *)sendmsg,     (void *)ytp_sendmsg,     (void **)&orig_sendmsg);
            g_engineName = @"ElleKit / Substrate inline hook";
            NSLog(@"[YTProxy] inline hook 就绪");
        } else if (ytp_install_via_fishhook()) {
            g_engineName = @"fishhook 符号重绑定";
            NSLog(@"[YTProxy] 无 hook 引擎，已用 fishhook 兜底");
        } else {
            g_engineName = @"未挂载";
            NSLog(@"[YTProxy] 没有可用的 hook 方式，本次不做任何拦截");
        }

        // 手势入口走系统手势识别器，不依赖 hook 引擎，
        // 所以 TrollStore / 自签重打包也照样能呼出设置界面。
        [[YTPGestureController shared] start];

        NSLog(@"[YTProxy] loaded -> %@:%u enabled=%d blockQUIC=%d engine=%@",
              cfg.host, (unsigned int)cfg.port, cfg.enabled, cfg.blockQUIC, g_engineName);
    }
}
