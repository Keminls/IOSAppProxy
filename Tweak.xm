//
//  Tweak.xm
//  把 connect / getaddrinfo / sendto / sendmsg 改写成 SOCKS5 隧道。
//
//  启动流程按「可追踪 + 可降级」设计：
//   1) 构造函数只做最小动作，每一步都写日志（Library/Caches/ytproxy.log），
//      闪退后能直接看出死在第几行，不用猜。
//   2) 默认配置是「代理关闭」（enabled = NO）。注入进去第一次打开 App 完全直连，
//      不会因为默认填的那个内网 IP 连不上而把 App 的网络全部打死。
//   3) 代理连不上 / 握手失败 → fail-open 回落直连，宁可不走代理也不能让 App 断网。
//   4) 没有 inline hook 引擎时不再用 facebook fishhook：iOS 15+ 的 Mach-O 用
//      chained fixups，老 fishhook 读 `__la_symbol_ptr` 的间接符号表会越界，
//      在启动阶段就是 EXC_BAD_ACCESS。改成直接扫 __got / __auth_got 槽位替换。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/getsect.h>

#if __has_include(<ptrauth.h>)
#import <ptrauth.h>
#endif

#import "YTProxyConfig.h"
#import "YTPGestureController.h"
#import "YTPLog.h"
#import "YTPRuntime.h"
#import "YTPTunnel.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

// 安全模式：一个字节都不 hook，只加载设置界面。
// 用来区分「注入/签名问题」和「hook 代码问题」——安全模式还闪退就不是代码的锅。
#ifndef YTP_SAFE_MODE
#define YTP_SAFE_MODE 0
#endif

#pragma mark - 运行期状态

static NSString *g_engineName = @"未挂载";
static NSString *g_engineDetail = @"";

NSString *YTPHookEngineName(void)  { return g_engineName; }
NSString *YTPCurrentBundleID(void) { return [NSBundle mainBundle].bundleIdentifier ?: @"未知 App"; }

NSString *YTPHookSummary(void) {
    if (g_engineDetail.length == 0) return g_engineName;
    return [NSString stringWithFormat:@"%@（%@）", g_engineName, g_engineDetail];
}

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
        YTPLogLine("hook: dlopen 成功 %s", candidates[i]);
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

// ---- fail-open 计数（日志别刷屏）----
static int gFailOpenCount = 0;

// 带超时的 connect。注意：SO_SNDTIMEO 管不住 connect()，
// 一个不可达但对端不回 RST 的地址能让阻塞 connect 卡几十秒（内核默认 ~75s），
// App 启动阶段被这么卡一下就会被看门狗判无响应直接杀掉。
// 所以统一走「非阻塞 connect + poll 超时 + SO_ERROR」，最后把 fd 的原有标志还原。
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

