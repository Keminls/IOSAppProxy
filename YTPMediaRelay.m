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

// 定义在「Range」「清单改写」两节，转发代理里要先用到。
static BOOL ytp_mr_parse_range(NSString *header, long long *start, long long *end);
static NSString *ytp_mr_rewrite_playlist(NSString *text, NSURL *base);

#pragma mark - 可调参数

/// 同时服务的客户端连接数。
///
/// 播放一个视频会同时开好几条连接，而每条连接是一个阻塞线程。
/// 8 与上游 NSURLSession 的 per-host 上限对齐；超出的连接在 accept 侧
/// 等信号量（内核 backlog 接住），播放器看到的是「起播慢一点」，
/// 而不是「分片失败」—— 后者会让它直接放弃这个码率。
static const int kYTPMRMaxClients = 8;

/// 请求头上限。AVFoundation 发的头很小。
static const size_t kYTPMRMaxHeader = 16 * 1024;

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
/// 播放列表是最吵的一类（一个视频会反复拉变体清单），预算给小一点、
/// 之后再按 25 条抽样。
static volatile int gRewriteLogLeft  = 6;
static volatile int gServeLogLeft    = 6;
static volatile int gOKLogLeft       = 6;
static volatile int gFailLogLeft     = 20;
static volatile int gPlaylistLogLeft = 3;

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

#pragma mark - 转发参数

/// 播放列表整包上限。m3u8 只有几 KB，给 4 MiB 已经很宽松；
/// 超过它基本可以断定不是清单（或者上游回了错误页），当失败处理。
static const NSUInteger kYTPMRMaxPlaylistBytes = 4 * 1024 * 1024;

/// 一条流「多久没动静」就放弃。播放器 seek / 切码率会直接丢掉连接但
/// 不一定会关 fd，没有这道闸，闲置的流会把 8 个并发名额占死。
static const int64_t kYTPMRIdleCancelNs = 90LL * NSEC_PER_SEC;

