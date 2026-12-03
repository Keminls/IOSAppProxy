//
//  YTPMediaRelay.m
//  见头文件。三块：本地 HTTP 媒体服务、AVURLAsset 地址改写、统计。
//

#import "YTPMediaRelay.h"

#import "YTPHookConfig.h"
#import "YTPLog.h"
#import "YTPSessionProxy.h"

#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>

#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <pthread.h>
#import <errno.h>
#import <string.h>
#import <time.h>

/// 定义在文件末尾，这里先声明（清单改写与 asset 改写都会用到）。
NSURL * _Nullable YTPMediaRelayWrapURL(NSURL *origin);

#pragma mark - 可调参数

/// 同时服务的客户端连接数。
///
/// 一开始想给 24（播放一个视频会开好几条连接），但每个连接是一个阻塞线程、
/// 每条上游响应整包读进内存，峰值内存随上限线性上升 —— 长视频会话被 jetsam
/// 杀掉，用户看到的就是「闪退」。8 和上游 NSURLSession 的 per-host 上限对齐，
/// 超出的连接在 accept 侧等信号量（内核 backlog 接住），播放器看到的是
/// 「起播慢一点」而不是「分片失败」。
static const int kYTPMRMaxClients = 8;

/// 请求头上限。AVFoundation 发的头很小。
static const size_t kYTPMRMaxHeader = 16 * 1024;

/// 单条上游请求的超时（分片 / 清单）。
static const int64_t kYTPMRSemaphoreTimeout = 45LL * NSEC_PER_SEC;

/// 单个响应体硬上限。HLS 分片通常几百 KB；接近这个数量级只可能是
/// 上游忽略了 Range、开始回整个文件，那种情况宁可 502 也不要把堆撑爆。
static const NSUInteger kYTPMRMaxBodyBytes = 32 * 1024 * 1024;

#pragma mark - 状态

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static int gListenFD = -1;
static uint16_t gPort = 0;
static dispatch_semaphore_t gSlots = NULL;

/// 本地服务启动失败的冷却，避免每一帧都重试 bind。
static int64_t gNextStartAttemptNs = 0;

static volatile int gHookCount     = 0;
static volatile int gRewriteCount  = 0;
static volatile int gServeCount    = 0;
static volatile int gOKCount       = 0;
static volatile int gFailCount     = 0;
static volatile int gPlaylistCount = 0;

/// 日志预算：前若干条全记，之后每 N 条记一条，避免 512KB 日志被刷爆。
static volatile int gRewriteLogLeft = 6;
static volatile int gServeLogLeft   = 6;
static volatile int gOKLogLeft      = 6;
static volatile int gFailLogLeft    = 20;

static NSString *gLastFail = nil;
static pthread_mutex_t gLastFailLock = PTHREAD_MUTEX_INITIALIZER;

static void ytp_mr_note_fail(NSString *text) {
    if (!text.length) return;
    pthread_mutex_lock(&gLastFailLock);
    gLastFail = [text copy];
    pthread_mutex_unlock(&gLastFailLock);
}

#pragma mark - 小工具

static NSString *ytp_mr_header(NSHTTPURLResponse *response, NSString *name) {
    if (!response) return nil;
    NSDictionary *fields = response.allHeaderFields;
    for (NSString *key in fields) {
        if ([key isKindOfClass:[NSString class]] &&
            [key caseInsensitiveCompare:name] == NSOrderedSame) {
            id value = fields[key];
            return [value isKindOfClass:[NSString class]] ? value : [value description];
        }
    }
    return nil;
}

/// 原始地址编进路径。用 base64url 而不是百分号编码，是因为播放器与
/// 本地服务之间会反复解析这个 URL，base64url 不含 / ? & # 这些分隔符，
/// 不会被任何一层截断。
static NSString *ytp_mr_b64_encode(NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return nil;
    NSString *b64 = [data base64EncodedStringWithOptions:0];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"=" withString:@""];
    return b64;
}