// 新建一个 socket 连到原始目标，成功后再 dup2 覆盖回原 fd。
// 原来的 fd 已经连过代理（失败），在 BSD 上复用同一个 fd 重连不可靠。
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
        YTPLogLine("connect: 代理不可用，第 %d 次回落直连", gFailOpenCount);
    }
    return ytp_connect_direct(fd, addr, len, fdFlags, 5);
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

    // 连代理本身也走带超时的版本：阻塞 connect 到不可达地址会卡几十秒
    if (!ytp_connect_timeout(fd, (struct sockaddr *)&paddr, sizeof(paddr), 3)) {
        if (wasNonBlocking) fcntl(fd, F_SETFL, flags);
        return ytp_fail_open(fd, addr, len, flags);
    }

    // 握手阶段用 3 秒收发超时，别把发起连接的线程吊太久
    struct timeval tv = { .tv_sec = 3, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    if (!YTPSocks5Handshake(fd, domain, dport, cfg.username, cfg.password)) {
        if (wasNonBlocking) fcntl(fd, F_SETFL, flags);
        errno = ECONNREFUSED;
        return ytp_fail_open(fd, addr, len, flags);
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

#pragma mark - 兜底：Mach-O 槽位重绑定（兼容 chained fixups）

// 原理：dyld 把 App 的导入符号解析完以后，会把真实函数地址写进
// __DATA_CONST,__got / __AUTH_CONST,__auth_got（老二进制是 __DATA,__la_symbol_ptr）。
// 所以只要扫这些槽位、把「值等于真实 connect 地址」的槽改成我们的函数就行。
//
// 相比 fishhook 的好处：
//   • 不解析 LC_DYSYMTAB 的间接符号表，iOS 15+ 的 chained fixups 不会踩越界；
//   • 30 行、无状态，出问题最多是「没重绑定成功」，不会是内存踩坏。

typedef struct {
    const char *name;
    void       *target;       // 系统真实函数地址（dlsym 得到）
    void       *replacement;  // 我们的实现
} ytp_rebind_spec;

static ytp_rebind_spec gSpecs[4];
static int  gSpecCount  = 0;
static int  gPatched    = 0;
static int  gScanned    = 0;
static int  gSkippedAuth = 0;

static void *ytp_strip_pointer(void *p) {
#if __has_include(<ptrauth.h>) && defined(__arm64e__)
    if (!p) return NULL;
    return ptrauth_strip(p, ptrauth_key_asia);
#else
    return p;
#endif
}

static BOOL ytp_write_slot(void **slot, void *value) {
    size_t pageSize = (size_t)getpagesize();
    vm_address_t page = (vm_address_t)((uintptr_t)slot & ~(uintptr_t)(pageSize - 1));

    kern_return_t kr = vm_protect(mach_task_self(), page, (vm_size_t)pageSize, false,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) {
        // __DATA_CONST 在部分系统上拒绝 VM_PROT_COPY，退一步直接改权限
        kr = vm_protect(mach_task_self(), page, (vm_size_t)pageSize, false,
                        VM_PROT_READ | VM_PROT_WRITE);
    }
    if (kr != KERN_SUCCESS) return NO;

    *slot = value;
    return YES;
}

static void ytp_scan_image(const struct mach_header *header, intptr_t slide) {
    if (!header || header->magic != MH_MAGIC_64) return;

    const struct mach_header_64 *mh = (const struct mach_header_64 *)header;
    const uint8_t *cursor = (const uint8_t *)mh + sizeof(*mh);
    gScanned++;

    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmdsize < sizeof(struct load_command)) break;

        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            const struct section_64 *sect = (const struct section_64 *)(seg + 1);

            for (uint32_t j = 0; j < seg->nsects; j++) {
                uint32_t type = sect[j].flags & SECTION_TYPE;
                if (type != S_NON_LAZY_SYMBOL_POINTERS &&
                    type != S_LAZY_SYMBOL_POINTERS) continue;

                uintptr_t base = (uintptr_t)slide + sect[j].addr;
                size_t count = (size_t)(sect[j].size / sizeof(void *));

                for (size_t k = 0; k < count; k++) {
                    void **slot = (void **)(base + k * sizeof(void *));
                    void *raw  = *slot;
                    if (!raw) continue;

                    void *cur = ytp_strip_pointer(raw);
                    for (int s = 0; s < gSpecCount; s++) {
                        if (cur != gSpecs[s].target) continue;
                        if (raw != cur) {          // arm64e 的认证指针，写裸指针会崩，跳过
                            gSkippedAuth++;
                            break;
                        }
                        if (ytp_write_slot(slot, gSpecs[s].replacement)) gPatched++;
                        break;
                    }
                }
            }
        }
        cursor += lc->cmdsize;
    }
}

static void ytp_image_added(const struct mach_header *header, intptr_t slide) {
    ytp_scan_image(header, slide);
}

static BOOL ytp_install_via_got(void) {
    struct {
        const char *name;
        void *replacement;
    } table[] = {
        { "connect",     (void *)ytp_connect     },
        { "getaddrinfo", (void *)ytp_getaddrinfo },
        { "sendto",      (void *)ytp_sendto      },
        { "sendmsg",     (void *)ytp_sendmsg     },
    };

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

        if (!strcmp(table[i].name, "connect"))     orig_connect     = (int (*)(int, const struct sockaddr *, socklen_t))target;
        if (!strcmp(table[i].name, "getaddrinfo")) orig_getaddrinfo = (int (*)(const char *, const char *, const struct addrinfo *, struct addrinfo **))target;
        if (!strcmp(table[i].name, "sendto"))      orig_sendto      = (ssize_t (*)(int, const void *, size_t, int, const struct sockaddr *, socklen_t))target;
        if (!strcmp(table[i].name, "sendmsg"))     orig_sendmsg     = (ssize_t (*)(int, const struct msghdr *, int))target;
    }

    YTPLogLine("got: 开始扫描已加载镜像（%u 个）", _dyld_image_count());
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        ytp_scan_image(_dyld_get_image_header(i), _dyld_get_image_vmaddr_slide(i));
    }

    YTPLogLine("got: 扫描 %d 个镜像，替换 %d 个槽位，跳过认证指针 %d 个",
               gScanned, gPatched, gSkippedAuth);

    // 之后再加载的框架（Cronet / CFNetwork 等）也补上
    _dyld_register_func_for_add_image(ytp_image_added);

    return (gPatched > 0);
}

