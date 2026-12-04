//
//  YTPLinkProbe.m
//  见头文件。只做观察：拦到调用，记一行日志，然后原样交给原实现。
//
//  只挂「返回值与对象所有权无关」的方法：
//    · -[UIApplication openURL:options:completionHandler:]   void
//    · -[UIApplication openURL:]                             BOOL
//    · -[UIViewController presentViewController:animated:completion:]  void
//      —— 用来识别 SFSafariViewController 这类系统浏览器组件。
//  不挂 SFSafariViewController 的 init：init 家族方法在 ARC 下拦返回值会牵扯
//  +1 / +0 所有权（截错了就是过度释放崩溃），为了记一行日志不值得冒这个险。
//  改从「呈现」这个 void 入口看，类名能拿到，浏览器是哪一个也说得清。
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

// X 的「网页」不用 openURL，而是直接 present SFSafariViewController。
// 页面由 SafariViewService 进程渲染，本进程注入的 dylib 完全看不到它的网络请求，
// 所以只记一行，把「不是我们漏了，是进程边界」这件事写清楚。
static void (*gOrigPresent)(id, SEL, UIViewController *, BOOL, void (^)(void)) = NULL;

static void ytp_present_vc(id self, SEL _cmd, UIViewController *vc,
                           BOOL animated, void (^completion)(void)) {
    @autoreleasepool {
        if (vc) {
            NSString *name = NSStringFromClass([vc class]);
            if ([name rangeOfString:@"Safari"].location != NSNotFound ||
                [name rangeOfString:@"Authentication"].location != NSNotFound) {
                YTPLogText(@"ext: 呈现 %@ → 系统浏览器组件（独立进程，不走本代理）", name);
            }
        }
    }
    if (gOrigPresent) gOrigPresent(self, _cmd, vc, animated, completion);
}

// X 的网页没走 openURL，也没触发 present 拦截，说明它用的是另一条页面组件路径。
// 补两个观察点：WKWebView 的请求、SFSafariViewController 的显示。
// 两者都在系统进程里取数据，进程内 dylib 看不到其网络流量，只记一行说明。
static BOOL gPageProbeInstalled = NO;
static id (*gOrigWKLoadRequest)(id, SEL, NSURLRequest *) = NULL;

static id ytp_wk_loadRequest(id self, SEL _cmd, NSURLRequest *req) {
    @autoreleasepool {
        NSString *host = req.URL.host ?: @"";
        if (host.length) {
            YTPLogText(@"ext: WKWebView 加载 %@ → 页面由系统网络进程加载，不走本代理", host);
        }
    }
    return gOrigWKLoadRequest ? gOrigWKLoadRequest(self, _cmd, req) : nil;
}

static void (*gOrigSafariAppear)(id, SEL, BOOL) = NULL;

static void ytp_safari_appear(id self, SEL _cmd, BOOL animated) {
    @autoreleasepool {
        YTPLogText(@"ext: SFSafariViewController 已显示 → 系统浏览器组件（独立进程，不走本代理）");
    }
    if (gOrigSafariAppear) gOrigSafariAppear(self, _cmd, animated);
}

static void ytp_install_page_probe(void) {
    if (gPageProbeInstalled) return;
    @autoreleasepool {
        // WebKit / SafariServices 可能是懒加载，装不上就等下两轮再试。
        Class wk = objc_getClass("WKWebView");
        Class sf = objc_getClass("SFSafariViewController");
        if (wk) ytp_hook_instance(wk, @selector(loadRequest:),
                                  (IMP)ytp_wk_loadRequest, (IMP *)&gOrigWKLoadRequest);
        if (sf) ytp_hook_instance(sf, @selector(viewDidAppear:),
                                  (IMP)ytp_safari_appear, (IMP *)&gOrigSafariAppear);
        if (wk || sf) {
            gPageProbeInstalled = YES;
            YTPLogDebug("ext: 页面组件探针已安装（wk=%d safari=%d）", wk != nil, sf != nil);
        }
    }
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

            ytp_hook_instance([UIViewController class],
                              @selector(presentViewController:animated:completion:),
                              (IMP)ytp_present_vc, (IMP *)&gOrigPresent);

            ytp_install_page_probe();
            // 这两个类可能晚于插件初始化才被加载，补两次机会。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ ytp_install_page_probe(); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ ytp_install_page_probe(); });

            YTPLogDebug("ext: 外链探针已安装（app=%d）", appClass != nil);
        }
    });
}
