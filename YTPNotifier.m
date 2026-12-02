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

// 两次提醒之间的最小间隔：YouTube 在后台会被系统反复拉起，不限制会一直响
static const NSTimeInterval kReadyGap    = 10 * 60;
static const NSTimeInterval kDisabledGap = 10 * 60;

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
    if (serverText.length == 0) serverText = @"代理已生效";

    if (!ytp_notify_allowed(kLastReadyKey, kReadyGap)) {
        YTPLogLine("notify: 距上次提醒不足 10 分钟，跳过");
        return;
    }
    ytp_notify_mark(kLastReadyKey);

    YTPLogLine("notify: 插件已启用（%s）", serverText.UTF8String);

    NSString *line1 = @"IOSAppProxy 已启用";
    NSString *line2 = [NSString stringWithFormat:@"%@ · %@", YTPCurrentBundleID(), serverText];

    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplicationState state = [UIApplication sharedApplication].applicationState;
        if (state == UIApplicationStateActive) {
            // 前台：屏幕提示最可靠，4 秒，看得清
            YTPShowNotice([NSString stringWithFormat:@"✅ %@\n%@", line1, line2]);
        } else {
            ytp_notify_post_system(line1, line2, @"iosappproxy.ready");
        }
    });
}

void YTPNotifyTweakDisabled(NSString *reason) {
    if (!ytp_notify_allowed(kLastDisabledKey, kDisabledGap)) return;
    ytp_notify_mark(kLastDisabledKey);

    NSString *text = reason.length ? reason : @"代理未启用";
    YTPLogLine("notify: %s", text.UTF8String);

    // 关掉代理是用户自己的选择，不值得弹系统通知，屏幕上提一句就够
    YTPShowToast([NSString stringWithFormat:@"IOSAppProxy：%@", text]);
}
