//
//  YTPLog.m
//

#import "YTPLog.h"

#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define YTP_LOG_NAME "IOSAppProxy.log"
#define YTP_BUF_SIZE (64 * 1024)

static FILE           *gLogFile = NULL;
static char            gLogPath[PATH_MAX] = {0};
static char            gAttempts[2048] = {0};
static char            gBuf[YTP_BUF_SIZE] = {0};
static size_t          gBufLen = 0;
static pthread_mutex_t gLogLock = PTHREAD_MUTEX_INITIALIZER;

// 默认「基本」：ctor 里在读到配置之前就可能落几行日志，那时等级还是这个值。
// 如果默认「无」，这几十毫秒里的崩溃就永久没有记录可查了。
static volatile int gLevel = YTPLogLevelBasic;

#pragma mark - UTF-8 边界

// vsnprintf 是按字节截断的，长中文行恰好被切断时会把一个多字节字符劈成两半。
// 写盘前只保留完整的 UTF-8 前缀：宁可少几个字，也不能让读日志的那一侧
// 因为半个字符把整段判成「编码异常」。
static size_t ytp_utf8_prefix_len(const char *s, size_t len) {
    size_t i = 0;
    while (i < len) {
        unsigned char c = (unsigned char)s[i];
        size_t need;
        if (c < 0x80)                 need = 1;
        else if ((c & 0xE0) == 0xC0)  need = 2;
        else if ((c & 0xF0) == 0xE0)  need = 3;
        else if ((c & 0xF8) == 0xF0)  need = 4;
        else break;                              // 非法的起始字节，到此为止
        if (i + need > len) break;               // 尾部字符不完整

        BOOL complete = YES;
        for (size_t j = 1; j < need; j++) {
            if (((unsigned char)s[i + j] & 0xC0) != 0x80) { complete = NO; break; }
        }
        if (!complete) break;
        i += need;
    }
    return i;
}

#pragma mark - 内存缓冲

// 调用前必须已持有锁
static void ytp_buf_append_locked(const char *line, size_t len) {
    if (!line || len == 0) return;
    if (len >= YTP_BUF_SIZE) {
        line += (len - YTP_BUF_SIZE);
        len   = YTP_BUF_SIZE;
    }
    if (gBufLen + len > YTP_BUF_SIZE) {
        size_t drop = gBufLen + len - YTP_BUF_SIZE;
        memmove(gBuf, gBuf + drop, gBufLen - drop);
        gBufLen -= drop;
    }
    memcpy(gBuf + gBufLen, line, len);
    gBufLen += len;
}

#pragma mark - 目录与路径

static void ytp_mkdir_p(const char *path) {
    if (!path || !path[0]) return;
    char tmp[PATH_MAX];
    snprintf(tmp, sizeof(tmp), "%s", path);
    for (char *p = tmp + 1; *p; p++) {
        if (*p != '/') continue;
        *p = '\0';
        mkdir(tmp, 0755);
        *p = '/';
    }
    mkdir(tmp, 0755);
}

// 调用前必须已持有锁
static void ytp_note_attempt(const char *path, int err) {
    size_t used = strlen(gAttempts);
    if (used + 1 >= sizeof(gAttempts)) return;
    snprintf(gAttempts + used, sizeof(gAttempts) - used, "%s%s(%s)",
             used ? "\n" : "", path, strerror(err));
}

static FILE *ytp_try_path(const char *dir, const char *sub, char *outPath, size_t cap) {
    if (!dir || !dir[0]) return NULL;

    char dp[PATH_MAX] = {0};
    if (sub && sub[0]) {
        snprintf(dp, sizeof(dp), "%s/%s", dir, sub);
    } else {
        snprintf(dp, sizeof(dp), "%s", dir);
    }
    ytp_mkdir_p(dp);

    char fp[PATH_MAX] = {0};
    snprintf(fp, sizeof(fp), "%s/%s", dp, YTP_LOG_NAME);

    errno = 0;
    FILE *f = fopen(fp, "a");
    if (f) {
        // 追加模式：这样 App 闪退后再启动一次，上一次的日志还在。
        // 超过 512KB 才重建，避免无限长。
        fseek(f, 0, SEEK_END);
        long sz = ftell(f);
        if (sz > (512 * 1024)) {
            fclose(f);
            f = fopen(fp, "w");
        }
        if (f) {
            snprintf(outPath, cap, "%s", fp);
            return f;
        }
        ytp_note_attempt(fp, errno ? errno : EIO);
        return NULL;
    }
    ytp_note_attempt(fp, errno ? errno : EACCES);
    return NULL;
}

