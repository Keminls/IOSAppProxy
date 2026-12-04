//
//  YTPNotifier.h
//  「插件已启用」提醒。
//
//  为什么要这个：注入式插件最大的问题是「静默」—— 装上以后你不知道它到底
//  生效了没有，只能靠翻日志。这里在 hook 装好、代理开启时主动提醒一次。
//
//  优先级：
//    1) 系统通知（横幅，能在通知中心留档）—— 宿主 App 已经给过通知权限时用
//    2) 屏幕上的 toast —— 没权限时的兜底，不弹任何系统弹窗
//
//  为了不打扰：每个进程只提醒一次，并且两次之间至少间隔 10 分钟
//  （YouTube 在后台被系统反复拉起，不限制的话会一直响）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 代理可用提醒。serverText 就是提示正文，形如
/// "已连接代理：socks5://192.168.3.9:7891，延迟 25 ms" —— 只放这一句，
/// 不再拼 bundle id / 分层状态。任意线程可调。
FOUNDATION_EXPORT void YTPNotifyTweakReady(NSString *serverText);

/// 配置被关掉 / hook 没装上时的提示（不写通知中心，只弹 toast，且有冷却）
FOUNDATION_EXPORT void YTPNotifyTweakDisabled(NSString *reason);

/// 代理运行期断开 / 恢复。只在状态真正翻转时提示一次（带冷却，避免抖动刷屏），
/// 措辞固定为「代理已断开」/「代理已恢复」。任意线程可调。
FOUNDATION_EXPORT void YTPNotifyProxyDown(void);
FOUNDATION_EXPORT void YTPNotifyProxyRestored(void);

/// 启动时探测到「代理开着但连不上」的提示。只发屏幕 notice（4 秒），
/// 不做冷却 —— 每次打开 App 都照实报一次。
FOUNDATION_EXPORT void YTPNotifyProxyUnreachable(NSString *detail);

/// 静默标记代理状态（不弹提示、不写冷却），给启动探测和网络监控定初始态用。
/// 这样「启动连不上 → 后来恢复」才能正确弹出一次「代理已恢复」。
FOUNDATION_EXPORT void YTPNotifyProxyStateSilent(BOOL up);

NS_ASSUME_NONNULL_END