static NSString *ytp_mr_b64_decode(NSString *token) {
    if (!token.length) return nil;
    NSString *s = [[token stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                        stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    NSUInteger rem = s.length % 4;
    if (rem == 1) return nil;                       // 长度不可能
    if (rem) s = [s stringByAppendingString:[@"===" substringToIndex:4 - rem]];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:s options:0];
    if (!data.length) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static BOOL ytp_mr_send_all(int fd, const void *bytes, size_t length) {
    const uint8_t *cursor = (const uint8_t *)bytes;
    size_t sent = 0;
    while (sent < length) {
        ssize_t n = send(fd, cursor + sent, length - sent, 0);
        if (n > 0) { sent += (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        return NO;
    }
    return YES;
}

static NSString *ytp_mr_reason(NSInteger status) {
    switch (status) {
        case 200: return @"OK";
        case 206: return @"Partial Content";
        case 400: return @"Bad Request";
        case 404: return @"Not Found";
        case 405: return @"Method Not Allowed";
        case 416: return @"Range Not Satisfiable";
        case 502: return @"Bad Gateway";
        case 503: return @"Service Unavailable";
        case 504: return @"Gateway Timeout";
        default:  return @"Unknown";
    }
}

/// declaredLength < 0 表示「用 body 长度」。HEAD 没有 body，但要给出真实长度。
static BOOL ytp_mr_send_response(int fd, NSInteger status, NSString *contentType,
                                 NSString *contentRange, NSData *body,
                                 long long declaredLength, BOOL headOnly) {
    long long length = declaredLength >= 0 ? declaredLength : (long long)body.length;
    NSMutableString *head = [NSMutableString stringWithCapacity:256];
    [head appendFormat:@"HTTP/1.1 %ld %@\r\n", (long)status, ytp_mr_reason(status)];
    [head appendFormat:@"Content-Type: %@\r\n",
        contentType.length ? contentType : @"application/octet-stream"];
    [head appendFormat:@"Content-Length: %lld\r\n", length];
    [head appendString:@"Accept-Ranges: bytes\r\n"];
    if (contentRange.length) [head appendFormat:@"Content-Range: %@\r\n", contentRange];
    // 不让 AVFoundation 把我们转发的字节存进它自己的缓存。
    [head appendString:@"Cache-Control: no-store\r\n"];
    [head appendString:@"Connection: close\r\n\r\n"];

    NSData *headData = [head dataUsingEncoding:NSUTF8StringEncoding];
    if (!ytp_mr_send_all(fd, headData.bytes, headData.length)) return NO;
    if (headOnly || body.length == 0) return YES;
    return ytp_mr_send_all(fd, body.bytes, body.length);
}

#pragma mark - 上游取流

@interface YTPMRFetchResult : NSObject
@property (nonatomic, assign) NSInteger status;
@property (nonatomic, copy)   NSString *contentType;
@property (nonatomic, copy)   NSString *contentRange;
@property (nonatomic, strong) NSData   *body;
@property (nonatomic, copy)   NSString *error;
/// 上游 Content-Length，缺失为 -1。HEAD 要如实回答长度。
@property (nonatomic, assign) long long expectedLength;
@end

@implementation YTPMRFetchResult
@end

/// 专门给媒体转发用的 session。
///
/// 关键就在这一句：它的 configuration 带着代理字典，所以转发出去的字节
/// 真的走用户的代理（SOCKS5 / HTTP），而不是从本机直连。
/// 代理参数变了要重建，否则这个 session 会一直用建它时那份字典 ——
/// 和 NSURLSession 的固有行为一致。
static pthread_mutex_t gSessionLock = PTHREAD_MUTEX_INITIALIZER;
static NSURLSession *gSession = nil;
static NSString *gSessionKey = nil;

static NSURLSession *ytp_mr_session(void) {
    NSDictionary *proxy = YTPSessionProxyDictionaryIgnoringScope();
    if (!proxy) return nil;
    NSString *key = proxy.description;

    pthread_mutex_lock(&gSessionLock);
    if (gSession && gSessionKey && [gSessionKey isEqualToString:key]) {
        NSURLSession *session = gSession;
        pthread_mutex_unlock(&gSessionLock);
        return session;
    }
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
    [config setConnectionProxyDictionary:proxy];
    config.requestCachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
    config.URLCache = nil;
    config.timeoutIntervalForRequest = 30.0;
    config.timeoutIntervalForResource = 120.0;
    config.HTTPMaximumConnectionsPerHost = 8;
    gSession = [NSURLSession sessionWithConfiguration:config];
    gSessionKey = [key copy];
    NSURLSession *session = gSession;
    pthread_mutex_unlock(&gSessionLock);

    YTPLogLine("video: 取流会话已建立（代理 %@）",
               proxy[@"SOCKSProxy"] ?: proxy[@"HTTPSProxy"] ?: @"?");
    return session;
}

static YTPMRFetchResult *ytp_mr_fetch(NSURL *url, NSString *range, BOOL headOnly) {
    YTPMRFetchResult *result = [[YTPMRFetchResult alloc] init];
    result.expectedLength = -1;

    NSURLSession *session = ytp_mr_session();
    if (!session) {
        result.status = 502;
        result.error = @"代理未启用，转发不可用";
        return result;
    }

    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSData *body = nil;
    __block NSURLResponse *response = nil;
    __block NSError *error = nil;

    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:url
                                cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData
                            timeoutInterval:30.0];
    request.HTTPMethod = headOnly ? @"HEAD" : @"GET";
    // 上游压缩会让 Content-Length / Range 语义全部对不上，明确要原样字节。
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    [request setValue:@"*/*" forHTTPHeaderField:@"Accept"];
    if (range.length) [request setValue:range forHTTPHeaderField:@"Range"];

    NSURLSessionDataTask *task = [session dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            body = data;
            response = resp;
            error = err;
            dispatch_semaphore_signal(semaphore);
        }];
    [task resume];

    if (dispatch_semaphore_wait(semaphore,
            dispatch_time(DISPATCH_TIME_NOW, kYTPMRSemaphoreTimeout)) != 0) {
        [task cancel];
        result.status = 504;
        result.error = @"上游请求超时";
        return result;
    }
    if (error) {
        result.status = 502;
        result.error = [NSString stringWithFormat:@"%@ (code=%ld)",
                        error.localizedDescription ?: @"请求失败", (long)error.code];
        return result;
    }

    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]]
        ? (NSHTTPURLResponse *)response : nil;
    result.status       = http ? http.statusCode : 200;
    result.contentType  = ytp_mr_header(http, @"Content-Type");
    result.contentRange = ytp_mr_header(http, @"Content-Range");
    result.body         = body ?: [NSData data];

    long long declared = [ytp_mr_header(http, @"Content-Length") longLongValue];
    if (declared > 0) result.expectedLength = declared;

    // 上游忽略 Range、开始回整个文件时，直接把整个文件读进堆就是内存杀。
    if (result.body.length > kYTPMRMaxBodyBytes) {
        NSUInteger oversize = result.body.length;
        result.status = 502;
        result.body = [NSData data];
        result.error = [NSString stringWithFormat:@"响应体 %lu B 超过上限 %lu B（上游忽略了 Range）",
                        (unsigned long)oversize, (unsigned long)kYTPMRMaxBodyBytes];
    }
    return result;
}