void YTPLogOpen(void) {
    pthread_mutex_lock(&gLogLock);

    if (!gLogFile) {
        char homeA[PATH_MAX] = {0};
        char homeB[PATH_MAX] = {0};
        char tmpDir[PATH_MAX] = {0};
        char chosen[PATH_MAX] = {0};

        @autoreleasepool {
            NSString *nsHome = NSHomeDirectory();
            if (nsHome.length) snprintf(homeA, sizeof(homeA), "%s", nsHome.UTF8String);

            NSString *nsTmp = NSTemporaryDirectory();
            if (nsTmp.length) snprintf(tmpDir, sizeof(tmpDir), "%s", nsTmp.UTF8String);
        }

        const char *envHome = getenv("HOME");
        if (envHome && envHome[0]) snprintf(homeB, sizeof(homeB), "%s", envHome);

        FILE *f = NULL;

        if (!f && homeA[0]) f = ytp_try_path(homeA, "Library/Caches", chosen, sizeof(chosen));
        if (!f && homeA[0]) f = ytp_try_path(homeA, "Documents",      chosen, sizeof(chosen));
        if (!f && homeA[0]) f = ytp_try_path(homeA, "",               chosen, sizeof(chosen));

        BOOL sameAsA = (homeB[0] && homeA[0] && strcmp(homeA, homeB) == 0);
        if (!f && homeB[0] && !sameAsA) f = ytp_try_path(homeB, "Library/Caches", chosen, sizeof(chosen));
        if (!f && homeB[0] && !sameAsA) f = ytp_try_path(homeB, "Documents",      chosen, sizeof(chosen));
        if (!f && homeB[0] && !sameAsA) f = ytp_try_path(homeB, "",               chosen, sizeof(chosen));

        if (!f && tmpDir[0]) f = ytp_try_path(tmpDir, "", chosen, sizeof(chosen));
        if (!f) f = ytp_try_path("/var/mobile/Library/Caches", "", chosen, sizeof(chosen));
        if (!f) f = ytp_try_path("/tmp", "", chosen, sizeof(chosen));

        if (f) {
            gLogFile = f;
            snprintf(gLogPath, sizeof(gLogPath), "%s", chosen);

            char head[PATH_MAX + 64];
            snprintf(head, sizeof(head), "\n----- 新会话：写入 %s -----\n", gLogPath);
            // 等级=「无」时不写这一行：用户要的是彻底安静，而且清空日志之后
            // 文件里不该又冒出内容来。
            if (gLevel > YTPLogLevelNone) {
                fputs(head, gLogFile);
                ytp_buf_append_locked(head, strlen(head));
            }

            if (gAttempts[0]) {
                char note[sizeof(gAttempts) + 32];
                snprintf(note, sizeof(note), "log: 之前失败的路径\n%s\n", gAttempts);
                fputs(note, gLogFile);
                ytp_buf_append_locked(note, strlen(note));
            }
            fflush(gLogFile);
        } else {
            const char *msg = "log: 一个路径都写不进去，只保留内存缓冲\n";
            ytp_buf_append_locked(msg, strlen(msg));
        }
    }

    pthread_mutex_unlock(&gLogLock);
}

#pragma mark - 写日志

