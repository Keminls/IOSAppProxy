//
//  YTPNotifier.m
//

#import "YTPNotifier.h"

#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>

#import "YTPGestureController.h"
#import "YTPLog.h"
#import "YTPRuntime.h"
#import "YTProxyConfig.h"

static NSString *const kLastReadyKey    = @"ytp.notify.readyAt";
static NSString *const kLastDisabledKey = @"ytp.notify.disabledAt";
static NSString *const kLastUnreachableKey = @"ytp.notify.unreachableAt";
static NSString *const kProxyStateKey   = @"ytp.notify.proxyState";   // @"down" / @"up"
static NSString *const kLastProxyStateKey = @"ytp.notify.proxyStateAt";

// 两次提醒之间的最小间隔：YouTube 在后台会被系统反复拉起，不限制会一直响
static const NSTimeInterval kReadyGap    = 10 * 60;
static const NSTimeInterval kReadyForegroundGap = 30;
static const NSTimeInterval kDisabledGap = 10 * 60;
static const NSTimeInterval kProxyStateGap = 60;   // 断开/恢复提示冷却，防网络抖动来回刷

static NSUserDefaults *ytp_notify_defaults(void) {
    static NSUserDefaults *ud = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ud = [[NSUserDefaults alloc] initWithSuiteName:YTPPrefsSuiteName];
    });
    return ud;
}

static BOOL ytp_notify_allowed(NSString *key, NSTimeInterval gap) {
    NSUserDefaults *ud = ytp_notify_defaults();
    if (!ud) return YES;
    NSTimeInterval last = [ud doubleForKey:key];
    if (last <= 0) return YES;
    return ([NSDate timeIntervalSinceReferenceDate] - last) >= gap;
}

static void ytp_notify_mark(NSString *key) {
    NSUserDefaults *ud = ytp_notify_defaults();
    if (!ud) return;
    [ud setDouble:[NSDate timeIntervalSinceReferenceDate] forKey:key];
}

/// 屏幕提示现在分两行（状态 / 地址），中间是换行符。
/// 日志是「一行一条」的格式，直接写 \n 会把一条记录劈成两行、还丢掉时间戳。
static NSString *ytp_notify_one_line(NSString *text) {
    return [text stringByReplacingOccurrencesOfString:@"\n" withString:@" / "];
}

/// App 在后台时（看不到 toast）才发系统通知。
/// 前台不发：iOS 前台投递本地通知要靠 UNUserNotificationCenterDelegate，
/// 而那个 delegate 是宿主 App（YouTube）自己的，我们抢过来会破坏它原有的通知行为。
static void ytp_notify_post_system(NSString *title, NSString *body, NSString *identifier) {
    @try {
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        if (!center) return;

        [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
            BOOL allowed = (settings.authorizationStatus == UNAuthorizationStatusAuthorized ||
                            settings.authorizationStatus == UNAuthorizationStatusProvisional);
            if (!allowed) {
                YTPLogLine("notify: 宿主 App 没有通知权限，跳过系统通知");
                return;
            }

            UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
            content.title = title;
            content.body  = body;
            content.sound = nil;                  // 静音，别吓人

            UNNotificationRequest *req =
                [UNNotificationRequest requestWithIdentifier:identifier
                                                     content:content
                                                     trigger:nil];   // nil = 立即投递
            [center addNotificationRequest:req withCompletionHandler:^(NSError *error) {
                if (error) {
                    YTPLogLine("notify: 系统通知失败 %s", error.localizedDescription.UTF8String);
                } else {
                    YTPLogLine("notify: 已发系统通知");
                }
            }];
        }];
    } @catch (NSException *e) {
        YTPLogLine("notify: 系统通知异常 %s", e.reason.UTF8String ?: "?");
    }
}

