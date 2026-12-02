#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dlfcn.h>

#import "fishhook.h"

#import <sys/socket.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>
#import <pthread.h>

#pragma mark - Hook 引擎（运行时解析，不硬依赖 libsubstrate）

// 关键点：不链接 substrate。注入器只搬 dylib、不搬依赖，
// 一旦 dyld 找不到 /var/jb/usr/lib/libsubstrate.dylib，App 会直接闪退，
// 连日志都来不及打。所以改成运行时 dlopen + dlsym，找不到就安静退出。
typedef void (*ytp_MSHookFunction_t)(void *symbol, void *replace, void **result);
typedef void (*ytp_MSHookMessageEx_t)(Class cls, SEL sel, IMP imp, IMP *result);

static ytp_MSHookFunction_t  pMSHookFunction  = NULL;
static ytp_MSHookMessageEx_t pMSHookMessageEx = NULL;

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
        if (!pMSHookFunction)  pMSHookFunction  = (ytp_MSHookFunction_t)dlsym(h, "MSHookFunction");
        if (!pMSHookMessageEx) pMSHookMessageEx = (ytp_MSHookMessageEx_t)dlsym(h, "MSHookMessageEx");
        if (pMSHookFunction && pMSHookMessageEx) return YES;
    }
    if (!pMSHookFunction)  pMSHookFunction  = (ytp_MSHookFunction_t)dlsym(RTLD_DEFAULT, "MSHookFunction");
    if (!pMSHookMessageEx) pMSHookMessageEx = (ytp_MSHookMessageEx_t)dlsym(RTLD_DEFAULT, "MSHookMessageEx");
    return (pMSHookFunction != NULL);
}


#pragma mark - 配置

static NSString *const kPrefsSuite = @"com.ytproxy.prefs";
static NSString *const kPrefsPath  = @"/var/mobile/Library/Preferences/com.ytproxy.plist";

@interface YTProxyConfig : NSObject
@property (nonatomic, copy)   NSString *host;
@property (nonatomic, assign) uint16_t  port;
@property (nonatomic, copy)   NSString *username;
@property (nonatomic, copy)   NSString *password;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL blockQUIC;
+ (instancetype)shared;
- (void)reload;
- (void)save;
@end

@implementation YTProxyConfig

+ (instancetype)shared {
    static YTProxyConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[YTProxyConfig alloc] init];
        [instance reload];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _host      = @"192.168.3.9";
        _port      = 7891;
        _username  = @"";
        _password  = @"";
        _enabled   = YES;
        _blockQUIC = YES;
    }
    return self;
}

- (void)reload {
    // 优先用本 App 沙盒里的配置，没有才退回全局默认值
    NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];
    NSDictionary *appDict = [ud dictionaryRepresentation];
    NSDictionary *dict = (appDict.count > 0)
        ? appDict
        : [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    if (!dict || dict.count == 0) return;
    if (dict[@"host"])      self.host      = dict[@"host"];
    if (dict[@"port"])      self.port      = (uint16_t)[dict[@"port"] intValue];
    if (dict[@"username"])  self.username  = dict[@"username"];
    if (dict[@"password"])  self.password  = dict[@"password"];
    if (dict[@"enabled"])   self.enabled   = [dict[@"enabled"] boolValue];
    if (dict[@"blockQUIC"]) self.blockQUIC = [dict[@"blockQUIC"] boolValue];
}

- (void)save {
    NSDictionary *dict = @{ @"host": self.host ?: @"",
                            @"port": @(self.port),
                            @"username": self.username ?: @"",
                            @"password": self.password ?: @"",
                            @"enabled": @(self.enabled),
                            @"blockQUIC": @(self.blockQUIC) };
    // 只写本 App 的沙盒，不碰全局文件，保证各 App 配置互相独立
    NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];
    for (NSString *key in dict) [ud setObject:dict[key] forKey:key];
    [ud synchronize];
}

@end

#pragma mark - DNS 反查表（IP -> 域名，用于 SOCKS5 远程解析）

#define kMapSize 1024

typedef struct {
    struct in_addr addr;
    char domain[256];
} ytp_dns_entry;

static ytp_dns_entry g_dnsMap[kMapSize];
static int g_dnsCount = 0;
static int g_dnsNext  = 0;
static pthread_mutex_t g_dnsLock = PTHREAD_MUTEX_INITIALIZER;