void YTPLogLine(const char *format, ...) {
    if (!format || gLevel <= YTPLogLevelNone) return;

    char body[900] = {0};

    va_list ap;
    va_start(ap, format);
    vsnprintf(body, sizeof(body), format, ap);
    va_end(ap);
    body[ytp_utf8_prefix_len(body, strlen(body))] = '\0';   // 不把半个汉字写进文件

    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmBuf;
    localtime_r(&tv.tv_sec, &tmBuf);
    char stamp[32] = {0};
    strftime(stamp, sizeof(stamp), "%m-%d %H:%M:%S", &tmBuf);

    char line[1024] = {0};
    int n = snprintf(line, sizeof(line), "[%s.%03d] %s\n", stamp, (int)(tv.tv_usec / 1000), body);
    if (n < 0) return;
    size_t len = (size_t)n < sizeof(line) ? (size_t)n : sizeof(line) - 1;

    if (!gLogFile) YTPLogOpen();

    pthread_mutex_lock(&gLogLock);
    if (gLogFile) {
        fwrite(line, 1, len, gLogFile);
        fflush(gLogFile);
    }
    ytp_buf_append_locked(line, len);
    pthread_mutex_unlock(&gLogLock);

    // Console.app 也能看到；中文用 %@ 才不会乱码
    NSLog(@"[IOSAppProxy] %@", [NSString stringWithUTF8String:body] ?: @"");
}

void YTPLogText(NSString *format, ...) {
    if (!format.length || gLevel <= YTPLogLevelNone) return;

    // 这条路径可能在裸 pthread 上被调用（媒体转发线程），
    // 那里没有自动 autoreleasepool，必须自己兜一层。
    @autoreleasepool {
        va_list ap;
        va_start(ap, format);
        NSString *text = [[NSString alloc] initWithFormat:format arguments:ap];
        va_end(ap);

        // 交给 printf 那条通道时格式串必须是常量：
        // 拼好的文本里可能含 %，再当格式串用就是二次解释。
        YTPLogLine("%s", text.UTF8String ?: "");
    }
}

#pragma mark - 等级

void YTPLogSetLevel(YTPLogLevel level) {
    int next = (int)level;
    if (next < YTPLogLevelNone) next = YTPLogLevelNone;
    if (next > YTPLogLevelFull) next = YTPLogLevelFull;
    if (gLevel == next) return;

    gLevel = next;

    // 切到「无」的时候这一行本身也不写 —— 用户要的就是彻底安静。
    if (next > YTPLogLevelNone) {
        YTPLogLine("log: 等级=%s（%s）", YTPLogLevelName(level).UTF8String ?: "?",
                   next == YTPLogLevelFull ? "含请求级明细" : "只有启动骨架与异常");
    }
}

YTPLogLevel YTPLogCurrentLevel(void) {
    return (YTPLogLevel)gLevel;
}

NSString *YTPLogLevelName(YTPLogLevel level) {
    switch (level) {
        case YTPLogLevelNone:  return @"无";
        case YTPLogLevelFull:  return @"完整";
        case YTPLogLevelBasic:
        default:               return @"基本";
    }
}

void YTPLogDebug(const char *format, ...) {
    if (gLevel < YTPLogLevelFull || !format) return;

    char body[900] = {0};
    va_list ap;
    va_start(ap, format);
    vsnprintf(body, sizeof(body), format, ap);
    va_end(ap);
    YTPLogLine("%s", body);
}

void YTPLogDebugText(NSString *format, ...) {
    if (gLevel < YTPLogLevelFull || !format.length) return;

    @autoreleasepool {
        va_list ap;
        va_start(ap, format);
        NSString *text = [[NSString alloc] initWithFormat:format arguments:ap];
        va_end(ap);
        YTPLogDebug("%s", text.UTF8String ?: "");
    }
}

void YTPLogClear(void) {
    // 等级=「无」时日志文件可能这次会话一次都没打开过，gLogPath 还是空的，
    // 直接截断会什么也截不到（老内容还在）。先把路径定下来。
    if (!gLogPath[0]) YTPLogOpen();

    pthread_mutex_lock(&gLogLock);

    if (gLogFile) {
        fclose(gLogFile);
        gLogFile = NULL;
    }
    if (gLogPath[0]) {
        // 用 "w" 截断而不是删文件：删掉之后如果目录权限变了，
        // 下一次打开可能落不到原来那个路径，用户就找不到日志了。
        FILE *f = fopen(gLogPath, "w");
        if (f) {
            const char *head = "\n----- 日志已清空 -----\n";
            fputs(head, f);
            fflush(f);
            gLogFile = f;
        }
    }
    gBufLen = 0;
    memset(gBuf, 0, sizeof(gBuf));

    pthread_mutex_unlock(&gLogLock);

    // 文件不可写时上面什么也没做，内存缓冲也清了，这一行会重新建立 gLogFile。
    YTPLogLine("log: 日志已清空（%s）", gLogPath[0] ? gLogPath : "（文件不可写，只清内存）");
}