void YTPNotifyTweakReady(NSString *serverText) {
    if (serverText.length == 0) serverText = @"代理已连接";

    // 只说一句：连到哪儿、多快。以前是「IOSAppProxy 已启用 / bundleID · SOCKS5 …」，
    // 对用户来说前两截都是噪音 —— 注入进来本来就在那个 App 里，报 bundle id 做什么。
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplicationState state = [UIApplication sharedApplication].applicationState;

        if (state == UIApplicationStateActive) {
            // 前台：用户就在看，每次打开都给。只挡 30 秒内的重复
            // （一次启动可能被触发两遍），不再用 10 分钟冷却 ——
            // 那本来是给后台反复拉起用的，套在前台会让用户觉得「提示时有时无」。
            if (!ytp_notify_allowed(kLastReadyKey, kReadyForegroundGap)) {
                YTPLogLine("notify: 30 秒内已提示过，跳过");
                return;
            }
            ytp_notify_mark(kLastReadyKey);
            YTPLogLine("notify: %s", ytp_notify_one_line(serverText).UTF8String);
            YTPShowNotice(serverText);      // 屏幕提示，4 秒，看得清
        } else {
            // 后台：YouTube 这类 App 会被系统反复拉起，这里必须保持长冷却
            if (!ytp_notify_allowed(kLastReadyKey, kReadyGap)) return;
            ytp_notify_mark(kLastReadyKey);
            YTPLogLine("notify: %s（后台）", ytp_notify_one_line(serverText).UTF8String);
            ytp_notify_post_system(@"IOSAppProxy", ytp_notify_one_line(serverText), @"iosappproxy.ready");
        }
    });
}

void YTPNotifyTweakDisabled(NSString *reason) {
    // 用户主动关代理 / 改配置会重置熔断，运行状态回到「正常」，
    // 否则状态还停在 down，下次真的断开时会被去重逻辑吞掉。
    NSUserDefaults *ud = ytp_notify_defaults();
    [ud setObject:@"up" forKey:kProxyStateKey];

    if (!ytp_notify_allowed(kLastDisabledKey, kDisabledGap)) return;
    ytp_notify_mark(kLastDisabledKey);

    NSString *text = reason.length ? reason : @"代理未启用";
    YTPLogLine("notify: %s", ytp_notify_one_line(text).UTF8String);

    // 关掉代理是用户自己的选择，不值得弹系统通知，屏幕上提一句就够
    YTPShowToast(text);
}

/// 断开/恢复共用的状态翻转：只有状态真的变了、且过了冷却才提示。
/// 状态写在 NSUserDefaults 里，进程重启后也能保持——避免「昨天断开、今天恢复」
/// 时突然冒出一句莫名其妙的「已恢复」。
static void ytp_notify_proxy_state(NSString *state, NSString *text) {
    NSUserDefaults *ud = ytp_notify_defaults();
    if (!ud) return;
    NSString *prev = [ud stringForKey:kProxyStateKey];
    if ([prev isEqualToString:state]) return;        // 同一状态不重复提示（防抖动刷屏）
    [ud setObject:state forKey:kProxyStateKey];
    if (!ytp_notify_allowed(kLastProxyStateKey, kProxyStateGap)) return;
    ytp_notify_mark(kLastProxyStateKey);

    YTPLogLine("notify: %s", text.UTF8String ?: "?");
    // 断开/恢复只在屏幕上说一句，不发系统通知：这是转瞬即逝的运行态，
    // 进通知中心反而留下过时信息。
    YTPShowToast(text);
}

/// 启动探测失败：代理明明开着却连不上，必须让用户看见（这正是最该提醒的情况）。
/// 走 4 秒 notice、30 秒独立冷却，不用 disabled 的 10 分钟冷却。
void YTPNotifyProxyUnreachable(NSString *detail) {
    if (!ytp_notify_allowed(kLastUnreachableKey, kReadyForegroundGap)) return;
    ytp_notify_mark(kLastUnreachableKey);

    NSString *text = detail.length ? detail : @"代理连不上";
    YTPLogLine("notify: %s", ytp_notify_one_line(text).UTF8String);
    YTPShowNotice(text);
}

void YTPNotifyProxyDown(void) {
    ytp_notify_proxy_state(@"down", @"代理已断开");
}

void YTPNotifyProxyRestored(void) {
    ytp_notify_proxy_state(@"up", @"代理已恢复");
}
