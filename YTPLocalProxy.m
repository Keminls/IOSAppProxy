//
//  YTPLocalProxy.m
//  见头文件注释。核心是「socketpair + 后台线程 + 请求头解析 + 双向转发」。
//

#import "YTPLocalProxy.h"

#import "YTPLog.h"
#import "YTPRuntime.h"
#import "YTPTunnel.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define YTP_LP_HEAD_MAX   8192      // 请求头最多收这么多字节
#define YTP_LP_RELAY_BUF  16384     // 转发缓冲
#define YTP_LP_MAX_ACTIVE 96        // 同时接管的连接上限，超了就直连（别开线程开爆）

#pragma mark - 计数与熔断

static pthread_mutex_t gLpLock       = PTHREAD_MUTEX_INITIALIZER;
static int             gLpActive     = 0;
static int             gLpTotal      = 0;
static int             gLpFailStreak = 0;
static time_t          gLpCoolUntil  = 0;
static int             gLpLogLeft    = 40;

int YTPLocalProxyActiveCount(void) {
    pthread_mutex_lock(&gLpLock);
    int v = gLpActive;
    pthread_mutex_unlock(&gLpLock);
    return v;
}

int YTPLocalProxyTotalCount(void) {
    pthread_mutex_lock(&gLpLock);
    int v = gLpTotal;
    pthread_mutex_unlock(&gLpLock);
    return v;
}

static void ytp_lp_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static void ytp_lp_log(const char *fmt, ...) {
    pthread_mutex_lock(&gLpLock);
    BOOL allow = (gLpLogLeft > 0);
    if (allow) gLpLogLeft--;
    pthread_mutex_unlock(&gLpLock);
    if (!allow) return;

    char line[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(line, sizeof(line), fmt, ap);
    va_end(ap);
    YTPLogLine("lp: %s", line);
}

/// 连续 4 次失败 → 60 秒内直接 fail-open，不再每条连接都等满 5 秒
static BOOL ytp_lp_cooling(void) {
    pthread_mutex_lock(&gLpLock);
    BOOL v = (gLpCoolUntil > time(NULL));
    pthread_mutex_unlock(&gLpLock);
    return v;
}

static void ytp_lp_note(BOOL success) {
    pthread_mutex_lock(&gLpLock);
    if (success) {
        gLpFailStreak = 0;
        gLpCoolUntil  = 0;
    } else if (++gLpFailStreak >= 4) {
        gLpFailStreak = 0;
        gLpCoolUntil  = time(NULL) + 60;
    }
    pthread_mutex_unlock(&gLpLock);
}

#pragma mark - 小工具

BOOL YTPIsLoopbackAddr(const struct sockaddr *addr) {
    if (!addr) return NO;
    if (addr->sa_family == AF_INET) {
        uint32_t a = ntohl(((const struct sockaddr_in *)addr)->sin_addr.s_addr);
        return ((a >> 24) == 127);
    }
    if (addr->sa_family == AF_INET6) {
        const struct in6_addr *a6 = &((const struct sockaddr_in6 *)addr)->sin6_addr;
        return IN6_IS_ADDR_LOOPBACK(a6);
    }
    return NO;
}

static void ytp_lp_nosigpipe(int fd) {
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
}

static int ytp_lp_connect_timed(int fd, const struct sockaddr *sa, socklen_t sl, int timeoutSec) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    int rc = connect(fd, sa, sl);
    if (rc != 0 && errno != EINPROGRESS) {
        int e = errno;
        if (flags >= 0) fcntl(fd, F_SETFL, flags);
        errno = e;
        return -1;
    }
    if (rc != 0) {
        struct pollfd pf = { .fd = fd, .events = POLLOUT, .revents = 0 };
        int pr = poll(&pf, 1, timeoutSec * 1000);
        if (pr <= 0) {
            if (flags >= 0) fcntl(fd, F_SETFL, flags);
            errno = ETIMEDOUT;
            return -1;
        }
        int soErr = 0;
        socklen_t soLen = sizeof(soErr);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0) {
            if (flags >= 0) fcntl(fd, F_SETFL, flags);
            errno = soErr ? soErr : ECONNREFUSED;
            return -1;
        }
    }
    if (flags >= 0) fcntl(fd, F_SETFL, flags);
    return 0;
}

