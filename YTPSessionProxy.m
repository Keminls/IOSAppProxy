//
//  YTPSessionProxy.m
//  高层代理：NSURLSessionConfiguration / NSURLSession 的代理字典注入。
//
//  参考实现 PerAppProxy 第一版就能打开 YouTube 首页，靠的就是这一层；
//  而我们的 IOSAppProxy 一直在 C 层 connect 上打转，首页 API / 列表 /
//  缩略图这些 NSURLSession 请求一条都拦不到 —— 「隧道通了但首页空白」。
//
//  ObjC method swizzle 不依赖符号重绑定，不受 iOS 15+ chained fixups 影响，
//  也不需要 ElleKit / Substrate，是这一层能 100% 生效的原因。
//

#import "YTPSessionProxy.h"

#import "YTPHookConfig.h"
#import "YTPLog.h"

#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#import <CoreFoundation/CoreFoundation.h>

#pragma mark - 限流日志

// 会话层必须留下「被谁调用、调了几次」的证据，否则下一份运行日志里
// 根本判断不出高层代理有没有生效。但 defaultSessionConfiguration /
// sessionWithConfiguration 在一屏刷新里可能被调用上百次，无节制写日志
// （YTPLogLine 每行 fflush）会拖慢启动，所以前 6 次全记、之后每 50 次记一条。
static int gSessionApplyCount = 0;

static void YTPSessionApply(NSURLSessionConfiguration *config, const char *where) {
    if (!config) return;
    NSDictionary *d = YTPSessionProxyDictionary();
    if (!d) return;
    [config setConnectionProxyDictionary:d];

    int n = __sync_fetch_and_add(&gSessionApplyCount, 1);
    // 平时只记前 3 次（足够证明这一层在工作），详细日志打开才逐条记：
    // 一屏刷新能调用上百次，每行都要 fflush，全部落盘会明显拖慢滚动。
    if (YTPLogVerbose() || n < 3) {
        YTPLogLine("session: %s 注入代理字典（第 %d 次，%s %s:%u）",
                   where, n + 1,
                   d[@"SOCKSEnable"] ? "socks5" : "http",
                   [d[@"HTTPProxy"] ?: d[@"SOCKSProxy"] UTF8String] ?: "?",
                   (unsigned int)[d[@"HTTPPort"] ?: d[@"SOCKSPort"] intValue]);
    }
}

#pragma mark - 代理字典

/// 只按配置拼字典，不看 Hook 范围。自检要用这个版本：
/// 用户把范围改成「关闭」时字典是 nil，但自检仍然应该测「他填的这个代理通不通」。
static NSDictionary *ytp_build_dict(const ytp_hook_config *cfg) {
    if (!cfg->ready || !cfg->enabled) return nil;
    if (cfg->host[0] == '\0' || cfg->port == 0) return nil;

    NSString *host = [NSString stringWithUTF8String:cfg->host];
    if (!host) return nil;
    NSNumber *port = @(cfg->port);

    NSMutableDictionary *d = [NSMutableDictionary dictionary];

    if (cfg->type == YTPProxyTypeHTTP) {
        // CFNetwork 里 HTTP 与 HTTPS 是**两组独立键**。只给 HTTPEnable 那组，
        // 遇到 https:// 请求会完全不生效 —— 这正是参考实现「HTTP 代理不生效」
        // 的原因（YouTube 全是 HTTPS）。两组都指向同一个 CONNECT 代理。
        d[@"HTTPEnable"]  = @1;
        d[@"HTTPProxy"]   = host;
        d[@"HTTPPort"]    = port;
        d[@"HTTPSEnable"] = @1;
        d[@"HTTPSProxy"]  = host;
        d[@"HTTPSPort"]   = port;
    } else {
        // SOCKS 是传输层代理，一组键覆盖全部 TCP 流量
        d[@"SOCKSEnable"] = @1;
        d[@"SOCKSProxy"]  = host;
        d[@"SOCKSPort"]   = port;
    }

    if (cfg->user[0] || cfg->pass[0]) {
        NSString *u = cfg->user[0] ? [NSString stringWithUTF8String:cfg->user] : @"";
        NSString *p = cfg->pass[0] ? [NSString stringWithUTF8String:cfg->pass] : @"";
        d[@"Username"]            = u ?: @"";
        d[@"Password"]            = p ?: @"";
        d[@"HTTPProxyUsername"]   = u ?: @"";
        d[@"HTTPProxyPassword"]   = p ?: @"";
        d[@"HTTPSProxyUsername"]  = u ?: @"";
        d[@"HTTPSProxyPassword"]  = p ?: @"";
        d[@"SOCKSProxyUsername"]  = u ?: @"";
        d[@"SOCKSProxyPassword"]  = p ?: @"";
    }

    // 关掉 PAC / WPAD，避免系统脚本把我们的显式设置覆盖掉
    d[@"ProxyAutoConfigEnable"]    = @0;
    d[@"ProxyAutoDiscoveryEnable"] = @0;

    return d;
}

