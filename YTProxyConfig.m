//
//  YTProxyConfig.m
//

#import "YTProxyConfig.h"

NSString *const YTPPrefsSuiteName = @"com.ytproxy.prefs";
NSString *const YTPDefaultHost    = @"192.168.3.9";
const uint16_t YTPDefaultPort     = 7891;

/// 老版本的全局默认值路径：只在 App 自己还没有配置时作为兜底读取。
static NSString *const kLegacyGlobalPrefsPath = @"/var/mobile/Library/Preferences/com.ytproxy.plist";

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
        _host               = YTPDefaultHost;
        _port               = YTPDefaultPort;
        _username           = @"";
        _password           = @"";
        // 默认关闭：注入进来第一次打开 App 必须完全直连。
        // 默认开启 + 默认填的那个内网 IP 连不上，等于把 App 的每条连接都拖 3 秒，
        // 启动阶段很容易被看门狗判定无响应直接杀掉（表现就是「打开就闪退」）。
        _enabled            = NO;
        _blockQUIC          = YES;
        // 默认开启：它是「视频能不能播」的唯一开关，交给用户自己找太不友好。
        // 风险面已经收窄（只改白名单里的媒体地址，改写失败一律退回原地址），
        // 真出问题在设置界面一键关掉即可，不用换 dylib。
        _videoRelay         = YES;
        _proxyType          = YTPProxyTypeSOCKS5;
        _hookScope          = YTP_SCOPE_ALL;
    }
    return self;
}

- (void)reload {
    NSDictionary *dict = nil;
    @synchronized (self) {
        NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:YTPPrefsSuiteName];
        NSDictionary *appDict = [ud dictionaryRepresentation];
        if (appDict.count > 0) {
            dict = appDict;
        } else {
            dict = [NSDictionary dictionaryWithContentsOfFile:kLegacyGlobalPrefsPath];
        }
        if (!dict || dict.count == 0) return;

        if (dict[@"host"])               _host               = [dict[@"host"] description];
        if (dict[@"port"])               _port               = (uint16_t)[dict[@"port"] intValue];
        if (dict[@"username"])           _username           = [dict[@"username"] description];
        if (dict[@"password"])           _password           = [dict[@"password"] description];
        if (dict[@"enabled"])            _enabled            = [dict[@"enabled"] boolValue];
        if (dict[@"blockQUIC"])          _blockQUIC          = [dict[@"blockQUIC"] boolValue];
        // 老版本没有这个键：缺省按「开」处理，升级后视频功能直接可用。
        _videoRelay = dict[@"videoRelay"] ? [dict[@"videoRelay"] boolValue] : YES;
        if (dict[@"proxyType"])          _proxyType          = [dict[@"proxyType"] integerValue];
        if (_proxyType != YTPProxyTypeSOCKS5 && _proxyType != YTPProxyTypeHTTP) _proxyType = YTPProxyTypeSOCKS5;
        if (dict[@"hookScope"])          _hookScope          = [dict[@"hookScope"] integerValue];
        if (_hookScope < YTP_SCOPE_OFF || _hookScope > YTP_SCOPE_ALL) _hookScope = YTP_SCOPE_ALL;
    }
}

- (void)save {
    NSDictionary *dict;
    @synchronized (self) {
        dict = @{ @"host":               _host ?: @"",
                  @"port":               @(_port),
                  @"username":           _username ?: @"",
                  @"password":           _password ?: @"",
                  @"enabled":            @(_enabled),
                  @"blockQUIC":          @(_blockQUIC),
                  @"videoRelay":         @(_videoRelay),
                  @"proxyType":          @(_proxyType),
                  @"hookScope":          @(_hookScope) };
    }
    NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:YTPPrefsSuiteName];
    for (NSString *key in dict) {
        [ud setObject:dict[key] forKey:key];
    }
    [ud synchronize];
}

- (void)resetToDefaults {
    @synchronized (self) {
        _host               = YTPDefaultHost;
        _port               = YTPDefaultPort;
        _username           = @"";
        _password           = @"";
        _enabled            = NO;   // 默认状态是「关闭」，恢复默认自然也是关闭
        _blockQUIC          = YES;
        _videoRelay         = YES;
        _proxyType          = YTPProxyTypeSOCKS5;
        _hookScope          = YTP_SCOPE_ALL;
    }
    [self save];
}

- (NSString *)endpointDescription {
    return [NSString stringWithFormat:@"%@:%u", self.host, (unsigned int)self.port];
}

@end
