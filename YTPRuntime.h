//
//  YTPRuntime.h
//  运行期状态（hook 引擎类型、是否有手势入口等），给设置界面展示用。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// "ElleKit/Substrate inline hook" / "fishhook 符号重绑定" / "未挂载"
FOUNDATION_EXPORT NSString *YTPHookEngineName(void);

/// 当前被注入 App 的 bundle id
FOUNDATION_EXPORT NSString *YTPCurrentBundleID(void);

/// 双指长按手势是否已经挂到宿主窗口上
FOUNDATION_EXPORT BOOL YTPGestureAvailable(void);

/// 临时关掉本线程的 hook 拦截（给「测试连接」用，避免自己连自己被改写）
FOUNDATION_EXPORT void YTPSetBypassHook(BOOL bypass);

NS_ASSUME_NONNULL_END