static void ytp_remember(struct in_addr addr, const char *domain) {
    if (!domain || !domain[0]) return;
    pthread_mutex_lock(&g_dnsLock);
    for (int i = 0; i < g_dnsCount && i < kMapSize; i++) {
        if (g_dnsMap[i].addr.s_addr == addr.s_addr) {
            strncpy(g_dnsMap[i].domain, domain, sizeof(g_dnsMap[i].domain) - 1);
            g_dnsMap[i].domain[sizeof(g_dnsMap[i].domain) - 1] = '\0';
            pthread_mutex_unlock(&g_dnsLock);
            return;
        }
    }
    int idx;
    if (g_dnsCount < kMapSize) {
        idx = g_dnsCount++;
    } else {
        idx = g_dnsNext++ % kMapSize;
    }
    g_dnsMap[idx].addr = addr;
    strncpy(g_dnsMap[idx].domain, domain, sizeof(g_dnsMap[idx].domain) - 1);
    g_dnsMap[idx].domain[sizeof(g_dnsMap[idx].domain) - 1] = '\0';
    pthread_mutex_unlock(&g_dnsLock);
}

static BOOL ytp_lookup_domain(struct in_addr addr, char *out, size_t outLen) {
    BOOL found = NO;
    pthread_mutex_lock(&g_dnsLock);
    for (int i = 0; i < g_dnsCount && i < kMapSize; i++) {
        if (g_dnsMap[i].addr.s_addr == addr.s_addr) {
            strncpy(out, g_dnsMap[i].domain, outLen - 1);
            out[outLen - 1] = '\0';
            found = YES;
            break;
        }
    }
    pthread_mutex_unlock(&g_dnsLock);
    return found;
}

#pragma mark - 地址判断

static BOOL ytp_is_local(struct in_addr a) {
    uint32_t ip = ntohl(a.s_addr);
    if (ip == 0) return YES;
    if ((ip & 0xFF000000) == 0x7F000000) return YES;  // 127.0.0.0/8
    if ((ip & 0xFF000000) == 0x0A000000) return YES;  // 10.0.0.0/8
    if ((ip & 0xFFF00000) == 0xAC100000) return YES;  // 172.16.0.0/12
    if ((ip & 0xFFFF0000) == 0xC0A80000) return YES;  // 192.168.0.0/16
    if ((ip & 0xFFFF0000) == 0xA9FE0000) return YES;  // 169.254.0.0/16
    if ((ip & 0xFFC00000) == 0x64400000) return YES;  // 100.64.0.0/10
    if ((ip & 0xF0000000) == 0xE0000000) return YES;  // multicast
    return NO;
}

#pragma mark - SOCKS5

static BOOL ytp_write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = send(fd, p, len, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        p   += n;
        len -= (size_t)n;
    }
    return YES;
}

static BOOL ytp_read_all(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = recv(fd, p, len, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        p   += n;
        len -= (size_t)n;
    }
    return YES;
}

static BOOL ytp_socks5_handshake(int fd, const char *host, uint16_t port,
                                 NSString *user, NSString *pass) {
    BOOL useAuth = (user.length > 0);

    uint8_t greet[4];
    size_t glen = 0;
    greet[glen++] = 0x05;
    if (useAuth) {
        greet[glen++] = 0x02;  // 支持 无认证 / 用户名密码
        greet[glen++] = 0x00;
        greet[glen++] = 0x02;
    } else {
        greet[glen++] = 0x01;
        greet[glen++] = 0x00;
    }
    if (!ytp_write_all(fd, greet, glen)) return NO;

    uint8_t resp[2] = {0};
    if (!ytp_read_all(fd, resp, 2)) return NO;
    if (resp[0] != 0x05) return NO;

    if (resp[1] == 0x02) {
        if (!useAuth) return NO;
        const char *u = user.UTF8String;
        const char *p = pass.UTF8String ?: "";
        size_t ul = strlen(u), pl = strlen(p);
        if (ul > 255 || pl > 255) return NO;

        uint8_t authBuf[513];
        size_t off = 0;
        authBuf[off++] = 0x01;
        authBuf[off++] = (uint8_t)ul;
        memcpy(authBuf + off, u, ul); off += ul;
        authBuf[off++] = (uint8_t)pl;
        memcpy(authBuf + off, p, pl); off += pl;
        if (!ytp_write_all(fd, authBuf, off)) return NO;

        uint8_t ar[2] = {0};
        if (!ytp_read_all(fd, ar, 2)) return NO;
        if (ar[1] != 0x00) return NO;
    } else if (resp[1] != 0x00) {
        return NO;
    }

    // CONNECT 请求：优先用域名（让代理解析，避免 DNS 泄露）
    uint8_t req[300];
    size_t off = 0;
    req[off++] = 0x05;
    req[off++] = 0x01;
    req[off++] = 0x00;

    struct in_addr ipv4;
    if (inet_pton(AF_INET, host, &ipv4) == 1) {
        req[off++] = 0x01;
        memcpy(req + off, &ipv4, 4);
        off += 4;
    } else {
        size_t hl = strlen(host);
        if (hl == 0 || hl > 255) return NO;
        req[off++] = 0x03;
        req[off++] = (uint8_t)hl;
        memcpy(req + off, host, hl);
        off += hl;
    }
    req[off++] = (uint8_t)(port >> 8);
    req[off++] = (uint8_t)(port & 0xFF);
    if (!ytp_write_all(fd, req, off)) return NO;

    uint8_t head[4] = {0};
    if (!ytp_read_all(fd, head, 4)) return NO;
    if (head[0] != 0x05 || head[1] != 0x00) return NO;

    size_t skip = 0;
    if (head[3] == 0x01)      skip = 4;
    else if (head[3] == 0x04) skip = 16;
    else if (head[3] == 0x03) {
        uint8_t l = 0;
        if (!ytp_read_all(fd, &l, 1)) return NO;
        skip = l;
    } else {
        return NO;
    }
    skip += 2;  // 绑定端口

    uint8_t drain[300];
    if (skip > sizeof(drain)) return NO;
    if (!ytp_read_all(fd, drain, skip)) return NO;

    return YES;
}

