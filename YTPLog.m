//
//  YTPLog.m
//

#import "YTPLog.h"

#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static FILE *gLogFile = NULL;
static char  gLogPath[PATH_MAX] = {0};
static pthread_mutex_t gLogLock = PTHREAD_MUTEX_INITIALIZER;

void YTPLogOpen(void) {
    pthread_mutex_lock(&gLogLock);
    if (!gLogFile) {
        char path[PATH_MAX] = {0};

        const char *home = getenv("HOME");
        if (home && home[0]) {
            snprintf(path, sizeof(path), "%s/Library/Caches/ytproxy.log", home);
        } else {
            snprintf(path, sizeof(path), "/tmp/ytproxy.log");
        }

        FILE *fp = fopen(path, "w");
        if (!fp) {
            snprintf(path, sizeof(path), "/tmp/ytproxy.log");
            fp = fopen(path, "w");
        }
        if (fp) {
            gLogFile = fp;
            strncpy(gLogPath, path, sizeof(gLogPath) - 1);
        }
    }
    pthread_mutex_unlock(&gLogLock);
}

void YTPLogLine(const char *format, ...) {
    char body[900] = {0};

    va_list ap;
    va_start(ap, format);
    vsnprintf(body, sizeof(body), format, ap);
    va_end(ap);

    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmBuf;
    localtime_r(&tv.tv_sec, &tmBuf);
    char stamp[32] = {0};
    strftime(stamp, sizeof(stamp), "%H:%M:%S", &tmBuf);

    if (!gLogFile) YTPLogOpen();

    pthread_mutex_lock(&gLogLock);
    if (gLogFile) {
        fprintf(gLogFile, "[%s.%03d] %s\n", stamp, (int)(tv.tv_usec / 1000), body);
        fflush(gLogFile);
    }
    pthread_mutex_unlock(&gLogLock);

    // Console.app 也能看到；中文用 %@ 才不会乱码
    NSLog(@"[YTProxy] %@", [NSString stringWithUTF8String:body] ?: @"");
}

NSString *YTPLogFilePath(void) {
    if (gLogPath[0] == '\0') return nil;
    return [NSString stringWithUTF8String:gLogPath];
}

NSString *YTPLogTail(NSUInteger maxBytes) {
    NSString *path = YTPLogFilePath();
    if (!path) return @"（日志尚未建立）";

    NSData *data = [NSData dataWithContentsOfFile:path];
    if (data.length == 0) return @"（日志为空）";

    if (maxBytes > 0 && data.length > maxBytes) {
        data = [data subdataWithRange:NSMakeRange(data.length - maxBytes, maxBytes)];
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return text ?: @"（日志编码异常）";
}