/// 忽略 Hook 范围，只判断「配置本身有效」时返回字典。自检专用。
NSDictionary *YTPSessionProxyDictionaryIgnoringScope(void) {
    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);
    return ytp_build_dict(&cfg);
}

NSDictionary *YTPSessionProxyDictionary(void) {
    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);

    // 代理没开 / 配置没就绪时不干预，让 App 自己的（以及 VPN 下发的）
    // 设置原样生效。
    if (!cfg.ready || !cfg.enabled) return nil;

    // 范围=关闭 的语义是「完全不 hook」。高层注入也必须一起停，否则用户
    // 以为代理已经关了，实际 NSURLSession 还在偷偷走代理。
    // 这也正好是一个干净的 A/B 开关：某个 App 被高层注入拖慢时，
    // 把范围改成「关闭」就能立刻验证是不是这层的锅。
    if (cfg.scope <= YTP_SCOPE_OFF) {
        static int sScopeOffNoted = 0;
        if (!sScopeOffNoted) {
            sScopeOffNoted = 1;
            YTPLogLine("session: 范围=关闭，会话层注入已停用（NSURLSession 走系统代理/直连）");
        }
        return nil;
    }

    if (cfg.host[0] == '\0' || cfg.port == 0) return nil;

    return ytp_build_dict(&cfg);
}

#pragma mark - Swizzle helper（兼容继承来的实现）

static void YTPSwizzle(Class cls, SEL original, SEL replacement, BOOL isClassMethod) {
    Class target = isClassMethod ? object_getClass(cls) : cls;
    Method mOriginal    = class_getInstanceMethod(target, original);
    Method mReplacement = class_getInstanceMethod(target, replacement);
    if (!mOriginal || !mReplacement) {
        YTPLogLine("session: swizzle 跳过（找不到方法）%s %s",
                   class_getName(cls), sel_getName(original));
        return;
    }
    if (class_addMethod(target, original,
                        method_getImplementation(mReplacement),
                        method_getTypeEncoding(mReplacement))) {
        class_replaceMethod(target, replacement,
                            method_getImplementation(mOriginal),
                            method_getTypeEncoding(mOriginal));
    } else {
        method_exchangeImplementations(mOriginal, mReplacement);
    }
}

#pragma mark - NSURLSessionConfiguration

@interface NSURLSessionConfiguration (YTPProxyHooks)
@end

@implementation NSURLSessionConfiguration (YTPProxyHooks)

+ (NSURLSessionConfiguration *)ytp_defaultSessionConfiguration {
    NSURLSessionConfiguration *config = [self ytp_defaultSessionConfiguration];
    YTPSessionApply(config, "defaultSessionConfiguration");
    return config;
}

+ (NSURLSessionConfiguration *)ytp_ephemeralSessionConfiguration {
    NSURLSessionConfiguration *config = [self ytp_ephemeralSessionConfiguration];
    YTPSessionApply(config, "ephemeralSessionConfiguration");
    return config;
}

+ (NSURLSessionConfiguration *)ytp_backgroundSessionConfigurationWithIdentifier:(NSString *)identifier {
    NSURLSessionConfiguration *config =
        [self ytp_backgroundSessionConfigurationWithIdentifier:identifier];
    YTPSessionApply(config, "backgroundSessionConfiguration");
    return config;
}

