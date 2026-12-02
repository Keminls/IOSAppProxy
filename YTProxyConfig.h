//
//  YTProxyConfig.h
//  每个 App 独立的代理配置（写在自己沙盒的 NSUserDefaults 里）
//

#import <Foundation/Foundation.h>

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

+ (instancetype)shared;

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
