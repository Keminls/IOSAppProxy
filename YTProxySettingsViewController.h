//
//  YTProxySettingsViewController.h
//  App 内的代理设置界面：开关、服务器、高级、诊断。
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface YTProxySettingsViewController : UIViewController

/// 关闭（点「关闭」或下拉手势）时回调
@property (nonatomic, copy, nullable) void (^onClose)(void);

@end

NS_ASSUME_NONNULL_END
