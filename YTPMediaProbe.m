//
//  YTPMediaProbe.m
//  见头文件。全部是「调用原实现 + 记一行日志」，不改变任何返回值。
//

#import "YTPMediaProbe.h"

#import "YTPHookConfig.h"
#import "YTPLog.h"

#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>

static int gAssetCount   = 0;
static int gSessionCount = 0;
static int gLogLeft      = 40;   // 日志预算：够看清一轮播放即可，别把 512KB 挤爆

static BOOL ytp_mp_enabled(void) {
    ytp_hook_config c;
    YTPHookConfigSnapshot(&c);
    return (c.ready && c.enabled && c.scope > YTP_SCOPE_OFF);
}

// URL 里 query 往往带签名，几百字符，对判断没帮助，截掉。
static NSString *ytp_mp_short_url(NSURL *url) {
    NSString *s = url.absoluteString;
    if (!s) return @"(nil)";
    NSRange q = [s rangeOfString:@"?"];
    if (q.location != NSNotFound && q.location < 120) {
        s = [s substringToIndex:q.location];
    }
    if (s.length > 120) s = [[s substringToIndex:120] stringByAppendingString:@"…"];
    return s;
}

static void ytp_mp_log(const char *tag, NSURL *url) {
    if (!ytp_mp_enabled()) return;
    if (gLogLeft <= 0) return;
    gLogLeft--;
    YTPLogLine("media: %s → %s", tag, ytp_mp_short_url(url).UTF8String ?: "?");
}

static BOOL ytp_mp_is_media_host(NSURL *url) {
    NSString *h = url.host.lowercaseString;
    if (!h) return NO;
    if ([h containsString:@"twimg"])    return YES;
    if ([h containsString:@"video"])    return YES;
    if ([h containsString:@"googlevideo"]) return YES;
    NSString *p = url.path.lowercaseString;
    if ([p hasSuffix:@".m3u8"] || [p hasSuffix:@".mp4"] || [p hasSuffix:@".ts"]) return YES;
    return NO;
}

#pragma mark - 通用 swizzle

static BOOL ytp_mp_swizzle(Class cls, SEL sel, IMP newImp, IMP *outOrig) {
    if (!cls || !sel) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) m = class_getClassMethod(cls, sel);
    if (!m) return NO;
    IMP orig = method_getImplementation(m);
    if (!orig || orig == newImp) return NO;

    if (outOrig) *outOrig = orig;
    method_setImplementation(m, newImp);
    return YES;
}

#pragma mark - AVFoundation

static IMP gOrigAssetWithURL  = NULL;
static IMP gOrigAssetInit     = NULL;
static IMP gOrigItemWithURL   = NULL;
static IMP gOrigItemInit      = NULL;
static IMP gOrigPlayerWithURL = NULL;

static id ytp_mp_assetWithURL(id self, SEL _cmd, NSURL *URL, NSDictionary *opts) {
    typedef id (*Fn)(id, SEL, NSURL *, NSDictionary *);
    id asset = ((Fn)gOrigAssetWithURL)(self, _cmd, URL, opts);
    __sync_fetch_and_add(&gAssetCount, 1);
    ytp_mp_log("AVURLAsset(类方法)", URL);
    return asset;
}

static id ytp_mp_assetInit(id self, SEL _cmd, NSURL *URL, NSDictionary *opts) {
    typedef id (*Fn)(id, SEL, NSURL *, NSDictionary *);
    id asset = ((Fn)gOrigAssetInit)(self, _cmd, URL, opts);
    __sync_fetch_and_add(&gAssetCount, 1);
    ytp_mp_log("AVURLAsset(init)", URL);
    return asset;
}

static id ytp_mp_itemWithURL(id self, SEL _cmd, NSURL *URL) {
    typedef id (*Fn)(id, SEL, NSURL *);
    id item = ((Fn)gOrigItemWithURL)(self, _cmd, URL);
    __sync_fetch_and_add(&gAssetCount, 1);
    ytp_mp_log("AVPlayerItem(类方法)", URL);
    return item;
}