static int64_t ytp_mr_now_ns(void) {
    return (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

#pragma mark - 一条流

/*
 * 为什么改成流式：
 *
 * v1.9.0 是「整条响应读进 NSData，再一次性写给播放器」，代价有三个：
 *   1. 必须设 32 MiB 上限，超过就 502 —— 大文件、长视频直接播不了；
 *   2. 首字节要等整段下完才发出，起播一定比直连慢；
 *   3. 8 条并发 × 32 MiB 峰值能把进程顶到 jetsam 边缘。
 *
 * 现在响应头一到就转发给播放器，之后每个数据块原样透传，
 * 内存里只留一个块的大小。唯一还需要整包的是 m3u8 —— 分片地址要改写，
 * 必须拿到完整清单，而清单只有几 KB。
 */

@interface YTPMRStream : NSObject
{
@public
    /// 保护 fd 与写操作。用 ivar 而不是 property：C 函数里要取它的地址
    /// （pthread_mutex_lock(&s->ioLock)），property 表达式取不到地址。
    pthread_mutex_t ioLock;
}
@property (nonatomic, assign) int fd;
@property (nonatomic, copy)   NSString *display;        ///< host+path，日志用
@property (nonatomic, copy)   NSString *range;          ///< 客户端给的 Range
@property (nonatomic, assign) BOOL headOnly;
@property (nonatomic, assign) BOOL playlist;
@property (nonatomic, assign) BOOL headerSent;
@property (nonatomic, assign) BOOL done;
@property (nonatomic, assign) BOOL canceledByUs;        ///< 我们自己 cancel 的，不算失败
@property (nonatomic, assign) NSInteger status;
@property (nonatomic, assign) long long skip;           ///< 上游忽略 Range 时，先丢掉的字节
@property (nonatomic, assign) long long remain;         ///< 还要发多少；-1 不限
@property (nonatomic, assign) long long total;          ///< 上游声明的总长；-1 未知
@property (nonatomic, assign) int64_t lastActivity;
@property (nonatomic, strong) NSMutableData *buffer;    ///< 仅清单 / 错误体
@property (nonatomic, strong) NSURLSessionDataTask *task;
@property (nonatomic, copy)   NSString *contentType;
@property (nonatomic, copy)   NSString *upstreamRange;  ///< 上游 Content-Range
@property (nonatomic, copy)   NSURL *finalURL;          ///< 跟随重定向后的地址
@property (nonatomic, strong) dispatch_semaphore_t doneSem;
@end

@implementation YTPMRStream

- (instancetype)init {
    self = [super init];
    if (self) {
        pthread_mutex_init(&ioLock, NULL);
        _fd = -1;
        _remain = -1;
        _total = -1;
        _status = 200;
    }
    return self;
}

- (void)dealloc {
    pthread_mutex_destroy(&ioLock);
}

@end

static NSMutableDictionary<NSNumber *, YTPMRStream *> *gStreams = nil;
static pthread_mutex_t gStreamLock = PTHREAD_MUTEX_INITIALIZER;

static YTPMRStream *ytp_mr_stream_of(NSURLSessionTask *task) {
    if (!task) return nil;
    pthread_mutex_lock(&gStreamLock);
    YTPMRStream *stream = gStreams[@(task.taskIdentifier)];
    pthread_mutex_unlock(&gStreamLock);
    return stream;
}

static void ytp_mr_stream_detach(YTPMRStream *stream) {
    if (!stream.task) return;
    pthread_mutex_lock(&gStreamLock);
    [gStreams removeObjectForKey:@(stream.task.taskIdentifier)];
    pthread_mutex_unlock(&gStreamLock);
}

/// 所有写都从这里过。连接线程真正 close 之前会先 release（把 fd 置 -1），
/// 迟到的回调看到 -1 就直接放弃，不会写到已经被复用的 fd 上。
static BOOL ytp_mr_stream_send(YTPMRStream *stream, const void *bytes, size_t length) {
    if (!stream || !bytes || length == 0) return YES;
    pthread_mutex_lock(&stream->ioLock);
    BOOL ok = NO;
    if (stream.fd >= 0) ok = ytp_mr_send_all(stream.fd, bytes, length);
    pthread_mutex_unlock(&stream->ioLock);
    return ok;
}

static NSData *ytp_mr_head_data(NSInteger status, NSString *contentType,
                                long long length, NSString *contentRange) {
    NSMutableString *head = [NSMutableString stringWithCapacity:256];
    [head appendFormat:@"HTTP/1.1 %ld %@\r\n", (long)status, ytp_mr_reason(status)];
    [head appendFormat:@"Content-Type: %@\r\n",
        contentType.length ? contentType : @"application/octet-stream"];
    if (length >= 0) [head appendFormat:@"Content-Length: %lld\r\n", length];
    [head appendString:@"Accept-Ranges: bytes\r\n"];
    if (contentRange.length) [head appendFormat:@"Content-Range: %@\r\n", contentRange];
    // 不让 AVFoundation 把我们转发的字节存进它自己的缓存。
    [head appendString:@"Cache-Control: no-store\r\n"];
    [head appendString:@"Connection: close\r\n\r\n"];
    return [head dataUsingEncoding:NSUTF8StringEncoding];
}

/// 交还 fd：置 -1 之后任何迟到的回调都不会再动这个 socket。
/// 真正的 close 留给连接线程（它拿着原始 fd），两边靠 ioLock 串行。
static void ytp_mr_stream_release(YTPMRStream *stream) {
    if (!stream) return;
    pthread_mutex_lock(&stream->ioLock);
    stream.fd = -1;
    pthread_mutex_unlock(&stream->ioLock);
}

#pragma mark - 取流代理

@interface YTPMRFetchDelegate : NSObject <NSURLSessionDataDelegate>
@end

@implementation YTPMRFetchDelegate

- (void)URLSession:(NSURLSession *)session
                      task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                    newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    // CDN 经常把清单一跳再给真身。相对分片地址要按**最终**地址解析，
    // 不然改写出来的分片地址会差一个目录。
    YTPMRStream *stream = ytp_mr_stream_of(task);
    if (stream && request.URL) {
        stream.finalURL = request.URL;
        stream.display = [NSString stringWithFormat:@"%@%@",
                          request.URL.host ?: @"?", request.URL.path ?: @""];
    }
    completionHandler(request);
}

- (void)URLSession:(NSURLSession *)session
              dataTask:(NSURLSessionDataTask *)task
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    YTPMRStream *stream = ytp_mr_stream_of(task);
    if (!stream) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }

    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]]
        ? (NSHTTPURLResponse *)response : nil;
    stream.status      = http ? http.statusCode : 200;
    stream.contentType = ytp_mr_header(http, @"Content-Type");
    stream.upstreamRange = ytp_mr_header(http, @"Content-Range");
    stream.lastActivity  = ytp_mr_now_ns();

    long long declared = [ytp_mr_header(http, @"Content-Length") longLongValue];
    stream.total = declared > 0 ? declared : -1;

    // HEAD 只回头：先把这条路走掉，免得落到下面的「攒整包」分支里
    // 把响应吞掉 —— 播放器等不到头会一直挂着。
    if (stream.headOnly) {
        NSData *head = ytp_mr_head_data(stream.status, stream.contentType,
                                        stream.total, stream.upstreamRange);
        stream.headerSent = ytp_mr_stream_send(stream, head.bytes, head.length);
        stream.canceledByUs = YES;
        [task cancel];
        completionHandler(NSURLSessionResponseCancel);
        return;
    }

    if (!stream.playlist && stream.contentType.length &&
        [stream.contentType rangeOfString:@"mpegurl"
                                  options:NSCaseInsensitiveSearch].location != NSNotFound) {
        stream.playlist = YES;
        stream.range = nil;          // 清单一定要完整的一份，见下方的注释
    }

    // 错误响应：体通常很小（一段 JSON / HTML），攒起来整条回给播放器，
    // 让它拿着真实状态码去报错，而不是我们编一个。
    if (stream.status >= 400) {
        stream.buffer = [NSMutableData data];
        completionHandler(NSURLSessionResponseAllow);
        return;
    }

    if (stream.playlist) {
        stream.buffer = [NSMutableData data];
        completionHandler(NSURLSessionResponseAllow);
        return;
    }

    long long start = 0, end = -1;
    BOOL hasRange = ytp_mr_parse_range(stream.range, &start, &end);
    NSInteger outStatus = stream.status;
    NSString *outRange = (stream.status == 206) ? stream.upstreamRange : nil;
    long long outLength = stream.total;

    if (stream.status == 200 && hasRange) {
        // 上游忽略了 Range，回了整个文件。自己切窗口，否则播放器收到的
        // 字节和它要的那一段对不上，表现为「画面花 / 直接卡住」。
        if (start < 0) {                        // bytes=-N（末尾 N 字节）
            if (stream.total > 0) {
                start = MAX(0LL, stream.total + start);
                end = stream.total - 1;
            } else {
                start = 0;                      // 不知道总长，退化成整份
                end = -1;
            }
        }

        if (stream.total > 0 && start >= stream.total) {
            NSString *overshoot = [NSString stringWithFormat:@"bytes */%lld", stream.total];
            NSData *head = ytp_mr_head_data(416, @"text/plain", 0, overshoot);
            ytp_mr_stream_send(stream, head.bytes, head.length);
            stream.headerSent = YES;
            stream.canceledByUs = YES;
            [task cancel];
            completionHandler(NSURLSessionResponseCancel);
            return;
        }

        stream.skip = start;
        long long want = (end >= 0) ? (end - start + 1) : -1;
        if (want > 0 && stream.total > 0 && start + want > stream.total) {
            want = stream.total - start;
        }
        stream.remain = want;
        outStatus = 206;
        outLength = want;
        if (stream.total > 0 && want > 0) {
            outRange = [NSString stringWithFormat:@"bytes %lld-%lld/%lld",
                        start, start + want - 1, stream.total];
        }
    } else if (stream.status == 206) {
        stream.remain = -1;
    }

    NSData *head = ytp_mr_head_data(outStatus, stream.contentType, outLength, outRange);
    BOOL ok = ytp_mr_stream_send(stream, head.bytes, head.length);
    stream.headerSent = ok;

    if (!ok || stream.headOnly) {
        // HEAD 只要头；写失败也没必要继续拉字节。
        stream.canceledByUs = YES;
        [task cancel];
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)task
    didReceiveData:(NSData *)data {
    YTPMRStream *stream = ytp_mr_stream_of(task);
    if (!stream || stream.done) return;
    stream.lastActivity = ytp_mr_now_ns();

    if (stream.buffer) {
        if (stream.buffer.length + data.length > kYTPMRMaxPlaylistBytes) {
            stream.canceledByUs = YES;
            [task cancel];
            return;
        }
        [stream.buffer appendData:data];
        return;
    }

    NSData *chunk = data;
    if (stream.skip > 0) {
        if ((long long)chunk.length <= stream.skip) {
            stream.skip -= (long long)chunk.length;
            return;
        }
        NSUInteger drop = (NSUInteger)stream.skip;
        chunk = [chunk subdataWithRange:NSMakeRange(drop, chunk.length - drop)];
        stream.skip = 0;
    }
    if (stream.remain >= 0) {
        if ((long long)chunk.length > stream.remain) {
            chunk = [chunk subdataWithRange:NSMakeRange(0, (NSUInteger)stream.remain)];
        }
        stream.remain -= (long long)chunk.length;
    }

    if (!ytp_mr_stream_send(stream, chunk.bytes, chunk.length)) {
        stream.canceledByUs = YES;
        [task cancel];
        return;
    }
    if (stream.remain == 0) {
        // 要的那一段发完了，剩下的字节不用再下。
        stream.canceledByUs = YES;
        [task cancel];
    }
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
    YTPMRStream *stream = ytp_mr_stream_of(task);
    if (!stream || stream.done) return;

    BOOL canceled = stream.canceledByUs ||
                    (error && error.code == NSURLErrorCancelled && !stream.buffer);
    NSString *display = stream.display.length ? stream.display : @"?";

    // 错误体 / 清单：这会儿才攒齐，整条回给播放器。
    if (stream.buffer && !error) {
        NSData *body = stream.buffer;

        if (stream.playlist && stream.status == 200 && !stream.headOnly) {
            NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
            if (text.length) {
                NSURL *base = stream.finalURL;
                NSString *rewritten = ytp_mr_rewrite_playlist(text, base);
                NSData *data = [rewritten dataUsingEncoding:NSUTF8StringEncoding];
                if (data.length) body = data;
                __sync_fetch_and_add(&gPlaylistCount, 1);
                int left = __sync_fetch_and_sub(&gPlaylistLogLeft, 1);
                if (left > 0 || (gPlaylistCount % 25) == 0) {
                    YTPLogDebugText(@"video: 清单已改写 %@ · %lu B",
                               display, (unsigned long)body.length);
                }
            }
        }

        if (stream.status >= 400) {
            __sync_fetch_and_add(&gFailCount, 1);
            ytp_mr_note_fail([NSString stringWithFormat:@"%@ HTTP %ld",
                              display, (long)stream.status]);
            if (__sync_fetch_and_sub(&gFailLogLeft, 1) > 0) {
                YTPLogText(@"video: ⚠️ 上游返回 %@ · HTTP %ld", display, (long)stream.status);
            }
        } else {
            __sync_fetch_and_add(&gOKCount, 1);
        }

        if (!stream.headOnly) {
            NSData *head = ytp_mr_head_data(stream.status, stream.contentType,
                                            (long long)body.length, nil);
            ytp_mr_stream_send(stream, head.bytes, head.length);
            ytp_mr_stream_send(stream, body.bytes, body.length);
        }
    } else if (error && !canceled) {
        __sync_fetch_and_add(&gFailCount, 1);
        NSString *reason = [NSString stringWithFormat:@"%@ (code=%ld)",
                            error.localizedDescription ?: @"请求失败", (long)error.code];
        ytp_mr_note_fail([NSString stringWithFormat:@"%@ %@", display, reason]);
        if (__sync_fetch_and_sub(&gFailLogLeft, 1) > 0) {
            YTPLogText(@"video: ⚠️ 取流失败 %@ · %@", display, reason);
        }
        if (!stream.headerSent && !stream.headOnly) {
            NSData *text = [reason dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
            NSData *head = ytp_mr_head_data(502, @"text/plain",
                                            (long long)text.length, nil);
            ytp_mr_stream_send(stream, head.bytes, head.length);
            ytp_mr_stream_send(stream, text.bytes, text.length);
        }
    } else {
        // 正常收完（或被我们要的窗口截断）
        __sync_fetch_and_add(&gOKCount, 1);
        int left = __sync_fetch_and_sub(&gOKLogLeft, 1);
        if (left > 0) {
            YTPLogDebugText(@"video: 转发 %@ · HTTP %ld · %lld B",
                       display, (long)stream.status,
                       stream.total > 0 ? stream.total : -1LL);
        }
    }

    stream.done = YES;
    if (stream.doneSem) dispatch_semaphore_signal(stream.doneSem);
}

@end

static YTPMRFetchDelegate *gFetchDelegate = nil;
// 队列和 delegate 都必须自己持有：session 的 delegateQueue 是 weak 语义，
// 只放在局部变量里，出了函数就没了。
static NSOperationQueue *gFetchQueue = nil;
static pthread_mutex_t gSessionLock = PTHREAD_MUTEX_INITIALIZER;
static NSURLSession *gSession = nil;
static NSString *gSessionKey = nil;

/// 专门给媒体转发用的 session。
///
/// 关键就在这一句：它的 configuration 带着代理字典，所以转发出去的字节
/// 真的走用户的代理（SOCKS5 / HTTP），而不是从本机直连。
/// 代理参数变了要重建，否则这个 session 会一直用建它时那份字典 ——
/// 和 NSURLSession 的固有行为一致。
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
    config.timeoutIntervalForResource = 3600.0;   // 长视频可以一直挂着
    config.HTTPMaximumConnectionsPerHost = 8;

    if (!gFetchDelegate) gFetchDelegate = [[YTPMRFetchDelegate alloc] init];
    // 必须是并发队列：delegate 回调里会直接往 socket 写，
    // 播放器一时不读就会阻塞在那里。传 nil 拿到的是**串行**队列，
    // 一条流卡住会连带冻住其它所有流（表现是整片卡死）。
    if (!gFetchQueue) {
        gFetchQueue = [[NSOperationQueue alloc] init];
        gFetchQueue.maxConcurrentOperationCount = (NSInteger)kYTPMRMaxClients;
    }
    gSession = [NSURLSession sessionWithConfiguration:config
                                             delegate:gFetchDelegate
                                        delegateQueue:gFetchQueue];
    gSessionKey = [key copy];
    NSURLSession *session = gSession;
    pthread_mutex_unlock(&gSessionLock);

    YTPLogDebugText(@"video: 取流会话已建立（代理 %@）",
               proxy[@"SOCKSProxy"] ?: proxy[@"HTTPSProxy"] ?: @"?");
    return session;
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
    NSString *pathLower = origin.path.lowercaseString;
    BOOL playlistHint = [pathLower hasSuffix:@".m3u8"] || [pathLower hasSuffix:@".m3u"];
    // 清单一定要完整的一份：如果让它跟着 Range 走，上游回 206 时
    // 我们拿到的就是被切过的一段，改写分片地址那一步直接失效，
    // 播放器随后会去直连原始分片 —— 又回到「只有视频不行」。
    if (playlistHint) range = nil;

    if (__sync_fetch_and_sub(&gServeLogLeft, 1) > 0) {
        YTPLogDebugText(@"video: 本地服务 %@ %@%@ · %@",
                   method, origin.host ?: @"?", origin.path ?: @"",
                   range.length ? range : @"（无 Range）");
    }

    NSURLSession *session = ytp_mr_session();
    if (!session) {
        NSData *text = [@"代理未启用，转发不可用" dataUsingEncoding:NSUTF8StringEncoding];
        ytp_mr_send_response(fd, 502, @"text/plain", nil, text, (long long)text.length, headOnly);
        __sync_fetch_and_add(&gFailCount, 1);
        return;
    }

    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:origin
                                cachePolicy:NSURLRequestReloadIgnoringLocalAndRemoteCacheData
                            timeoutInterval:30.0];
    request.HTTPMethod = headOnly ? @"HEAD" : @"GET";
    // 上游压缩会让 Content-Length / Range 语义全部对不上，明确要原样字节。
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    [request setValue:@"*/*" forHTTPHeaderField:@"Accept"];
    if (range.length) [request setValue:range forHTTPHeaderField:@"Range"];

    YTPMRStream *stream = [[YTPMRStream alloc] init];
    stream.fd = fd;
    stream.range = range;
    stream.headOnly = headOnly;
    stream.playlist = playlistHint;
    stream.finalURL = origin;
    stream.display = [NSString stringWithFormat:@"%@%@", origin.host ?: @"?", origin.path ?: @""];
    stream.doneSem = dispatch_semaphore_create(0);
    stream.lastActivity = ytp_mr_now_ns();

    @autoreleasepool {
        stream.task = [session dataTaskWithRequest:request];
        if (!stream.task) {
            NSData *text = [@"看不到响应" dataUsingEncoding:NSUTF8StringEncoding];
            ytp_mr_send_response(fd, 502, @"text/plain", nil, text, (long long)text.length, headOnly);
            __sync_fetch_and_add(&gFailCount, 1);
            return;
        }

        pthread_mutex_lock(&gStreamLock);
        if (!gStreams) gStreams = [NSMutableDictionary dictionaryWithCapacity:8];
        gStreams[@(stream.task.taskIdentifier)] = stream;
        pthread_mutex_unlock(&gStreamLock);

        [stream.task resume];

        // 这条线程本来就是「一个连接一个线程」，在这里等结果不占额外资源；
        // 但必须带闲置闸：取到一半没人再读的流不能把并发名额焊死。
        for (;;) {
            if (dispatch_semaphore_wait(stream.doneSem,
                    dispatch_time(DISPATCH_TIME_NOW, 5LL * NSEC_PER_SEC)) == 0) {
                break;
            }
            if (ytp_mr_now_ns() - stream.lastActivity > kYTPMRIdleCancelNs) {
                stream.canceledByUs = YES;
                [stream.task cancel];
                dispatch_semaphore_wait(stream.doneSem,
                    dispatch_time(DISPATCH_TIME_NOW, 3LL * NSEC_PER_SEC));
                break;
            }
        }
    }

    ytp_mr_stream_release(stream);
    ytp_mr_stream_detach(stream);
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

    pthread_mutex_lock(&gLock);
    int lfd = gListenFD;
    pthread_mutex_unlock(&gLock);

    @autoreleasepool {
        for (;;) {
            int fd = accept(lfd, NULL, NULL);
            if (fd < 0) {
                int e = errno;
                if (e == EINTR) continue;

                // 套接字本身没了（EBADF / ENOTSOCK / EINVAL）：继续对同一个
                // 死 fd 空转只会 20 次/秒白烧 CPU，而且端口永久不可用。
                // 标记待重建，下一次 EnsureStarted 会重新绑定（端口不变）。
                if (e == EBADF || e == ENOTSOCK || e == EINVAL) {
                    pthread_mutex_lock(&gLock);
                    if (gListenFD == lfd) {
                        close(gListenFD);
                        gListenFD = -1;
                    }
                    pthread_mutex_unlock(&gLock);
                    YTPLogLine("video: 本地服务监听失效（errno=%d），下次播放时重建", e);
                    break;
                }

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

    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_len = (uint8_t)sizeof(address);
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    // 重建时优先绑回原来的端口：已经交给 AVPlayer 的 m3u8 / 分片地址里
    // 写死了 127.0.0.1:<老端口>，换端口等于让正在播的流全部 404。
    // 每次尝试都建新 socket —— 同一个 fd 上 bind 失败后不能换端口再绑。
    int fd = -1;
    int lastErrno = 0;
    uint16_t wantPorts[2] = { gPort, 0 };
    int nWant = (gPort > 0) ? 2 : 1;
    for (int i = 0; i < nWant; i++) {
        int s = socket(AF_INET, SOCK_STREAM, 0);
        if (s < 0) { lastErrno = errno; continue; }

        int one = 1;
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        address.sin_port = htons(wantPorts[i]);

        if (bind(s, (struct sockaddr *)&address, sizeof(address)) != 0 ||
            listen(s, 64) != 0) {
            lastErrno = errno;
            close(s);
            continue;
        }
        fd = s;
        break;
    }

    if (fd < 0) {
        gNextStartAttemptNs = now + 5LL * NSEC_PER_SEC;
        pthread_mutex_unlock(&gLock);
        YTPLogLine("video: 本地服务 bind/listen 失败 errno=%d", lastErrno);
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

    YTPLogDebug("video: 本地媒体服务已启动 127.0.0.1:%u（字节经带代理的 NSURLSession 转发）",
               (unsigned)gPort);
    return YES;
}

#pragma mark - 改写判定

/*
 * 判定分四档，从「最不容易误伤」往「最激进」排：
 *
 *   ① 媒体后缀    .m3u8 / .mp4 / .ts …     命中率最高、误伤几乎为零；
 *   ② 已知媒体 CDN twimg / googlevideo …     很多 CDN 的地址根本没有后缀；
 *   ③ 路径线索    /video/ · hls · mime=video…
 *   ④ 全量改写    （配置项，默认关）          给地址完全无特征的 App 兜底。
 *
 * 为什么要门槛：早期把进程内所有 http(s) AVURLAsset 都改写，结果 App 里
 * 任何检查 asset.URL 的代码都拿到意料之外的地址 —— 这是「一开视频转发
 * 就闪退」的直接原因。先把爆炸半径收窄，再让用户按 App 一档一档放开。
 */

/// 媒体后缀。含音频：有的 App 用 AVPlayer 放音频，同样走这条路。
static BOOL ytp_mr_path_looks_media(NSString *path) {
    NSString *p = path.lowercaseString;
    if (!p.length) return NO;
    static NSArray<NSString *> *exts = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exts = @[ // 流 / 容器
                  @".m3u8", @".m3u", @".mpd", @".ism", @".ismv", @".m4f",
                  // 视频
                  @".mp4", @".m4s", @".m4v", @".ts", @".mov", @".webm",
                  @".mkv", @".avi", @".flv", @".f4v", @".3gp", @".mpg", @".mpeg",
                  // 音频
                  @".m4a", @".mp3", @".aac", @".opus", @".ogg", @".flac", @".wav" ];
    });
    for (NSString *ext in exts) {
        if ([p hasSuffix:ext]) return YES;
    }
    return NO;
}

/// 已知的媒体 CDN。都是「地址里可能没有后缀」的那种，靠后缀认不出来。
static BOOL ytp_mr_host_is_media_cdn(NSString *host) {
    NSString *h = host.lowercaseString;
    if (!h.length) return NO;
    static NSArray<NSString *> *suffixes = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        suffixes = @[ @"twimg.com", @"googlevideo.com", @"ytimg.com", @"ggpht.com",
                      @"fbcdn.net", @"cdninstagram.com", @"tiktokcdn.com",
                      @"tiktokcdn-us.com", @"tiktokv.com", @"byteoversea.com",
                      @"ibytedtos.com", @"akamaihd.net", @"ttvnw.net",
                      @"cloudfront.net", @"fastly.net", @"akamaized.net",
                      @"kxcdn.com", @"bcbolthbac9cdn.com", @"cdn.jwplayer.com" ];
    });
    for (NSString *suffix in suffixes) {
        if ([h isEqualToString:suffix] || [h hasSuffix:[@"." stringByAppendingString:suffix]]) {
            return YES;
        }
    }
    return NO;
}

