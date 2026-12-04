//
//  YTProxyConfig.m
//

#import "YTProxyConfig.h"
#import "YTPLog.h"

NSString *const YTPPrefsSuiteName = @"com.ytproxy.prefs";
NSString *const YTPDefaultHost    = @"192.168.3.9";
const uint16_t YTPDefaultPort     = 7891;
NSString *const YTPPresetsKey     = @"presets";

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
        // 三个会影响网络的开关一律默认关闭：注入之后第一件事必须是「和没装一样」。
        // 用户明确打开之前，任何一条连接都不该被我们改写。
        _blockQUIC          = NO;
        _videoRelay         = NO;
        _videoRelayAll      = NO;
        _logLevel           = YTPLogLevelBasic;
        _launchNotice       = YES;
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
        // 缺省一律按「关」：老配置升级上来时，没写过的键不能悄悄变成开。
        _videoRelay    = dict[@"videoRelay"]    ? [dict[@"videoRelay"] boolValue]    : NO;
        _videoRelayAll = dict[@"videoRelayAll"] ? [dict[@"videoRelayAll"] boolValue] : NO;
        // 老版本只有 verboseLog 布尔值：开=2、关=1，别让升级后的用户
        // 突然发现日志全被关掉（那之前它们是默认开着的）。
        if (dict[@"logLevel"]) {
            _logLevel = [dict[@"logLevel"] integerValue];
        } else if (dict[@"verboseLog"]) {
            _logLevel = [dict[@"verboseLog"] boolValue] ? YTPLogLevelFull : YTPLogLevelBasic;
        } else {
            _logLevel = YTPLogLevelBasic;
        }
        if (_logLevel < YTPLogLevelNone) _logLevel = YTPLogLevelNone;
        if (_logLevel > YTPLogLevelFull) _logLevel = YTPLogLevelFull;
        _launchNotice  = dict[@"launchNotice"]  ? [dict[@"launchNotice"] boolValue]  : YES;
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
                  @"videoRelayAll":      @(_videoRelayAll),
                  @"logLevel":           @(_logLevel),
                  @"launchNotice":       @(_launchNotice),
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
        _blockQUIC          = NO;
        _videoRelay         = NO;
        _videoRelayAll      = NO;
        _logLevel           = YTPLogLevelBasic;
        _launchNotice       = YES;
        _proxyType          = YTPProxyTypeSOCKS5;
        _hookScope          = YTP_SCOPE_ALL;
    }
    [self save];
}

- (NSString *)endpointDescription {
    return [NSString stringWithFormat:@"%@:%u", self.host, (unsigned int)self.port];
}

#pragma mark - 节点预设

- (NSArray<NSDictionary *> *)presets {
    NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:YTPPrefsSuiteName];
    NSArray *raw = [ud arrayForKey:YTPPresetsKey];
    if (![raw isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:raw.count];
    for (id item in raw) {
        if ([item isKindOfClass:[NSDictionary class]]) [out addObject:item];
    }
    return out;
}

- (void)writePresets:(NSArray<NSDictionary *> *)presets {
    NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:YTPPrefsSuiteName];
    [ud setObject:presets forKey:YTPPresetsKey];
    [ud synchronize];
}

- (void)savePresetNamed:(NSString *)name {
    NSString *trimmed = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return;

    NSMutableArray *presets = [[self presets] mutableCopy];
    // 同名覆盖，不重复存
    NSMutableIndexSet *dup = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < presets.count; i++) {
        if ([presets[i][@"name"] isEqualToString:trimmed]) [dup addIndex:i];
    }
    [presets removeObjectsAtIndexes:dup];

    [presets insertObject:@{ @"name": trimmed,
                             @"host": _host ?: @"",
                             @"port": @(_port),
                             @"username": _username ?: @"",
                             @"password": _password ?: @"",
                             @"proxyType": @(_proxyType) }
                  atIndex:0];
    [self writePresets:presets];
}

- (void)deletePresetNamed:(NSString *)name {
    NSMutableArray *presets = [[self presets] mutableCopy];
    NSMutableIndexSet *kill = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < presets.count; i++) {
        if ([presets[i][@"name"] isEqualToString:name]) [kill addIndex:i];
    }
    if (kill.count == 0) return;
    [presets removeObjectsAtIndexes:kill];
    [self writePresets:presets];
}

- (BOOL)applyPresetNamed:(NSString *)name {
    for (NSDictionary *p in [self presets]) {
        if (![p[@"name"] isEqualToString:name]) continue;
        @synchronized (self) {
            NSString *h = [p[@"host"] description];
            if (h.length == 0) return NO;
            _host = h;
            _port = (uint16_t)[p[@"port"] unsignedShortValue];
            if (_port == 0) _port = YTPDefaultPort;
            _username   = [p[@"username"] description] ?: @"";
            _password   = [p[@"password"] description] ?: @"";
            NSInteger t = [p[@"proxyType"] integerValue];
            _proxyType  = (t == YTPProxyTypeHTTP) ? YTPProxyTypeHTTP : YTPProxyTypeSOCKS5;
        }
        return YES;
    }
    return NO;
}

@end