#pragma mark - 读取

NSString *YTPLogFilePath(void) {
    pthread_mutex_lock(&gLogLock);
    char path[PATH_MAX] = {0};
    if (gLogPath[0]) snprintf(path, sizeof(path), "%s", gLogPath);
    pthread_mutex_unlock(&gLogLock);

    if (!path[0]) return nil;
    return [NSString stringWithUTF8String:path];
}

NSString *YTPLogPathAttempts(void) {
    pthread_mutex_lock(&gLogLock);
    char copy[sizeof(gAttempts)] = {0};
    snprintf(copy, sizeof(copy), "%s", gAttempts);
    pthread_mutex_unlock(&gLogLock);

    if (!copy[0]) return @"（无写入失败的路径）";
    return [NSString stringWithUTF8String:copy] ?: @"";
}

NSString *YTPLogBufferText(void) {
    pthread_mutex_lock(&gLogLock);
    size_t len = gBufLen;
    char *copy = malloc(len + 1);
    if (copy && len > 0) memcpy(copy, gBuf, len);
    if (copy) copy[len] = '\0';
    pthread_mutex_unlock(&gLogLock);

    if (!copy) return @"";
    NSString *text = [NSString stringWithUTF8String:copy];
    free(copy);
    return text ?: @"";
}

NSString *YTPLogTail(NSUInteger maxBytes) {
    NSString *path = YTPLogFilePath();
    if (path) {
        // 只读尾部：原来 dataWithContentsOfFile 把整个文件（上限 512KB）读进内存
        // 再截取末 64KB，日志页每次打开都白读 8 倍的数据。
        NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
        if (fh) {
            unsigned long long size = [fh seekToEndOfFile];
            if (size > 0) {
                NSUInteger want = (maxBytes > 0 && size > maxBytes)
                    ? (NSUInteger)maxBytes : (NSUInteger)size;

                // 多读 8 字节，再把起点推到第一个换行之后。
                // 直接从 size-64KB 开始切，切点落在汉字中间时 initWithData 会判定
                // 整段编码失败 —— 用户看到的就是「日志编码异常」，过一会追加了
                // 几行、切点挪开了又正常。换行是 ASCII，对齐后必在完整字符边界。
                NSUInteger back = want + 8;
                if ((unsigned long long)back > size) back = (NSUInteger)size;
                [fh seekToFileOffset:(unsigned long long)(size - back)];
                NSData *data = [fh readDataOfLength:back];
                [fh closeFile];

                if (data.length > 0) {
                    const unsigned char *bytes = (const unsigned char *)data.bytes;
                    NSUInteger len = data.length;

                    const unsigned char *nl = memchr(bytes, '\n', len);
                    if (nl) {
                        NSUInteger skip = (NSUInteger)(nl - bytes) + 1;
                        bytes += skip;
                        len   -= skip;
                    } else {
                        // 尾部不足一行：至少丢掉开头残缺的多字节序列。
                        while (len > 0 && (bytes[0] & 0xC0) == 0x80) { bytes++; len--; }
                    }

                    // 结尾停在最后一个换行，避免把写了一半的行算进解码。
                    if (len > 0) {
                        NSUInteger keep = len;
                        while (keep > 0 && bytes[keep - 1] != '\n') keep--;
                        if (keep > 0) len = keep;
                    }

                    if (len > 0) {
                        NSString *text = [[NSString alloc] initWithBytes:bytes
                                                                   length:len
                                                                 encoding:NSUTF8StringEncoding];
                        if (text) return text;
                    }
                    // 极端情况（外部程序写坏了文件）：不拿「编码异常」糊住整页，
                    // 退回内存缓冲，至少能看到本次会话的内容。
                }
            } else {
                [fh closeFile];
            }
        }
    }

    NSString *buffered = YTPLogBufferText();
    if (buffered.length > 0) {
        return [NSString stringWithFormat:@"（日志文件不可用，以下为内存缓冲）\n%@", buffered];
    }
    return @"（日志尚未建立）";
}