/// 地址里的媒体线索（路径 + 查询串）。用于既没后缀也不在 CDN 名单里的地址。
static BOOL ytp_mr_url_has_media_hint(NSURL *url) {
    NSString *text = [NSString stringWithFormat:@"%@?%@",
                      (url.path ?: @"").lowercaseString,
                      (url.query ?: @"").lowercaseString];
    if (!text.length) return NO;
    static NSArray<NSString *> *hints = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        hints = @[ @"videoplayback", @"/video/", @"/videos/", @"/stream/",
                   @"/hls/", @"/dash/", @"mime=video", @"mime=audio",
                   @"format=m3u8", @"format=mp4", @"playlist.m3u8" ];
    });
    for (NSString *hint in hints) {
        if ([text rangeOfString:hint].location != NSNotFound) return YES;
    }
    return NO;
}

/// 本机 / 局域网地址。这类地址走代理多半到不了（代理在远端），直连才对。
/// 也顺带挡住「127.0.0.1 自己的监听端口」，避免套娃。
static BOOL ytp_mr_is_private_host(NSString *host) {
    NSString *h = host.lowercaseString;
    if (!h.length) return YES;
    if ([h isEqualToString:@"localhost"] || [h isEqualToString:@"::1"] ||
        [h hasSuffix:@".local"] || [h hasSuffix:@".lan"] ||
        [h hasSuffix:@".internal"] || [h hasSuffix:@".home.arpa"]) {
        return YES;
    }
    NSArray<NSString *> *parts = [h componentsSeparatedByString:@"."];
    if (parts.count == 4) {
        int a = parts[0].intValue;
        int b = parts[1].intValue;
        if (a == 127 || a == 10) return YES;
        if (a == 172 && b >= 16 && b <= 31) return YES;
        if (a == 192 && b == 168) return YES;
        if (a == 169 && b == 254) return YES;
        if (a == 0) return YES;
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
    if (ytp_mr_is_private_host(url.host)) return nil;  // 内网直连更合理

    BOOL matches = ytp_mr_path_looks_media(url.path)
                || ytp_mr_host_is_media_cdn(url.host)
                || ytp_mr_url_has_media_hint(url);
    if (!matches && cfg.videoRelayAll) matches = YES;  // 用户显式要求全量
    if (!matches) return nil;

    NSURL *wrapped = YTPMediaRelayWrapURL(url);
    if (!wrapped) {
        if (__sync_fetch_and_sub(&gRewriteLogLeft, 1) > 0) {
            YTPLogText(@"video: ⚠️ 本地服务不可用，%@ 仍走直连", url.host ?: @"?");
        }
        return nil;
    }

    __sync_fetch_and_add(&gRewriteCount, 1);
    if (__sync_fetch_and_sub(&gRewriteLogLeft, 1) > 0) {
        YTPLogDebugText(@"video: 改写 %s → 127.0.0.1:%u · %@%@",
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
            YTPLogDebug("video: 视频转发已安装（类方法=%d init=%d），命中媒体地址时改写为本地服务",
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
            YTPLogDebug("video: 地址过长（%lu 字符），跳过改写 %s",
                       (unsigned long)token.length, origin.host.UTF8String ?: "?");
        }
        return nil;
    }

    NSString *text = [NSString stringWithFormat:@"http://127.0.0.1:%u/v/%@",
                      (unsigned)gPort, token];
    return [NSURL URLWithString:text];
}