static int ytp_lp_write_all(int fd, const void *buf, size_t len) {
    const char *p = (const char *)buf;
    size_t left = len;
    while (left > 0) {
        ssize_t n = send(fd, p, left, MSG_NOSIGNAL);
        if (n > 0) { p += n; left -= (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pf = { .fd = fd, .events = POLLOUT, .revents = 0 };
            if (poll(&pf, 1, 10000) <= 0) return -1;
            continue;
        }
        return -1;
    }
    return 0;
}

/// 代理地址（配置里可能是域名）
static BOOL ytp_lp_resolve_proxy(const ytp_hook_config *cfg, struct sockaddr_in *out) {
    memset(out, 0, sizeof(*out));
    out->sin_family = AF_INET;
    out->sin_port   = htons(cfg->port);
    if (!cfg->host[0]) return NO;
    if (inet_pton(AF_INET, cfg->host, &out->sin_addr) == 1) return YES;

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family   = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *res = NULL;
    if (getaddrinfo(cfg->host, NULL, &hints, &res) != 0 || !res) return NO;
    out->sin_addr = ((struct sockaddr_in *)res->ai_addr)->sin_addr;
    freeaddrinfo(res);
    return YES;
}

#pragma mark - 读请求头

/// 读到请求头结束（\r\n\r\n）或明显不是 HTTP（首字节不是大写字母）或超时。
/// 返回读到的字节数，0 表示对端直接关了 / 没数据。
static size_t ytp_lp_read_head(int fd, char *buf, size_t cap, int timeoutSec) {
    size_t len = 0;
    time_t deadline = time(NULL) + timeoutSec;
    buf[0] = '\0';

    while (len + 1 < cap) {
        int remain = (int)(deadline - time(NULL));
        if (remain <= 0) break;

        struct pollfd pf = { .fd = fd, .events = POLLIN, .revents = 0 };
        int pr = poll(&pf, 1, remain * 1000);
        if (pr < 0 && errno == EINTR) continue;
        if (pr <= 0) break;

        ssize_t n = read(fd, buf + len, cap - 1 - len);
        if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        if (n <= 0) break;

        size_t before = len;
        len += (size_t)n;
        buf[len] = '\0';

        // 首字节都不是大写字母：SOCKS5 二进制握手 / 其它私有协议，别等了
        if (before == 0 && (buf[0] < 'A' || buf[0] > 'Z')) break;

        size_t from = (before >= 3) ? before - 3 : 0;
        if (memmem(buf + from, len - from, "\r\n\r\n", 4) != NULL) break;
    }
    return len;
}

#pragma mark - 解析请求头

/// 返回 YES 表示这是一个「代理请求」，host/port 已填好。
/// *isConnect = YES 表示 CONNECT 隧道（HTTPS 走这条）；
/// 否则是绝对 URI 的普通 HTTP 请求，*rewrite 里是改写后的 origin-form 请求。
static BOOL ytp_lp_parse(const char *head, size_t len,
                         char *host, size_t hostCap, uint16_t *port,
                         char **rewrite, size_t *rewriteLen,
                         BOOL *isConnect) {
    *rewrite    = NULL;
    *rewriteLen = 0;
    *isConnect  = NO;

    const char *eol = memmem(head, len, "\r\n", 2);
    if (!eol) return NO;

    const char *sp1 = memchr(head, ' ', (size_t)(eol - head));
    if (!sp1) return NO;
    size_t methodLen = (size_t)(sp1 - head);
    if (methodLen == 0 || methodLen > 16) return NO;

    const char *uri = sp1 + 1;
    const char *sp2 = memchr(uri, ' ', (size_t)(eol - uri));
    if (!sp2) return NO;
    size_t uriLen = (size_t)(sp2 - uri);

    char authority[300];
    authority[0] = '\0';

    if (methodLen == 7 && strncasecmp(head, "CONNECT", 7) == 0) {
        if (uriLen == 0 || uriLen >= sizeof(authority)) return NO;
        memcpy(authority, uri, uriLen);
        authority[uriLen] = '\0';
        *isConnect = YES;
    } else if (uriLen > 7 && strncasecmp(uri, "http://", 7) == 0) {
        const char *a    = uri + 7;
        const char *aEnd = memchr(a, '/', uriLen - 7);
        if (!aEnd) aEnd = uri + uriLen;
        size_t aLen = (size_t)(aEnd - a);
        if (aLen == 0 || aLen >= sizeof(authority)) return NO;
        memcpy(authority, a, aLen);
        authority[aLen] = '\0';

        size_t pathLen = (size_t)((uri + uriLen) - aEnd);
        char *out = (char *)malloc(len + 64);
        if (!out) return NO;

        int n = snprintf(out, len + 64, "%.*s %.*s HTTP/1.1\r\n",
                         (int)methodLen, head,
                         (int)(pathLen ? pathLen : 1), pathLen ? aEnd : "/");

        const char *p   = eol + 2;
        const char *end = head + len;
        while (p < end && n > 0) {
            const char *le = memmem(p, (size_t)(end - p), "\r\n", 2);
            if (!le) break;
            size_t ll = (size_t)(le - p);
            BOOL skip = NO;
            if (ll == 0) skip = NO;                              // 结尾空行，保留
            if (ll >= 17 && strncasecmp(p, "Proxy-Connection:", 17) == 0)    skip = YES;
            if (ll >= 20 && strncasecmp(p, "Proxy-Authorization:", 20) == 0) skip = YES;
            if (!skip && (size_t)n + ll + 2 < len + 64) {
                memcpy(out + n, p, ll);      n += (int)ll;
                memcpy(out + n, "\r\n", 2);  n += 2;
            }
            p = le + 2;
        }
        *rewrite    = out;
        *rewriteLen = (size_t)n;
    } else {
        return NO;
    }

    if (authority[0] == '[') return NO;      // IPv6 字面量，先不接管
    char *colon = strrchr(authority, ':');
    if (!colon) return NO;
    *colon = '\0';

    int p = atoi(colon + 1);
    if (p <= 0 || p > 65535) return NO;
    if (authority[0] == '\0' || strlen(authority) >= hostCap) return NO;

    snprintf(host, hostCap, "%s", authority);
    *port = (uint16_t)p;
    return YES;
}

#pragma mark - 双向转发

static void ytp_lp_relay(int a, int b) {
    char buf[YTP_LP_RELAY_BUF];
    int aAlive = 1, bAlive = 1;

    while (aAlive || bAlive) {
        struct pollfd pf[2];
        int n = 0, ia = -1, ib = -1;

        if (aAlive) { pf[n].fd = a; pf[n].events = POLLIN; pf[n].revents = 0; ia = n; n++; }
        if (bAlive) { pf[n].fd = b; pf[n].events = POLLIN; pf[n].revents = 0; ib = n; n++; }
        if (n == 0) break;

        int pr = poll(pf, (nfds_t)n, 300000);
        if (pr < 0) { if (errno == EINTR) continue; break; }
        if (pr == 0) break;                  // 5 分钟一点数据都没有，当作死连接

        if (ia >= 0 && (pf[ia].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t r = read(a, buf, sizeof(buf));
            if (r > 0) {
                if (ytp_lp_write_all(b, buf, (size_t)r) < 0) break;
            } else if (r == 0) {
                aAlive = 0;
                shutdown(b, SHUT_WR);
            } else if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
                aAlive = 0;
                shutdown(b, SHUT_WR);
            }
        }

        if (ib >= 0 && (pf[ib].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t r = read(b, buf, sizeof(buf));
            if (r > 0) {
                if (ytp_lp_write_all(a, buf, (size_t)r) < 0) break;
            } else if (r == 0) {
                bAlive = 0;
                shutdown(a, SHUT_WR);
            } else if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
                bAlive = 0;
                shutdown(a, SHUT_WR);
            }
        }
    }

    close(a);
    close(b);
}

#pragma mark - 任务

typedef struct {
    int               peer;     // socketpair 里我们这一端
    struct sockaddr_in origin;  // App 原本要连的本机代理端口（fail-open 用）
    ytp_hook_config   cfg;
} ytp_lp_job;

/// 把已经读到的字节原样发给本机代理，之后裸转发。
/// 这就是「接管失败也不能让 App 上不了网」的兜底。
static void ytp_lp_passthrough(ytp_lp_job *job, int peer, const char *head, size_t headLen) {
    int direct = socket(AF_INET, SOCK_STREAM, 0);
    if (direct < 0) { close(peer); return; }

    ytp_lp_nosigpipe(direct);
    if (ytp_lp_connect_timed(direct, (struct sockaddr *)&job->origin,
                             sizeof(job->origin), 5) != 0) {
        ytp_lp_log("回落失败：连不上本机代理 %s（%s）",
                   inet_ntoa(job->origin.sin_addr), strerror(errno));
        close(direct);
        close(peer);
        return;
    }
    if (headLen > 0) ytp_lp_write_all(direct, head, headLen);
    ytp_lp_relay(peer, direct);
}

static void ytp_lp_finish(void) {
    pthread_mutex_lock(&gLpLock);
    if (gLpActive > 0) gLpActive--;
    pthread_mutex_unlock(&gLpLock);
}

static void *ytp_lp_main(void *arg) {
    ytp_lp_job *job = (ytp_lp_job *)arg;
    int peer = job->peer;

    // 本线程内所有 connect / getaddrinfo 都走系统原生实现，
    // 否则自己连代理会被自己的 hook 再拦一次。
    YTPSetBypassHook(YES);

    char head[YTP_LP_HEAD_MAX];
    size_t headLen = ytp_lp_read_head(peer, head, sizeof(head), 4);

    char     host[256] = {0};
    uint16_t port      = 0;
    char    *rewrite   = NULL;
    size_t   rewriteLen = 0;
    BOOL     isConnect  = NO;

    BOOL parsed = NO;
    if (headLen > 0 && !ytp_lp_cooling()) {
        parsed = ytp_lp_parse(head, headLen, host, sizeof(host), &port,
                              &rewrite, &rewriteLen, &isConnect);
    }

    if (parsed) {
        struct sockaddr_in paddr;
        int up = -1;
        BOOL ok = NO;

        if (ytp_lp_resolve_proxy(&job->cfg, &paddr)) {
            up = socket(AF_INET, SOCK_STREAM, 0);
            if (up >= 0) {
                ytp_lp_nosigpipe(up);
                if (ytp_lp_connect_timed(up, (struct sockaddr *)&paddr,
                                         sizeof(paddr), 5) == 0) {
                    // 握手必须带超时：代理通了但不回 SOCKS5 应答时，
                    // 不带超时就是整个转发线程卡死，App 那边无限等待。
                    struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
                    setsockopt(up, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                    setsockopt(up, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

                    ok = YTPHandshakeC(up, job->cfg.type, host, port,
                                       job->cfg.user, job->cfg.pass);

                    struct timeval none = { 0, 0 };
                    setsockopt(up, SOL_SOCKET, SO_RCVTIMEO, &none, sizeof(none));
                    setsockopt(up, SOL_SOCKET, SO_SNDTIMEO, &none, sizeof(none));

                    if (!ok) ytp_lp_log("%s:%u 握手失败（%s 代理 %s:%u）",
                                       host, (unsigned)port,
                                       job->cfg.type == YTPProxyTypeHTTP ? "HTTP" : "SOCKS5",
                                       job->cfg.host, (unsigned)job->cfg.port);
                } else {
                    ytp_lp_log("连代理 %s:%u 失败（%s）",
                               job->cfg.host, (unsigned)job->cfg.port, strerror(errno));
                }
            }
        } else {
            ytp_lp_log("代理地址解析失败 host=%s", job->cfg.host);
        }

        if (ok) {
            ytp_lp_note(YES);

            if (isConnect) {
                static const char kOK[] =
                    "HTTP/1.1 200 Connection Established\r\n"
                    "Proxy-Agent: IOSAppProxy\r\n\r\n";
                if (ytp_lp_write_all(peer, kOK, sizeof(kOK) - 1) < 0) {
                    close(up); close(peer); free(rewrite); ytp_lp_finish(); free(job);
                    return NULL;
                }
                ytp_lp_log("接管 CONNECT %s:%u → %s:%u", host, (unsigned)port,
                           job->cfg.host, (unsigned)job->cfg.port);
            } else {
                if (rewrite && rewriteLen > 0 && ytp_lp_write_all(up, rewrite, rewriteLen) < 0) {
                    close(up); close(peer); free(rewrite); ytp_lp_finish(); free(job);
                    return NULL;
                }
                ytp_lp_log("接管 HTTP %s:%u → %s:%u", host, (unsigned)port,
                           job->cfg.host, (unsigned)job->cfg.port);
            }

            free(rewrite);
            ytp_lp_relay(peer, up);
            ytp_lp_finish();
            free(job);
            return NULL;
        }

        // 走到这里说明代理这条路不通：把连接还给本机代理
        if (up >= 0) close(up);
        ytp_lp_note(NO);
    }

    free(rewrite);
    // 没读到任何字节（比如 App 只是开着连接不发话）也照样接通，
    // 不能直接 close —— 那等于凭空给 App 一个 EOF。
    if (headLen == 0) {
        ytp_lp_passthrough(job, peer, head, 0);
    } else {
        if (!parsed) ytp_lp_log("不是代理请求（首行 %.40s），原样转发",
                               head[0] >= 'A' && head[0] <= 'Z' ? head : "(二进制)");
        ytp_lp_passthrough(job, peer, head, headLen);
    }

    ytp_lp_finish();
    free(job);
    return NULL;
}

#pragma mark - 接管入口

int YTPLocalProxyTakeover(int fd, const struct sockaddr *addr, const ytp_hook_config *cfg) {
    if (fd < 0 || !addr || !cfg) return -1;
    if (!cfg->ready || !cfg->enabled || cfg->scope <= YTP_SCOPE_OFF) return -1;

    pthread_mutex_lock(&gLpLock);
    BOOL tooMany = (gLpActive >= YTP_LP_MAX_ACTIVE);
    if (!tooMany) gLpActive++;
    pthread_mutex_unlock(&gLpLock);
    if (tooMany) return -1;

    int flags = fcntl(fd, F_GETFL, 0);

    int sp[2] = { -1, -1 };
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sp) != 0) {
        ytp_lp_finish();
        return -1;
    }

    // fd 号保持不变：App 那边的 poll / kqueue / dispatch_source 全部照旧
    if (dup2(sp[0], fd) < 0) {
        close(sp[0]); close(sp[1]);
        ytp_lp_finish();
        return -1;
    }
    close(sp[0]);

    // 原来 fd 上的 O_NONBLOCK 得继承过来，否则 App 的读会阻塞在管道上
    if (flags >= 0) fcntl(fd, F_SETFL, flags);
    ytp_lp_nosigpipe(fd);
    ytp_lp_nosigpipe(sp[1]);

    ytp_lp_job *job = (ytp_lp_job *)calloc(1, sizeof(ytp_lp_job));
    if (!job) {
        close(sp[1]);
        ytp_lp_finish();
        return -1;
    }
    job->peer = sp[1];
    memcpy(&job->origin, addr, sizeof(struct sockaddr_in));
    job->cfg = *cfg;

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    int rc = pthread_create(&th, &attr, ytp_lp_main, job);
    pthread_attr_destroy(&attr);

    if (rc != 0) {
        close(sp[1]);
        free(job);
        ytp_lp_finish();
        return -1;
    }

    pthread_mutex_lock(&gLpLock);
    gLpTotal++;
    pthread_mutex_unlock(&gLpLock);

    return 0;
}
