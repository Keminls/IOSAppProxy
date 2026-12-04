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
    UIApplication *app = UIApplication.sharedApplication;

    NSMutableArray<UIWindow *> *all = [NSMutableArray array];
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        [all addObjectsFromArray:windowScene.windows];
    }
    // connectedScenes 偶尔为空（启动极早期），退回老接口
    if (all.count == 0) [all addObjectsFromArray:app.windows];

    UIWindow *firstVisible = nil;
    UIWindow *normalLevel  = nil;

    for (UIWindow *window in all) {
        if (window.isHidden || window.alpha < 0.01) continue;
        if (window.isKeyWindow) return window;
        if (!firstVisible) firstVisible = window;
        // 不限死 UIWindowLevelNormal：有的 App 主窗口是 normal + 1
        if (!normalLevel && window.windowLevel == UIWindowLevelNormal) normalLevel = window;
    }
    return firstVisible ?: normalLevel;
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
@property (nonatomic, strong, nullable) dispatch_source_t attachTimer;
@property (nonatomic, assign) NSInteger attachTicks;

- (void)showToast:(NSString *)text;
- (void)showToast:(NSString *)text duration:(NSTimeInterval)duration;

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
    [self startAttachWatchdog];
}

// 窗口不一定什么时候才建好：YouTube 这类 App 启动 3 秒以上才出窗口很常见，
// 而 UIApplicationDidBecomeActive 在我们注册监听之前就已经发过了，
// 之后也不会再发。所以只靠「几个短重试 + 通知」必然挂不上，
// 必须自己持续轮询到挂上为止。
- (void)startAttachWatchdog {
    if (self.attachTimer) return;

    dispatch_source_t timer =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!timer) return;

    self.attachTimer = timer;
    self.attachTicks = 0;

    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;

        [self attachToKeyWindowIfNeeded];
        self.attachTicks++;

        // 前 20 秒每 0.4 秒试一次（启动阶段），之后降到每 4 秒复查一次，
        // 应付全屏播放、切换窗口这类会让 key window 被替换的场景。
        if (self.attachTicks == 50) {
            dispatch_source_set_timer(self.attachTimer,
                                      dispatch_time(DISPATCH_TIME_NOW, 0),
                                      (uint64_t)(4.0 * NSEC_PER_SEC),
                                      (uint64_t)(1.0 * NSEC_PER_SEC));
        }
    });

    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              (uint64_t)(0.4 * NSEC_PER_SEC),
                              (uint64_t)(0.1 * NSEC_PER_SEC));
    dispatch_resume(timer);
}

- (void)windowOrAppStateChanged {
    // 回到前台时重新发布一份配置快照：用户可能在别的进程里改过 plist，
    // 或者刚在设置界面保存过。但读 NSUserDefaults 要等 cfprefsd 的 XPC 回复，
    // 绝对不能放在主线程上（这三个通知在启动阶段会连着来好几次）。
    static NSTimeInterval lastPublish = 0;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - lastPublish > 1.5) {
        lastPublish = now;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            YTPHookConfigPublish();
        });
    }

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

    YTPLogLine("ui: 手势已挂到 %s 的窗口（class=%s level=%.0f）",
               YTPCurrentBundleID().UTF8String ?: "?",
               NSStringFromClass([window class]).UTF8String ?: "?",
               (double)window.windowLevel);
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
            YTPShowToast(@"界面尚未就绪，请稍后重试");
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
    [self showToast:text duration:1.6];
}

- (void)showToast:(NSString *)text duration:(NSTimeInterval)duration {
    if (text.length == 0) return;
    UIView *host = YTPTopViewController().view;
    if (!host) return;

    [self.toastLabel removeFromSuperview];

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.text = text;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    label.textColor = UIColor.whiteColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.backgroundColor = [UIColor colorWithWhite:0 alpha:0.82];
    label.layer.cornerRadius = 10;
    label.layer.masksToBounds = YES;

    // 启动提示是两行：第一行「代理已连接，延迟 Nms」，第二行具体地址。
    // 用富文本分别设字号 / 颜色，地址小一档、淡一点，主次一眼看清。
    // 其他 toast（设置界面 those）是单行纯文本，走原样。
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    if (lines.count > 1) {
        NSMutableAttributedString *rich = [[NSMutableAttributedString alloc] init];
        [rich appendAttributedString:[[NSAttributedString alloc]
            initWithString:lines[0]
                attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightMedium],
                              NSForegroundColorAttributeName: UIColor.whiteColor }]];
        for (NSUInteger i = 1; i < lines.count; i++) {
            [rich appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n"]];
            [rich appendAttributedString:[[NSAttributedString alloc]
                initWithString:lines[i]
                    attributes:@{ NSFontAttributeName: [UIFont systemFontOfSize:11 weight:UIFontWeightRegular],
                                  NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.72] }]];
        }
        label.attributedText = rich;
        label.numberOfLines = (NSInteger)lines.count;
        label.lineBreakMode = NSLineBreakByTruncatingMiddle;  // 地址太长时截中间，保留头尾的协议和端口
    } else {
        label.text = text;
        // 单行场景也不让长文案折成两行再压住内容：跟随屏宽、必要时缩字号。
        label.numberOfLines = 1;
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.75;
    }

    // 宽度跟着屏幕走，而不是写死 300pt；左右各留 12pt。
    CGFloat maxWidth = host.bounds.size.width - 24.0;
    CGSize size = [label sizeThatFits:CGSizeMake(maxWidth, CGFLOAT_MAX)];
    size.width = MIN(size.width, maxWidth);
    label.frame = CGRectMake(0, 0, size.width + 24.0, size.height + 18.0);
    label.center = CGPointMake(host.bounds.size.width / 2.0, host.bounds.size.height - 130.0);
    label.userInteractionEnabled = NO;

    [host addSubview:label];
    self.toastLabel = label;

    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.25
                          delay:duration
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

void YTPShowNotice(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[YTPGestureController shared] showToast:text duration:4.0];
    });
}
