//
//  YTPRuntime.h
//  运行期状态（hook 引擎类型、是否有手势入口等），给设置界面展示用。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// "ElleKit / Substrate" / "槽位重绑定" / "未挂载" / "安全模式"
FOUNDATION_EXPORT NSString *YTPHookEngineName(void);

/// 引擎 + 细节，例如 "槽位重绑定（12 处）"
FOUNDATION_EXPORT NSString *YTPHookSummary(void);

/// 当前被注入 App 的 bundle id
FOUNDATION_EXPORT NSString *YTPCurrentBundleID(void);

/// 双指长按手势是否已经挂到宿主窗口上
FOUNDATION_EXPORT BOOL YTPGestureAvailable(void);

/// 临时关掉本线程的 hook 拦截（给「测试连接」用，避免自己连自己被改写）
FOUNDATION_EXPORT void YTPSetBypassHook(BOOL bypass);

/// 重新扫描「还没扫过」的镜像。
/// 改完「Hook 范围」后调用一次就能生效；走 inline hook 时这个函数什么都不做。
FOUNDATION_EXPORT void YTPHookRescan(void);

/// connect hook 被真实调用的累计次数。
/// 槽位替换了几十处但这个值一直是 0，说明本进程的流量**根本不走 connect**
/// （典型：App 用 CFNetwork 内置代理 / Network.framework / 自己的 QUIC 栈）。
/// X 就是这种情况 —— 看到 0 不必当成故障，但要知道低层这层没参与。
FOUNDATION_EXPORT int YTPConnectHitCount(void);

/// getaddrinfo hook 被真实调用的累计次数。同样为 0 说明解析不经过我们。
FOUNDATION_EXPORT int YTPGetAddrInfoHitCount(void);

/// CFNetworkCopySystemProxySettings 被调用的累计次数。
/// 这个数字正常应该一直在涨（CFNetwork 每建一条连接都会问一次）。
/// 它涨、但「隧道累计」不涨 → 系统代理没被采纳，或媒体加载不在本进程。
FOUNDATION_EXPORT int YTPSystemProxyHitCount(void);

/// 系统代理层因为监听端口起不来而退回「直连上游」的次数（正常应为 0）。
FOUNDATION_EXPORT int YTPSystemProxyListenerMissed(void);

NS_ASSUME_NONNULL_END
