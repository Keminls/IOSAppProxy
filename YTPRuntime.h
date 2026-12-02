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

NS_ASSUME_NONNULL_END