#pragma mark - 安装

static void ytp_install_hooks(void) {
    if (ytp_resolve_hook_engine() && pMSHookFunction) {
        YTPLogLine("hook: 使用 inline hook（ElleKit / Substrate）");
        pMSHookFunction((void *)connect,     (void *)ytp_connect,     (void **)&orig_connect);
        pMSHookFunction((void *)getaddrinfo, (void *)ytp_getaddrinfo, (void **)&orig_getaddrinfo);
        pMSHookFunction((void *)sendto,      (void *)ytp_sendto,      (void **)&orig_sendto);
        pMSHookFunction((void *)sendmsg,     (void *)ytp_sendmsg,     (void **)&orig_sendmsg);
        g_engineName   = @"ElleKit / Substrate";
        g_engineDetail = @"inline hook";
        return;
    }

    YTPLogLine("hook: 没有 inline hook 引擎，改用槽位重绑定");
    if (ytp_install_via_got()) {
        g_engineName   = @"槽位重绑定";
        g_engineDetail = [NSString stringWithFormat:@"%d 处", gPatched];
        return;
    }

    g_engineName   = @"未挂载";
    g_engineDetail = @"当前环境不允许改写导入表，代理不会生效";
    YTPLogLine("hook: 槽位重绑定也没命中，本进程不拦截任何网络");
}

#pragma mark - 初始化

__attribute__((constructor)) static void ytp_init(void) {
    YTPLogOpen();
    YTPLogLine("==== YTProxy 启动 ====");
    YTPLogLine("ctor: pid=%d mainThread=%d safeMode=%d",
               (int)getpid(), (int)[NSThread isMainThread], YTP_SAFE_MODE);

    @autoreleasepool {
#if YTP_SAFE_MODE
        g_engineName   = @"安全模式";
        g_engineDetail = @"未做任何 hook";
        YTPLogLine("ctor: SAFE_MODE，跳过全部 hook");
#else
        @try {
            ytp_install_hooks();
        } @catch (NSException *e) {
            YTPLogLine("ctor: hook 抛异常 %s", e.reason.UTF8String ?: "?");
        }
#endif

        YTPLogLine("ctor: 引擎=%s", YTPHookSummary().UTF8String ?: "?");

        // 注意：构造函数里**不读配置**。NSUserDefaults 背后是 cfprefsd 的 XPC，
        // 在 dyld 初始化阶段做这件事纯属给自己找麻烦；配置等 App 起来再读。
        // 窗口 / 手势同理，绝不在 dyld 初始化阶段碰 UIKit。
        dispatch_async(dispatch_get_main_queue(), ^{
            YTPLogLine("ui: 主队列回调，准备挂手势");

            @try {
                YTProxyConfig *cfg = [YTProxyConfig shared];
                YTPLogLine("ui: 配置 host=%s port=%u enabled=%d blockQUIC=%d",
                           cfg.host.UTF8String ?: "", (unsigned int)cfg.port,
                           cfg.enabled, cfg.blockQUIC);
            } @catch (NSException *e) {
                YTPLogLine("ui: 读配置异常 %s", e.reason.UTF8String ?: "?");
            }

            @try {
                [[YTPGestureController shared] start];
                YTPLogLine("ui: 手势已就绪");
            } @catch (NSException *e) {
                YTPLogLine("ui: 挂手势异常 %s", e.reason.UTF8String ?: "?");
            }
        });
    }

    YTPLogLine("ctor: 初始化结束");
}