#pragma mark - Range

/// "bytes=100-199" -> start/end；"bytes=-500" -> 末尾 500 字节。
static BOOL ytp_mr_parse_range(NSString *header, long long *start, long long *end) {
    if (!header.length) return NO;
    NSRange eq = [header rangeOfString:@"="];
    if (eq.location == NSNotFound) return NO;
    NSString *spec = [[header substringFromIndex:eq.location + 1]
        stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSArray *parts = [spec componentsSeparatedByString:@"-"];
    if (parts.count != 2) return NO;
    NSString *a = [parts[0] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSString *b = [parts[1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (!a.length) {
        if (!b.length) return NO;
        *start = -[b longLongValue];
        *end = -1;
        return YES;
    }
    *start = [a longLongValue];
    *end = b.length ? [b longLongValue] : -1;
    return YES;
}

/// 上游回了 200 带整个文件：自己切出请求的那一段，
/// 既满足播放器的 Range 语义，也把内存压在切片大小上。
static NSData *ytp_mr_apply_range(NSData *body, NSString *rangeHeader,
                                  NSInteger *statusIO, NSString **contentRangeOut) {
    long long start = 0, end = -1;
    if (!ytp_mr_parse_range(rangeHeader, &start, &end)) return body;
    long long length = (long long)body.length;
    if (start < 0) {                        // 末尾 N 字节
        long long want = -start;
        if (want <= 0 || want > length) want = length;
        start = length - want;
        end = length - 1;
    }
    if (end < 0 || end >= length) end = length - 1;
    if (start >= length || start < 0) {
        *statusIO = 416;
        return [NSData data];
    }
    NSRange slice = NSMakeRange((NSUInteger)start, (NSUInteger)(end - start + 1));
    *statusIO = 206;
    if (contentRangeOut) {
        *contentRangeOut = [NSString stringWithFormat:@"bytes %lld-%lld/%lld",
                            start, end, length];
    }
    return [body subdataWithRange:slice];
}

#pragma mark - 清单改写

static NSString *ytp_mr_wrap_relative(NSString *rawValue, NSURL *base) {
    if (!rawValue.length) return nil;
    NSString *value = [rawValue stringByTrimmingCharactersInSet:
                       [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!value.length || [value hasPrefix:@"#"]) return nil;
    NSString *lower = value.lowercaseString;
    // DRM 密钥（skd:）与内联数据没法代理，原样留着，
    // 让播放器去报一个诚实的失败，而不是我们编一个假的。
    if ([lower hasPrefix:@"skd:"] || [lower hasPrefix:@"data:"] ||
        [lower hasPrefix:@"file:"]) return nil;
    NSURL *absolute = [NSURL URLWithString:value relativeToURL:base].absoluteURL;
    if (!absolute) return nil;
    NSURL *wrapped = YTPMediaRelayWrapURL(absolute);
    return wrapped.absoluteString;
}

/// 改一行里的每个 URI="..."（EXT-X-KEY / EXT-X-MAP / EXT-X-MEDIA 等）。
static NSString *ytp_mr_rewrite_tag_uris(NSString *line, NSURL *base) {
    if ([line rangeOfString:@"URI=\""].location == NSNotFound) return line;
    NSMutableString *work = [line mutableCopy];
    NSUInteger cursor = 0;
    for (int guard = 0; guard < 32; guard++) {
        if (cursor >= work.length) break;
        NSRange search = NSMakeRange(cursor, work.length - cursor);
        NSRange found = [work rangeOfString:@"URI=\"" options:0 range:search];
        if (found.location == NSNotFound) break;
        NSUInteger valueStart = found.location + found.length;
        if (valueStart >= work.length) break;
        NSRange close = [work rangeOfString:@"\"" options:0
                                      range:NSMakeRange(valueStart, work.length - valueStart)];
        if (close.location == NSNotFound) break;
        NSString *value = [work substringWithRange:NSMakeRange(valueStart, close.location - valueStart)];
        NSString *wrapped = ytp_mr_wrap_relative(value, base);
        if (!wrapped) {
            cursor = close.location + 1;
            continue;
        }
        [work replaceCharactersInRange:NSMakeRange(valueStart, close.location - valueStart)
                            withString:wrapped];
        cursor = valueStart + wrapped.length + 1;
    }
    return work;
}

static NSString *ytp_mr_rewrite_playlist(NSString *text, NSURL *base) {
    NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
    NSMutableString *out = [NSMutableString stringWithCapacity:text.length + 2048];
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *raw = lines[i];
        NSString *trimmed = [raw stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!trimmed.length) {
            [out appendString:raw];
        } else if ([trimmed hasPrefix:@"#"]) {
            [out appendString:ytp_mr_rewrite_tag_uris(raw, base)];
        } else {
            NSString *wrapped = ytp_mr_wrap_relative(trimmed, base);
            [out appendString:(wrapped ?: raw)];
        }
        if (i + 1 < lines.count) [out appendString:@"\n"];
    }
    return out;
}

#pragma mark - 请求处理

static NSURL *ytp_mr_origin_from_target(NSString *target) {
    if (![target hasPrefix:@"/v/"]) return nil;
    NSString *token = [target substringFromIndex:3];
    NSRange q = [token rangeOfString:@"?"];
    if (q.location != NSNotFound) token = [token substringToIndex:q.location];
    NSString *origin = ytp_mr_b64_decode(token);
    if (!origin.length) return nil;
    NSURL *url = [NSURL URLWithString:origin];
    if (!url) return nil;
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return nil;
    if (!url.host.length) return nil;
    return url;
}

static void ytp_mr_serve_one(int fd, NSString *requestLine,
                             NSDictionary<NSString *, NSString *> *headers) {
    NSArray<NSString *> *parts = [requestLine componentsSeparatedByString:@" "];
    if (parts.count < 2) {
        ytp_mr_send_response(fd, 400, @"text/plain", nil, nil, 0, NO);
        return;
    }
    NSString *method = parts[0].uppercaseString;
    BOOL headOnly = [method isEqualToString:@"HEAD"];
    if (!headOnly && ![method isEqualToString:@"GET"]) {
        ytp_mr_send_response(fd, 405, @"text/plain", nil, nil, 0, NO);
        return;
    }

    NSURL *origin = ytp_mr_origin_from_target(parts[1]);
    if (!origin) {
        ytp_mr_send_response(fd, 400, @"text/plain", nil, nil, 0, NO);
        return;
    }

    __sync_fetch_and_add(&gServeCount, 1);
    NSString *range = headers[@"range"];

    // 清单（m3u8）一定要完整的一份：如果让它跟着 Range 走，上游回 206 时
    // 我们拿到的就是被切过的一段，改写分片地址那一步直接失效，
    // 播放器随后会去直连原始分片 —— 又回到「只有视频不行」。
    // 清单只有几 KB，忽略 Range 的代价可以忽略。
    NSString *pathLower = origin.path.lowercaseString;
    BOOL looksLikePlaylist = [pathLower hasSuffix:@".m3u8"] || [pathLower hasSuffix:@".m3u"];
    if (looksLikePlaylist) range = nil;

    int budget = __sync_fetch_and_sub(&gServeLogLeft, 1);
    if (budget > 0) {
        YTPLogLine("video: 本地服务 %@ %@%@ · %@",
                   method, origin.host ?: @"?", origin.path ?: @"",
                   range.length ? range : @"（无 Range）");
    }

    @autoreleasepool {
        YTPMRFetchResult *result = ytp_mr_fetch(origin, range, headOnly);
        NSString *hostPath = [NSString stringWithFormat:@"%@%@",
                              origin.host ?: @"?", origin.path ?: @""];

        if (result.error) {
            __sync_fetch_and_add(&gFailCount, 1);
            ytp_mr_note_fail([NSString stringWithFormat:@"%@ %@", hostPath, result.error]);
            if (__sync_fetch_and_sub(&gFailLogLeft, 1) > 0) {
                YTPLogLine("video: ⚠️ 取流失败 %@ · %@", hostPath, result.error);
            }
            NSData *text = [result.error dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
            ytp_mr_send_response(fd, result.status ?: 502, @"text/plain", nil, text,
                                 (long long)text.length, headOnly);
            return;
        }

        NSInteger status = result.status;
        NSString *contentType = result.contentType;
        NSString *contentRange = result.contentRange;
        NSData *body = result.body;

        if (status >= 400) {
            __sync_fetch_and_add(&gFailCount, 1);
            ytp_mr_note_fail([NSString stringWithFormat:@"%@ HTTP %ld", hostPath, (long)status]);
            if (__sync_fetch_and_sub(&gFailLogLeft, 1) > 0) {
                YTPLogLine("video: ⚠️ 上游返回 %@ · HTTP %ld", hostPath, (long)status);
            }
            ytp_mr_send_response(fd, status, contentType, nil, body, -1, headOnly);
            return;
        }

        NSString *path = origin.path.lowercaseString;
        BOOL playlist = (contentType &&
            [contentType rangeOfString:@"mpegurl" options:NSCaseInsensitiveSearch].location != NSNotFound)
            || [path hasSuffix:@".m3u8"] || [path hasSuffix:@".m3u"];

        if (playlist && status == 200 && !headOnly) {
            NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
            if (text.length) {
                NSString *rewritten = ytp_mr_rewrite_playlist(text, origin);
                NSData *data = [rewritten dataUsingEncoding:NSUTF8StringEncoding];
                if (data.length) body = data;
                contentType = @"application/vnd.apple.mpegurl";
                __sync_fetch_and_add(&gPlaylistCount, 1);
                YTPLogLine("video: 清单已改写 %@ · %lu B",
                           hostPath, (unsigned long)body.length);
            }
        } else if (range.length && status == 200) {
            // 上游忽略了 Range，自己切。
            body = ytp_mr_apply_range(body, range, &status, &contentRange);
        }

        if (contentRange.length && status != 206) contentRange = nil;

        __sync_fetch_and_add(&gOKCount, 1);
        if (__sync_fetch_and_sub(&gOKLogLeft, 1) > 0) {
            YTPLogLine("video: 转发 %@ · HTTP %ld · %lu B",
                       hostPath, (long)status, (unsigned long)body.length);
        }

        ytp_mr_send_response(fd, status, contentType, contentRange, body,
                             headOnly ? result.expectedLength : -1, headOnly);
    }
}

#pragma mark - 连接与监听

static void *ytp_mr_client_thread(void *argument) {
    int fd = (int)(intptr_t)argument;
    char *buffer = NULL;

    // ObjC 异常逃出 pthread 会直接终止进程（不会 unwind）。
    // 这条线程要碰 Foundation，所以整体包在 @try 里：坏了只丢一次播放。
    @autoreleasepool {
        @try {
            struct timeval timeout = { 30, 0 };
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
            int one = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
            // 播放器 seek / 切码率时会直接断掉正在取的分片连接，
            // 我们这边还在 send —— 没有这个选项，SIGPIPE 会把整个 App 打死
            // （用户看到的就是「播一会儿闪退」）。用 SO_NOSIGPIPE 而不是
            // signal(SIGPIPE, SIG_IGN)：后者会改掉宿主 App 的进程级行为。
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

            buffer = malloc(kYTPMRMaxHeader + 1);
            if (buffer) {
                size_t used = 0;
                BOOL complete = NO;
                while (used < kYTPMRMaxHeader) {
                    ssize_t n = recv(fd, buffer + used, kYTPMRMaxHeader - used, 0);
                    if (n <= 0) break;
                    used += (size_t)n;
                    buffer[used] = '\0';
                    if (strstr(buffer, "\r\n\r\n")) { complete = YES; break; }
                }
                if (complete) {
                    NSString *head = [[NSString alloc] initWithBytes:buffer length:used
                                                            encoding:NSUTF8StringEncoding];
                    if (!head) head = [[NSString alloc] initWithBytes:buffer length:used
                                                             encoding:NSISOLatin1StringEncoding];
                    NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
                    if (lines.count > 0) {
                        NSMutableDictionary<NSString *, NSString *> *headers =
                            [NSMutableDictionary dictionaryWithCapacity:8];
                        for (NSUInteger i = 1; i < lines.count; i++) {
                            NSString *line = lines[i];
                            if (!line.length) break;
                            NSRange colon = [line rangeOfString:@":"];
                            if (colon.location == NSNotFound) continue;
                            NSString *name = [[line substringToIndex:colon.location] lowercaseString];
                            NSString *value = [[line substringFromIndex:colon.location + 1]
                                stringByTrimmingCharactersInSet:
                                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                            if (name.length) headers[name] = value ?: @"";
                        }
                        ytp_mr_serve_one(fd, lines.firstObject, headers);
                    }
                }
            }
        } @catch (NSException *exception) {
            YTPLogLine("video: 本地服务连异常 %s", exception.reason.UTF8String ?: "?");
        }

        if (buffer) free(buffer);
        shutdown(fd, SHUT_RDWR);
        close(fd);
    }

    // 连接彻底关掉之后才归还名额，这样上限约束的是活着的线程数。
    if (gSlots) dispatch_semaphore_signal(gSlots);
    return NULL;
}

static void *ytp_mr_accept_loop(void *argument) {
    (void)argument;
    @autoreleasepool {
        for (;;) {
            int fd = accept(gListenFD, NULL, NULL);
            if (fd < 0) {
                if (errno == EINTR) continue;
                usleep(50 * 1000);
                continue;
            }
            // 超上限时在这里等，而不是回 503 —— 回 503 会让播放器把
            // 这个分片当成失败；等着只是慢一点，内核 backlog 接得住。
            if (gSlots) dispatch_semaphore_wait(gSlots, DISPATCH_TIME_FOREVER);

            pthread_t thread;
            if (pthread_create(&thread, NULL, ytp_mr_client_thread, (void *)(intptr_t)fd) == 0) {
                pthread_detach(thread);
            } else {
                if (gSlots) dispatch_semaphore_signal(gSlots);
                close(fd);
            }
        }
    }
    return NULL;
}

static BOOL ytp_mr_ensure_started(void) {
    pthread_mutex_lock(&gLock);
    if (gListenFD >= 0) {
        pthread_mutex_unlock(&gLock);
        return YES;
    }

    // 失败冷却：bind 不上的时候不要每条视频都重试一遍。
    int64_t now = (int64_t)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
    if (gNextStartAttemptNs > now) {
        pthread_mutex_unlock(&gLock);
        return NO;
    }

    if (!gSlots) gSlots = dispatch_semaphore_create(kYTPMRMaxClients);

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        gNextStartAttemptNs = now + 5LL * NSEC_PER_SEC;
        pthread_mutex_unlock(&gLock);
        YTPLogLine("video: 本地服务建 socket 失败 errno=%d", errno);
        return NO;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_len = (uint8_t)sizeof(address);
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = 0;                       // 端口交给内核

    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) < 0 ||
        listen(fd, 64) < 0) {
        int saved = errno;
        close(fd);
        gNextStartAttemptNs = now + 5LL * NSEC_PER_SEC;
        pthread_mutex_unlock(&gLock);
        YTPLogLine("video: 本地服务 bind/listen 失败 errno=%d", saved);
        return NO;
    }

    socklen_t length = sizeof(address);
    if (getsockname(fd, (struct sockaddr *)&address, &length) < 0) {
        int saved = errno;
        close(fd);
        gNextStartAttemptNs = now + 5LL * NSEC_PER_SEC;
        pthread_mutex_unlock(&gLock);
        YTPLogLine("video: 本地服务 getsockname 失败 errno=%d", saved);
        return NO;
    }

    gListenFD = fd;
    gPort = ntohs(address.sin_port);

    pthread_t thread;
    if (pthread_create(&thread, NULL, ytp_mr_accept_loop, NULL) != 0) {
        close(fd);
        gListenFD = -1;
        gPort = 0;
        gNextStartAttemptNs = now + 5LL * NSEC_PER_SEC;
        pthread_mutex_unlock(&gLock);
        YTPLogLine("video: 本地服务线程创建失败");
        return NO;
    }
    pthread_detach(thread);
    pthread_mutex_unlock(&gLock);

    YTPLogLine("video: 本地媒体服务已启动 127.0.0.1:%u（字节经带代理的 NSURLSession 转发）",
               (unsigned)gPort);
    return YES;
}

#pragma mark - 改写判定

/// 只改「确实是视频」的地址。
///
/// 早期把进程内所有 http(s) AVURLAsset 都改写，结果 App 里任何检查
/// asset.URL 的代码都拿到意料之外的地址 —— 这是「开了视频开关就闪退」
/// 的直接原因。把爆炸半径收窄到已知媒体 CDN 与媒体后缀，这类闪退就没了。
static BOOL ytp_mr_host_is_media(NSString *host) {
    NSString *h = host.lowercaseString;
    if (!h.length) return NO;
    if ([h isEqualToString:@"video.twimg.com"]) return YES;
    if ([h hasSuffix:@".twimg.com"])          return YES;
    if ([h hasSuffix:@"googlevideo.com"])     return YES;
    if ([h hasSuffix:@"ytimg.com"])           return YES;
    if ([h hasSuffix:@"fbcdn.net"])           return YES;
    if ([h hasSuffix:@"cdninstagram.com"])    return YES;
    if ([h hasSuffix:@"tiktokcdn.com"])       return YES;
    if ([h hasSuffix:@"tiktokcdn-us.com"])    return YES;
    if ([h hasSuffix:@"byteoversea.com"])     return YES;
    if ([h hasSuffix:@"ibytedtos.com"])       return YES;
    if ([h hasSuffix:@"akamaihd.net"])        return YES;
    if ([h hasSuffix:@"ttvnw.net"])           return YES;
    return NO;
}

static BOOL ytp_mr_path_looks_media(NSString *path) {
    NSString *p = path.lowercaseString;
    if (!p.length) return NO;
    static NSArray<NSString *> *exts = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = @[ @".m3u8", @".m3u", @".mpd", @".mp4", @".m4s", @".m4v",
                  @".ts", @".mov", @".webm" ];
    });
    for (NSString *ext in exts) {
        if ([p hasSuffix:ext]) return YES;
    }
    return NO;
}

static BOOL ytp_mr_is_local_url(NSURL *url) {
    if (!url) return NO;
    if (![url.scheme.lowercaseString isEqualToString:@"http"]) return NO;
    NSString *host = url.host.lowercaseString;
    if (![host isEqualToString:@"127.0.0.1"] && ![host isEqualToString:@"localhost"]) return NO;
    return gPort != 0 && url.port.intValue == (int)gPort;
}

/// 视频转发是进程级的决定，每个 asset 都重读一次配置：
/// hook 装上就卸不掉，读旧值会导致用户关掉开关之后还在改写。
static NSURL *ytp_mr_maybe_wrap(NSURL *url, const char *where) {
    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);
    if (!cfg.ready || !cfg.enabled || !cfg.videoRelay || cfg.scope <= YTP_SCOPE_OFF) return nil;
    if (!url) return nil;

    NSString *scheme = url.scheme.lowercaseString;
    if (!([scheme isEqualToString:@"https"] || [scheme isEqualToString:@"http"])) return nil;
    if (ytp_mr_is_local_url(url)) return nil;          // 不要套娃

    BOOL matches = ytp_mr_host_is_media(url.host) || ytp_mr_path_looks_media(url.path);
    if (!matches) return nil;

    NSURL *wrapped = YTPMediaRelayWrapURL(url);
    if (!wrapped) {
        if (__sync_fetch_and_sub(&gRewriteLogLeft, 1) > 0) {
            YTPLogLine("video: ⚠️ 本地服务不可用，%@ 仍走直连", url.host ?: @"?");
        }
        return nil;
    }

    __sync_fetch_and_add(&gRewriteCount, 1);
    if (__sync_fetch_and_sub(&gRewriteLogLeft, 1) > 0) {
        YTPLogLine("video: 改写 %s → 127.0.0.1:%u · %@%@",
                   where, (unsigned)gPort, url.host ?: @"?", url.path ?: @"");
    }
    return wrapped;
}

#pragma mark - AVURLAsset 改写

static IMP gOrigAssetWithURL = NULL;
static IMP gOrigAssetInit    = NULL;

static id ytp_mr_asset_with_url(id self, SEL _cmd, NSURL *URL, NSDictionary *opts) {
    typedef id (*Fn)(id, SEL, NSURL *, NSDictionary *);
    __sync_fetch_and_add(&gHookCount, 1);
    NSURL *wrapped = nil;
    @try {
        wrapped = ytp_mr_maybe_wrap(URL, "+URLAssetWithURL:");
    } @catch (NSException *exception) {
        YTPLogLine("video: 改写异常（+URLAssetWithURL:）%s",
                   exception.reason.UTF8String ?: "?");
    }
    // 任何失败都退回原始地址：绕过代理是 bug，asset 初始化失败是闪退。
    return ((Fn)gOrigAssetWithURL)(self, _cmd, wrapped ?: URL, opts);
}

static id ytp_mr_asset_init(id self, SEL _cmd, NSURL *URL, NSDictionary *opts) {
    typedef id (*Fn)(id, SEL, NSURL *, NSDictionary *);
    __sync_fetch_and_add(&gHookCount, 1);
    NSURL *wrapped = nil;
    @try {
        wrapped = ytp_mr_maybe_wrap(URL, "-initWithURL:");
    } @catch (NSException *exception) {
        YTPLogLine("video: 改写异常（-initWithURL:）%s",
                   exception.reason.UTF8String ?: "?");
    }
    return ((Fn)gOrigAssetInit)(self, _cmd, wrapped ?: URL, opts);
}

/*
 * 为什么不 hook AVPlayerItem / AVPlayer（1.8.2 探针里挂过，现已移除）：
 *
 * 那两个只做观测、对功能没有贡献（改写发生在 asset 创建时），却正好插在
 * 播放器最热的初始化路径上；AVPlayerItem 的那个还要在 init 之后立刻读
 * item.asset，等于每条视频都去碰 App 自己的 AVAsset 子类。Swift 的
 * precondition / fatalError 抛的是 SIGTRAP/SIGILL，@try 抓不到。
 * 隔壁 PerAppProxy 的「开视频就闪退」就是从这套 hook 开始的，去掉即好。
 */

static BOOL ytp_mr_swizzle(Class cls, SEL sel, IMP newImp, IMP *outOrig, BOOL classMethod) {
    if (!cls || !sel) return NO;
    Method m = classMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    IMP orig = method_getImplementation(m);
    if (!orig || orig == newImp) return NO;
    if (outOrig) *outOrig = orig;
    method_setImplementation(m, newImp);
    return YES;
}

static void ytp_mr_install_attempt(int attempt) {
    @autoreleasepool {
        Class urlAsset = NSClassFromString(@"AVURLAsset");
        if (!urlAsset) {
            // 构造函数可能跑在 App 加载 AVFoundation 之前，先手动带进来再重试。
            dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation",
                   RTLD_LAZY | RTLD_GLOBAL);
            urlAsset = NSClassFromString(@"AVURLAsset");
        }
        if (!urlAsset) {
            if (attempt < 8) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    ytp_mr_install_attempt(attempt + 1);
                });
            } else {
                YTPLogLine("video: AVFoundation 未就绪，视频转发未安装");
            }
            return;
        }

        @try {
            BOOL a = ytp_mr_swizzle(urlAsset, @selector(URLAssetWithURL:options:),
                                    (IMP)ytp_mr_asset_with_url, &gOrigAssetWithURL, YES);
            BOOL b = ytp_mr_swizzle(urlAsset, @selector(initWithURL:options:),
                                    (IMP)ytp_mr_asset_init, &gOrigAssetInit, NO);
            YTPLogLine("video: 视频转发已安装（类方法=%d init=%d），命中媒体地址时改写为本地服务",
                       a ? 1 : 0, b ? 1 : 0);
        } @catch (NSException *exception) {
            YTPLogLine("video: 安装失败 %s", exception.reason.UTF8String ?: "?");
        }
    }
}

void YTPMediaRelayInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ytp_mr_install_attempt(0);
    });
}

#pragma mark - 公开接口

int YTPMediaRelayPort(void) { return (int)gPort; }

int YTPMediaRelayHookCount(void)     { return __sync_fetch_and_add(&gHookCount, 0); }
int YTPMediaRelayRewriteCount(void)  { return __sync_fetch_and_add(&gRewriteCount, 0); }
int YTPMediaRelayServeCount(void)    { return __sync_fetch_and_add(&gServeCount, 0); }
int YTPMediaRelayOKCount(void)       { return __sync_fetch_and_add(&gOKCount, 0); }
int YTPMediaRelayFailCount(void)     { return __sync_fetch_and_add(&gFailCount, 0); }
int YTPMediaRelayPlaylistCount(void) { return __sync_fetch_and_add(&gPlaylistCount, 0); }

NSString *YTPMediaRelayLastFail(void) {
    pthread_mutex_lock(&gLastFailLock);
    NSString *text = gLastFail;
    pthread_mutex_unlock(&gLastFailLock);
    return text;
}

NSString *YTPMediaRelayStatusLine(void) {
    if (gPort == 0) {
        return [NSString stringWithFormat:@"未启动 · 改写 %d 次",
                YTPMediaRelayRewriteCount()];
    }
    NSString *line = [NSString stringWithFormat:
        @"127.0.0.1:%u · 改写 %d · 收请求 %d · 成功 %d · 失败 %d",
        (unsigned)gPort, YTPMediaRelayRewriteCount(), YTPMediaRelayServeCount(),
        YTPMediaRelayOKCount(), YTPMediaRelayFailCount()];
    NSString *fail = YTPMediaRelayLastFail();
    if (YTPMediaRelayFailCount() > 0 && fail.length) {
        line = [line stringByAppendingFormat:@"\n最后一次失败：%@", fail];
    }
    return line;
}

NSURL *YTPMediaRelayWrapURL(NSURL *origin) {
    if (!origin) return nil;
    NSString *scheme = origin.scheme.lowercaseString;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return nil;
    NSString *absolute = origin.absoluteString;
    if (!absolute.length) return nil;
    if (!ytp_mr_ensure_started()) return nil;

    NSString *token = ytp_mr_b64_encode(absolute);
    if (!token.length) return nil;

    // 有些 CDN（典型是 googlevideo）的地址自带一两千字符的签名参数，
    // base64 之后会把 HTTP 请求行顶到几 KB。超过这个长度就放弃改写、
    // 退回原地址：宁可这条视频不代理，也不要让播放器拿着一个被中间层
    // 截断的 URL 去请求。
    if (token.length > 3000) {
        if (__sync_fetch_and_sub(&gRewriteLogLeft, 1) > 0) {
            YTPLogLine("video: 地址过长（%lu 字符），跳过改写 %@",
                       (unsigned long)token.length, origin.host ?: @"?");
        }
        return nil;
    }

    NSString *text = [NSString stringWithFormat:@"http://127.0.0.1:%u/v/%@",
                      (unsigned)gPort, token];
    return [NSURL URLWithString:text];
}
