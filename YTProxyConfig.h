//
//  YTProxyConfig.h
//  每个 App 独立的代理配置（写在自己沙盒的 NSUserDefaults 里）
//

#import <Foundation/Foundation.h>

#import "YTPHookConfig.h"

NS_ASSUME_NONNULL_BEGIN

/// 配置存放的 suite 名。注意：它不是 App Group，
/// 每个 App 用这个名字都只会落到自己的容器里，所以天然做到「一 App 一份配置」。
FOUNDATION_EXPORT NSString *const YTPPrefsSuiteName;

FOUNDATION_EXPORT NSString *const YTPDefaultHost;
FOUNDATION_EXPORT const uint16_t YTPDefaultPort;

@interface YTProxyConfig : NSObject

@property (nonatomic, copy)   NSString *host;
@property (nonatomic, assign) uint16_t  port;
@property (nonatomic, copy)   NSString *username;
@property (nonatomic, copy)   NSString *password;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL blockQUIC;

/// 视频转发：把 AVFoundation 的媒体地址改写到本机端口，由插件带代理转发。
/// 只影响视频（m3u8 / 分片 / mp4 / 音频与已知媒体 CDN），接口和图片不受影响。
@property (nonatomic, assign) BOOL videoRelay;

/// 视频转发的激进档：不看后缀/CDN 名单，把所有 http(s) 媒体地址都改写。
/// 给「地址完全看不出是媒体」的 App 用；有闪退史时先关它。
@property (nonatomic, assign) BOOL videoRelayAll;

/// 日志等级：0 无 / 1 基本 / 2 完整（见 YTPLogLevel）。
/// 「基本」只写启动骨架和异常；「完整」才逐条记录请求级事件。
/// 写日志每行都 fflush，刷列表时几百行确实会拖慢 App。
@property (nonatomic, assign) NSInteger logLevel;

/// 启动时发一条「插件已启用」通知。
@property (nonatomic, assign) BOOL launchNotice;

/// 代理协议：YTPProxyTypeSOCKS5 / YTPProxyTypeHTTP
@property (nonatomic, assign) NSInteger proxyType;

/// hook 范围：YTP_SCOPE_OFF / YTP_SCOPE_MAIN / YTP_SCOPE_ALL。
/// 出问题时的自检手段：改成 OFF（或 MAIN）就能关掉/收窄 hook，
/// 不需要换 dylib 重新注入。
@property (nonatomic, assign) NSInteger hookScope;

+ (instancetype)shared;

/// 节点预设：每个元素是 @{ name, host, port, username, password, proxyType }。
/// 只存「连到哪个代理」，不存开关类设置——切换预设不动用户的开关选择。
FOUNDATION_EXPORT NSString *const YTPPresetsKey;
- (NSArray<NSDictionary *> *)presets;
- (void)savePresetNamed:(NSString *)name;
- (void)deletePresetNamed:(NSString *)name;
/// 应用某个预设到内存（不落盘、不 publish），调用方负责 save + publish。
- (BOOL)applyPresetNamed:(NSString *)name;

/// 从磁盘重新读一遍（构造函数、以及从后台回来时调用）
- (void)reload;
/// 落盘
- (void)save;
/// 恢复内置默认值并落盘
- (void)resetToDefaults;

/// "192.168.3.9:7891"
- (NSString *)endpointDescription;

@end

NS_ASSUME_NONNULL_END
