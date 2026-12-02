//
//  YTPGestureController.m
//

#import "YTPGestureController.h"

#import <QuartzCore/QuartzCore.h>

#import "YTPRuntime.h"
#import "YTPLog.h"
#import "YTPHookConfig.h"
#import "YTProxySettingsViewController.h"

static BOOL gGestureAvailable = NO;

BOOL YTPGestureAvailable(void) {
    return gGestureAvailable;
}

#pragma mark - 窗口 / 控制器查找

static UIWindow *YTPKeyWindow(void) {
    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        for (UIWindow *window in windowScene.windows) {
            if (window.windowLevel != UIWindowLevelNormal) continue;
            if (window.isKeyWindow) return window;
            if (!fallback) fallback = window;
        }
        if (fallback) break;
    }
    return fallback;
}

UIViewController *YTPTopViewController(void) {
    UIViewController *vc = YTPKeyWindow().rootViewController;
    while (vc.presentedViewController) {
        vc = vc.presentedViewController;
    }
    return vc;
}

#pragma mark -

@interface YTPGestureController () <UIGestureRecognizerDelegate>

@property (nonatomic, weak, nullable) UIWindow *attachedWindow;
@property (nonatomic, strong, nullable) UILongPressGestureRecognizer *twoFingerPress;
@property (nonatomic, strong, nullable) UINavigationController *settingsNavigation;

@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL settingsVisible;
@property (nonatomic, strong, nullable) UILabel *toastLabel;

- (void)showToast:(NSString *)text;

@end

@implementation YTPGestureController

+ (instancetype)shared {
    static YTPGestureController *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[YTPGestureController alloc] init];
    });
    return instance;
}

#pragma mark - 生命周期

- (void)start {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self start]; });
        return;
    }
    if (self.started) return;
    self.started = YES;

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self
           selector:@selector(windowOrAppStateChanged)
               name:UIApplicationDidBecomeActiveNotification
             object:nil];
    [nc addObserver:self
           selector:@selector(windowOrAppStateChanged)
               name:UIWindowDidBecomeKeyNotification
             object:nil];
    [nc addObserver:self
           selector:@selector(windowOrAppStateChanged)
               name:UIWindowDidBecomeVisibleNotification
             object:nil];

    [self attachToKeyWindowIfNeeded];

    // 构造函数一般比窗口创建更早，这里补几次重试
    __weak typeof(self) weakSelf = self;
    for (NSInteger i = 1; i <= 5; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf attachToKeyWindowIfNeeded];
        });
    }
}

- (void)windowOrAppStateChanged {
    // 回到前台时重新发布一份配置快照：
    // 用户可能在别的进程里改过 plist，或者刚在设置界面保存过。
    YTPHookConfigPublish();
    [self attachToKeyWindowIfNeeded];
}

#pragma mark - 挂手势

- (void)attachToKeyWindowIfNeeded {
    UIWindow *window = YTPKeyWindow();
    if (!window) {
        static BOOL logged = NO;
        if (!logged) { logged = YES; YTPLogLine("ui: 还没有 key window，等通知重试"); }
        return;
    }
    if (window == self.attachedWindow && self.twoFingerPress) return;

    [self detachGestures];

    // 双指长按 0.5 秒呼出设置
    UILongPressGestureRecognizer *press =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                      action:@selector(handleTwoFingerLongPress:)];
    press.numberOfTouchesRequired = 2;
    press.minimumPressDuration = 0.5;
    press.allowableMovement = 30.0;
    press.cancelsTouchesInView = NO;
    press.delaysTouchesBegan = NO;
    press.delaysTouchesEnded = NO;
    press.delegate = self;
    [window addGestureRecognizer:press];

    self.twoFingerPress = press;
    self.attachedWindow = window;
    gGestureAvailable   = YES;

    YTPLogLine("ui: 手势已挂到 %s 的 key window", YTPCurrentBundleID().UTF8String ?: "?");
}

- (void)detachGestures {
    UIWindow *window = self.attachedWindow;
    if (window && self.twoFingerPress) {
        [window removeGestureRecognizer:self.twoFingerPress];
    }
    self.twoFingerPress = nil;
    self.attachedWindow = nil;
}

- (void)handleTwoFingerLongPress:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) return;
    [self fireEntryVibration];
    [self showSettings];
}

- (void)fireEntryVibration {
    UIImpactFeedbackGenerator *generator =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [generator impactOccurred];
}

#pragma mark - UIGestureRecognizerDelegate

// 和 App 自己的手势共存，别把别人的长按 / 拖拽搞坏
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
        shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    return !self.settingsVisible;
}

#pragma mark - 设置界面

- (void)showSettings {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.settingsVisible) return;

        UIViewController *host = YTPTopViewController();
        if (!host) {
            YTPShowToast(@"界面还没准备好，稍后再试");
            return;
        }

        YTProxySettingsViewController *vc = [[YTProxySettingsViewController alloc] init];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationFormSheet;

        __weak typeof(self) weakSelf = self;
        vc.onClose = ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            strongSelf.settingsVisible = NO;
            strongSelf.settingsNavigation = nil;
        };

        self.settingsVisible = YES;
        self.settingsNavigation = nav;

        [host presentViewController:nav animated:YES completion:nil];
    });
}

#pragma mark - Toast

- (void)showToast:(NSString *)text {
    if (text.length == 0) return;
    UIView *host = YTPTopViewController().view;
    if (!host) return;

    [self.toastLabel removeFromSuperview];

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = text;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    label.textColor = UIColor.whiteColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.82];
    label.layer.cornerRadius = 10;
    label.layer.masksToBounds = YES;

    CGSize size = [label sizeThatFits:CGSizeMake(MIN(300.0, host.bounds.size.width - 40.0), CGFLOAT_MAX)];
    label.frame = CGRectMake(0, 0, size.width + 28.0, size.height + 20.0);
    label.center = CGPointMake(host.bounds.size.width / 2.0, host.bounds.size.height - 130.0);
    label.userInteractionEnabled = NO;

    [host addSubview:label];
    self.toastLabel = label;

    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.25
                          delay:1.6
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        weakSelf.toastLabel.alpha = 0;
    } completion:^(BOOL finished) {
        [weakSelf.toastLabel removeFromSuperview];
    }];
}

@end

#pragma mark - C 接口

void YTPShowToast(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[YTPGestureController shared] showToast:text];
    });
}