#pragma mark - connect / getaddrinfo / sendto / sendmsg 挂钩

static int (*orig_connect)(int, const struct sockaddr *, socklen_t);
static int (*orig_getaddrinfo)(const char *, const char *, const struct addrinfo *, struct addrinfo **);
static ssize_t (*orig_sendto)(int, const void *, size_t, int, const struct sockaddr *, socklen_t);
static ssize_t (*orig_sendmsg)(int, const struct msghdr *, int);

// 线程级重入闸门：钩子里读配置会走 cfprefsd 的 XPC，
// 而 XPC 自己又调 sendmsg/sendto，不挡住就是无限递归 + dispatch_once 死锁。
static __thread int t_in_ytp = 0;

static int ytp_getaddrinfo_impl(const char *node, const char *service,
                                const struct addrinfo *hints, struct addrinfo **res) {
    int r = orig_getaddrinfo(node, service, hints, res);
    if (r == 0 && res && *res && node) {
        for (struct addrinfo *ai = *res; ai; ai = ai->ai_next) {
            if (ai->ai_family == AF_INET && ai->ai_addr) {
                ytp_remember(((struct sockaddr_in *)ai->ai_addr)->sin_addr, node);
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
        // 拒掉 QUIC，逼 Cronet 回落 TCP
        if (cfg.blockQUIC && dport == 443) {
            errno = ECONNREFUSED;
            return -1;
        }
        return orig_connect(fd, addr, len);
    }

    struct sockaddr_in paddr;
    if (!ytp_resolve_proxy(cfg, &paddr)) return orig_connect(fd, addr, len);

    // 连接代理自身 / 局域网 / 回环，一律直连
    if (paddr.sin_addr.s_addr == dst.s_addr) return orig_connect(fd, addr, len);
    if (ytp_is_local(dst))                   return orig_connect(fd, addr, len);

    char domain[256];
    if (!ytp_lookup_domain(dst, domain, sizeof(domain))) {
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

    if (!ytp_socks5_handshake(fd, domain, dport, cfg.username, cfg.password)) {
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

#pragma mark - 配置面板

// 只走 UIScene 接口：keyWindow / windows 在 iOS 13/15 起已废弃，
// 而 Theos 默认带 -Werror，用一次就会编译失败。
static UIWindow *ytp_key_window(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.isKeyWindow) return w;
        }
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindow *first = ((UIWindowScene *)scene).windows.firstObject;
        if (first) return first;
    }
    return nil;
}

static UIViewController *ytp_top_view_controller(void) {
    UIWindow *keyWindow = ytp_key_window();
    if (!keyWindow) return nil;
    UIViewController *vc = keyWindow.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

static void ytp_toast(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = ytp_key_window();
        if (!window) return;

        UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
        label.text = text;
        label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        label.textColor = UIColor.whiteColor;
        label.textAlignment = NSTextAlignmentCenter;
        label.numberOfLines = 0;
        label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.82];
        label.layer.cornerRadius = 10;
        label.layer.masksToBounds = YES;
        CGSize size = [label sizeThatFits:CGSizeMake(280, CGFLOAT_MAX)];
        label.frame = CGRectMake(0, 0, size.width + 28, size.height + 20);
        label.center = CGPointMake(window.bounds.size.width / 2, window.bounds.size.height - 120);
        [window addSubview:label];

        [UIView animateWithDuration:0.25 delay:1.4 options:0 animations:^{
            label.alpha = 0;
        } completion:^(BOOL finished) {
            [label removeFromSuperview];
        }];
    });
}

