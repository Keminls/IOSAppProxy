//
//  YTPLinkProbe.m
//  见头文件。只做观察：拦到调用，记一行日志，然后原样交给原实现。
//
//  只挂两个入口，都是「返回值与对象所有权无关」的方法：
//    · -[UIApplication openURL:options:completionHandler:]   void
//    · -[UIApplication openURL:]                             BOOL
//  不挂 SFSafariViewController 的 init：init 家族方法在 ARC 下拦返回值会牵扯
//  +1 / +0 所有权（截错了就是过度释放崩溃），为了记一行日志不值得冒这个险。
//  它走的是同一条「系统浏览器」路径，日志里没必要再区分。
//

#import "YTPLinkProbe.h"

#import "YTPLog.h"

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static int gLinkTotal   = 0;
static int gLinkLogLeft = 10;     // 前 10 条全记，之后每 20 条记一条

int YTPLinkProbeCount(void) {
    return __sync_fetch_and_add(&gLinkTotal, 0);
}

static void ytp_link_note(const char *kind, NSURL *url) {
    int n = __sync_add_and_fetch(&gLinkTotal, 1);
    if (gLinkLogLeft <= 0 && (n % 20) != 0) return;
    if (gLinkLogLeft > 0) gLinkLogLeft--;

    NSString *host = url.host ?: @"";
    NSString *path = url.path ?: @"";
    if (path.length > 60) {
        path = [[path substringToIndex:60] stringByAppendingString:@"…"];
    }
    if (host.length == 0 && url.absoluteString.length > 0) {
        NSString *raw = url.absoluteString;
        host = raw.length > 80 ? [raw substringToIndex:80] : raw;
    }

    YTPLogText(@"ext: %s → %@%@（系统浏览器，独立进程，不走本代理）", kind, host, path);
}

#pragma mark - 替换

static void ytp_hook_instance(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP old = method_setImplementation(m, newImp);
    if (outOrig) *outOrig = old;
}

static void (*gOrigOpenURL)(id, SEL, NSURL *, NSDictionary *, void (^)(BOOL)) = NULL;

static void ytp_openURL(id self, SEL _cmd, NSURL *url, NSDictionary *options,
                        void (^completion)(BOOL)) {
    @autoreleasepool {
        if (url) ytp_link_note("openURL", url);
    }
    if (gOrigOpenURL) gOrigOpenURL(self, _cmd, url, options, completion);
}

static BOOL (*gOrigOpenURLPlain)(id, SEL, NSURL *) = NULL;

static BOOL ytp_openURL_plain(id self, SEL _cmd, NSURL *url) {
    @autoreleasepool {
        if (url) ytp_link_note("openURL", url);
    }
    return gOrigOpenURLPlain ? gOrigOpenURLPlain(self, _cmd, url) : NO;
}

#pragma mark - Install

void YTPLinkProbeInstall(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @autoreleasepool {
            Class appClass = [UIApplication class];
            ytp_hook_instance(appClass,
                              @selector(openURL:options:completionHandler:),
                              (IMP)ytp_openURL, (IMP *)&gOrigOpenURL);
            ytp_hook_instance(appClass,
                              @selector(openURL:),
                              (IMP)ytp_openURL_plain, (IMP *)&gOrigOpenURLPlain);

            YTPLogDebug("ext: 外链探针已安装（app=%d）", appClass != nil);
        }
    });
}
