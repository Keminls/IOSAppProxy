//
//  YTPHookConfig.h
//  hook 侧专用的配置快照。
//
//  为什么不用 YTProxyConfig：hook 会在任意线程、任意时刻被调用（包括启动阶段
//  libxpc 自己发包的时候）。在那个时机读 NSUserDefaults 会走 cfprefsd 的 XPC，
//  而 XPC 又要发包，等于在自己的 hook 里再进一次网络栈——轻则慢，重则卡死。
//
//  所以 hook 里只读这个纯 C 结构体（一把短锁 + memcpy），
//  由主线程 / 设置界面在「配置变化时」调用 YTPHookConfigPublish() 刷新。
//

#import <Foundation/Foundation.h>

#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

/// 代理协议
typedef NS_ENUM(NSInteger, YTPProxyType) {
    YTPProxyTypeSOCKS5 = 0,   ///< SOCKS5（默认）
    YTPProxyTypeHTTP   = 1,   ///< HTTP 代理（CONNECT 隧道）
};

/// hook 范围
#define YTP_SCOPE_OFF   0   ///< 完全不 hook（等价于安全模式）
#define YTP_SCOPE_MAIN  1   ///< 只改 App 主程序 + App 自带框架（最稳）
#define YTP_SCOPE_ALL   2   ///< 改所有已加载镜像（含系统框架，覆盖最全）

typedef struct {
    int      ready;      ///< 是否已经 publish 过一次
    int      enabled;    ///< 代理开关
    int      blockQUIC;  ///< 是否拒掉 UDP 443
    int      videoRelay; ///< 视频转发（改写 AVURLAsset 的媒体地址）
    int      videoRelayAll;  ///< 视频转发激进档：地址无特征也改写
    int      logLevel;       ///< 0 无 / 1 基本 / 2 完整
    int      launchNotice;   ///< 启动提示
    int      scope;      ///< 见 YTP_SCOPE_*
    int      type;       ///< YTPProxyType
    uint16_t port;
    char     host[256];
    char     user[128];
    char     pass[128];
} ytp_hook_config;

/// 从 YTProxyConfig 复制一份到快照（会读 NSUserDefaults，只应在主线程/后台线程调用）
FOUNDATION_EXPORT void YTPHookConfigPublish(void);

/// hook 里调用：拷贝快照，不碰 Foundation
FOUNDATION_EXPORT void YTPHookConfigSnapshot(ytp_hook_config *out);

NS_ASSUME_NONNULL_END