static id ytp_mp_itemInit(id self, SEL _cmd, NSURL *URL, NSArray *keys) {
    typedef id (*Fn)(id, SEL, NSURL *, NSArray *);
    id item = ((Fn)gOrigItemInit)(self, _cmd, URL, keys);
    __sync_fetch_and_add(&gAssetCount, 1);
    ytp_mp_log("AVPlayerItem(init)", URL);
    return item;
}

static id ytp_mp_playerWithURL(id self, SEL _cmd, NSURL *URL) {
    typedef id (*Fn)(id, SEL, NSURL *);
    id p = ((Fn)gOrigPlayerWithURL)(self, _cmd, URL);
    __sync_fetch_and_add(&gAssetCount, 1);
    ytp_mp_log("AVPlayer(类方法)", URL);
    return p;
}

#pragma mark - NSURLSession（看视频分片是不是走这里）

static IMP gOrigDataTaskReq = NULL;
static IMP gOrigDataTaskUrl = NULL;

static id ytp_mp_dataTaskReq(id self, SEL _cmd, NSURLRequest *req) {
    typedef id (*Fn)(id, SEL, NSURLRequest *);
    id task = ((Fn)gOrigDataTaskReq)(self, _cmd, req);
    if (req.URL && ytp_mp_is_media_host(req.URL)) {
        __sync_fetch_and_add(&gSessionCount, 1);
        ytp_mp_log("NSURLSession 视频请求", req.URL);
    }
    return task;
}

static id ytp_mp_dataTaskUrl(id self, SEL _cmd, NSURL *URL) {
    typedef id (*Fn)(id, SEL, NSURL *);
    id task = ((Fn)gOrigDataTaskUrl)(self, _cmd, URL);
    if (URL && ytp_mp_is_media_host(URL)) {
        __sync_fetch_and_add(&gSessionCount, 1);
        ytp_mp_log("NSURLSession 视频请求(URL)", URL);
    }
    return task;
}

#pragma mark - 安装

int YTPMediaAssetCount(void)   { return __sync_fetch_and_add(&gAssetCount, 0); }
int YTPMediaSessionCount(void) { return __sync_fetch_and_add(&gSessionCount, 0); }

void YTPMediaProbeInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class c = NSClassFromString(@"AVURLAsset");
        ytp_mp_swizzle(c, @selector(URLAssetWithURL:options:), (IMP)ytp_mp_assetWithURL, &gOrigAssetWithURL);
        ytp_mp_swizzle(c, @selector(initWithURL:options:),      (IMP)ytp_mp_assetInit,      &gOrigAssetInit);

        Class i = NSClassFromString(@"AVPlayerItem");
        ytp_mp_swizzle(i, @selector(playerItemWithURL:), (IMP)ytp_mp_itemWithURL, &gOrigItemWithURL);
        ytp_mp_swizzle(i, @selector(initWithURL:automaticallyLoadedAssetKeys:),
                       (IMP)ytp_mp_itemInit, &gOrigItemInit);

        Class p = NSClassFromString(@"AVPlayer");
        ytp_mp_swizzle(p, @selector(playerWithURL:), (IMP)ytp_mp_playerWithURL, &gOrigPlayerWithURL);

        Class s = NSClassFromString(@"NSURLSession");
        ytp_mp_swizzle(s, @selector(dataTaskWithRequest:), (IMP)ytp_mp_dataTaskReq, &gOrigDataTaskReq);
        ytp_mp_swizzle(s, @selector(dataTaskWithURL:),     (IMP)ytp_mp_dataTaskUrl, &gOrigDataTaskUrl);

        YTPLogLine("media: 探针已安装（AVURLAsset / AVPlayerItem / AVPlayer / NSURLSession，只记录不改行为）");
    });
}