static void ytp_show_panel(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *host = ytp_top_view_controller();
        if (!host) return;

        YTProxyConfig *cfg = [YTProxyConfig shared];
        NSString *bundleID = [NSBundle mainBundle].bundleIdentifier ?: @"未知 App";
        NSString *msg = [NSString stringWithFormat:@"%@\n当前 %@:%u · %@",
                         bundleID, cfg.host, cfg.port, cfg.enabled ? @"已启用" : @"已关闭"];

        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"SOCKS5 代理"
                                                                    message:msg
                                                             preferredStyle:UIAlertControllerStyleAlert];

        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = @"服务器 IP";
            tf.text = cfg.host;
            tf.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
            tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        }];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = @"端口";
            tf.text = [@(cfg.port) stringValue];
            tf.keyboardType = UIKeyboardTypeNumberPad;
        }];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = @"用户名（可留空）";
            tf.text = cfg.username;
            tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
            tf.autocorrectionType = UITextAutocorrectionTypeNo;
        }];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = @"密码（可留空）";
            tf.text = cfg.password;
            tf.secureTextEntry = YES;
        }];

        [ac addAction:[UIAlertAction actionWithTitle:@"保存并启用"
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction *action) {
            NSArray<UITextField *> *fields = ac.textFields;
            NSString *newHost = fields[0].text.length ? fields[0].text : cfg.host;
            int newPort = [fields[1].text intValue];
            cfg.host     = newHost;
            cfg.port     = (newPort > 0 && newPort < 65536) ? (uint16_t)newPort : cfg.port;
            cfg.username = fields[2].text ?: @"";
            cfg.password = fields[3].text ?: @"";
            cfg.enabled  = YES;
            [cfg save];
            ytp_toast([NSString stringWithFormat:@"已启用 %@:%u", cfg.host, cfg.port]);
        }]];

        [ac addAction:[UIAlertAction actionWithTitle:@"关闭代理"
                                               style:UIAlertActionStyleDestructive
                                             handler:^(UIAlertAction *action) {
            cfg.enabled = NO;
            [cfg save];
            ytp_toast(@"代理已关闭，重启 App 后完全直连");
        }]];

        [ac addAction:[UIAlertAction actionWithTitle:@"取消"
                                               style:UIAlertActionStyleCancel
                                             handler:nil]];

        [host presentViewController:ac animated:YES completion:nil];
    });
}

#pragma mark - 三指双击呼出

// 原来用 %hook UIApplication，Logos 会硬链接 MSHookMessageEx，
// 这里同样改成运行时解析，注入器没带 hook 引擎时只是没有手势，不会崩。
static void (*orig_sendEvent)(id, SEL, UIEvent *);

static void ytp_sendEvent(id self, SEL _cmd, UIEvent *event) {
    @try {
        if (event.type == UIEventTypeTouches) {
            NSSet<UITouch *> *touches = [event allTouches];
            if (touches.count >= 3) {
                static NSTimeInterval lastTap = 0;
                for (UITouch *touch in touches) {
                    if (touch.phase == UITouchPhaseBegan) {
                        NSTimeInterval now = CACurrentMediaTime();
                        if (lastTap > 0 && (now - lastTap) < 0.7) {
                            lastTap = 0;
                            ytp_show_panel();
                        } else {
                            lastTap = now;
                        }
                        break;
                    }
                }
            }
        }
    } @catch (NSException *e) {
        // 手势识别出错不能影响 App 自己的事件分发
    }
    if (orig_sendEvent) orig_sendEvent(self, _cmd, event);
}

#pragma mark - 初始化

__attribute__((constructor)) static void ytp_init(void) {
    @autoreleasepool {
        YTProxyConfig *cfg = [YTProxyConfig shared];

        if (ytp_resolve_hook_engine()) {
            pMSHookFunction((void *)connect,     (void *)ytp_connect,     (void **)&orig_connect);
            pMSHookFunction((void *)getaddrinfo, (void *)ytp_getaddrinfo, (void **)&orig_getaddrinfo);
            pMSHookFunction((void *)sendto,      (void *)ytp_sendto,      (void **)&orig_sendto);
            pMSHookFunction((void *)sendmsg,     (void *)ytp_sendmsg,     (void **)&orig_sendmsg);
            NSLog(@"[YTProxy] inline hook 就绪（substrate/ellekit）");
        } else if (ytp_install_via_fishhook()) {
            NSLog(@"[YTProxy] 无 hook 引擎，已用 fishhook 兜底（手势面板不可用）");
        } else {
            NSLog(@"[YTProxy] 没有可用的 hook 方式，本次不做任何拦截");
            return;
        }

        if (pMSHookMessageEx) {
            Class cls = objc_getClass("UIApplication");
            if (cls) {
                pMSHookMessageEx(cls, @selector(sendEvent:), (IMP)ytp_sendEvent, (IMP *)&orig_sendEvent);
            }
        }

        [cfg reload];
        NSLog(@"[YTProxy] loaded -> %@:%u enabled=%d blockQUIC=%d gesture=%d",
              cfg.host, cfg.port, cfg.enabled, cfg.blockQUIC, orig_sendEvent != NULL);
    }
}