/// 最后一道防线：哪怕 App 手工构造 configuration，NSURLSession 读属性时
/// 拿到的仍然是我们的字典。
/// 这里顺带记一个读次数：CFNetwork 每建一条连接都会读一次代理字典，
/// 读次数远大于「注入次数」就说明 App 在反复重建连接（X 那种卡顿的典型特征）。
static int gProxyGetterReads = 0;

int YTPSessionProxyGetterReads(void) {
    return __sync_fetch_and_add(&gProxyGetterReads, 0);
}

int YTPSessionProxyInjectCount(void) {
    return __sync_fetch_and_add(&gSessionApplyCount, 0);
}

- (NSDictionary *)ytp_connectionProxyDictionary {
    __sync_fetch_and_add(&gProxyGetterReads, 1);
    NSDictionary *ours = YTPSessionProxyDictionary();
    if (ours) return ours;
    return [self ytp_connectionProxyDictionary];   // 已交换 → 原实现
}

/// 有些 App 会显式清空代理字典（@{}）来对抗抓包工具，这里保持我们的设置。
- (void)ytp_setConnectionProxyDictionary:(NSDictionary *)dictionary {
    NSDictionary *ours = YTPSessionProxyDictionary();
    [self ytp_setConnectionProxyDictionary:(ours ?: dictionary)];
}

@end

#pragma mark - NSURLSession 工厂

@interface NSURLSession (YTPProxyHooks)
@end

@implementation NSURLSession (YTPProxyHooks)

+ (NSURLSession *)ytp_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration {
    YTPSessionApply(configuration, "sessionWithConfiguration");
    return [self ytp_sessionWithConfiguration:configuration];
}

+ (NSURLSession *)ytp_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                      delegate:(nullable id<NSURLSessionDelegate>)delegate
                                 delegateQueue:(nullable NSOperationQueue *)queue {
    YTPSessionApply(configuration, "sessionWithConfiguration:delegate:");
    return [self ytp_sessionWithConfiguration:configuration
                                     delegate:delegate
                                delegateQueue:queue];
}

@end

#pragma mark - Install

static BOOL gSessionProxyInstalled = NO;

BOOL YTPSessionProxyInstalled(void) {
    return gSessionProxyInstalled;
}

void YTPSessionProxyInstall(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @autoreleasepool {
            Class configClass = [NSURLSessionConfiguration class];
            YTPSwizzle(configClass, @selector(defaultSessionConfiguration),
                       @selector(ytp_defaultSessionConfiguration), YES);
            YTPSwizzle(configClass, @selector(ephemeralSessionConfiguration),
                       @selector(ytp_ephemeralSessionConfiguration), YES);
            YTPSwizzle(configClass, @selector(backgroundSessionConfigurationWithIdentifier:),
                       @selector(ytp_backgroundSessionConfigurationWithIdentifier:), YES);
            YTPSwizzle(configClass, @selector(connectionProxyDictionary),
                       @selector(ytp_connectionProxyDictionary), NO);
            YTPSwizzle(configClass, @selector(setConnectionProxyDictionary:),
                       @selector(ytp_setConnectionProxyDictionary:), NO);

            Class sessionClass = [NSURLSession class];
            YTPSwizzle(sessionClass, @selector(sessionWithConfiguration:),
                       @selector(ytp_sessionWithConfiguration:), YES);
            YTPSwizzle(sessionClass,
                       @selector(sessionWithConfiguration:delegate:delegateQueue:),
                       @selector(ytp_sessionWithConfiguration:delegate:delegateQueue:), YES);

            ytp_hook_config cfg;
            YTPHookConfigSnapshot(&cfg);
            gSessionProxyInstalled = YES;
            YTPLogLine("session: 高层代理已安装（enabled=%d type=%s %s:%u）",
                       cfg.enabled,
                       cfg.type == YTPProxyTypeHTTP ? "http" : "socks5",
                       cfg.host, (unsigned int)cfg.port);
        }
    });
}
