//
//  YTPGestureController.h
//  手势入口：双指长按打开设置界面。
//  用系统手势识别器挂在宿主窗口上，不依赖 substrate，注入到什么 App 都能用。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 底部 toast（任意线程可调），约 1.8 秒
FOUNDATION_EXPORT void YTPShowToast(NSString *text);

/// 同上，但停留更久（用于「插件已启用」这种需要看清的提示）
FOUNDATION_EXPORT void YTPShowNotice(NSString *text);

/// 当前最顶层的 ViewController
FOUNDATION_EXPORT UIViewController * _Nullable YTPTopViewController(void);

@interface YTPGestureController : NSObject

+ (instancetype)shared;

/// 构造函数里调用：注册通知，等宿主窗口就绪后挂手势
- (void)start;

/// 手动打开设置界面（已打开时忽略）
- (void)showSettings;

@end

NS_ASSUME_NONNULL_END
