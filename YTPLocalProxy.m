//
//  YTPLocalProxy.m
//  见头文件注释。核心是「socketpair + 后台线程 + 请求头解析 + 双向转发」。
//

#import "YTPLocalProxy.h"

#import "YTPLog.h"
#import "YTPRuntime.h"
#import "YTPTunnel.h"

#include <arpa/inet.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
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

#define YTP_LP_HEAD_MAX   8192      // 首包最多收这么多字节
#define YTP_LP_RELAY_BUF  16384     // 转发缓冲
#define YTP_LP_MAX_ACTIVE 96        // 同时接管的连接上限，超了就直连（别开线程开爆）

// App 一连上就发数据的话，几百毫秒内就能拿到。
// 但 CFNetwork 会「预连接」系统代理：先把 TCP 建好放着，真正发请求可能是几十秒后。
// 所以等首字节给足时间 —— 之前只给 4 秒，超时后就把连接原样放给了本机代理，
// 之后的请求全走 VPN，日志里一条 lp: 都没有，看起来就像「接管没生效」。
#define YTP_LP_FIRST_WAIT 180       // 等 App 发第一字节：最多 3 分钟

#pragma mark - 任务结构

typedef struct {
    int                peer;    // 我们这一端（App 那一端已经 dup2 到它的 fd 上）
    BOOL               tcpPair; // 真的 TCP 回环对，还是退回的 AF_UNIX
    // v1.8.1：这条连接是「我们自己的监听端口收进来的」，不是从 connect
    // 那里替换来的。监听模式没有原始目标可以 fail-open 回退，失败只能关。
    BOOL               fromListener;
    struct sockaddr_in origin;  // App 原本要连的本机代理端口（fail-open 用）
    ytp_hook_config    cfg;
} ytp_lp_job;

#pragma mark - 计数与熔断

static pthread_mutex_t gLpLock       = PTHREAD_MUTEX_INITIALIZER;
static int             gLpActive     = 0;
static int             gLpTotal      = 0;
static int             gLpUnixPair   = 0;   // 退回 AF_UNIX 的次数（正常应为 0）
static int             gLpEmptyClose = 0;   // 连上就关的次数
static int             gLpFailStreak = 0;
static time_t          gLpCoolUntil  = 0;
static int             gLpLogLeft    = 80;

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
    // 逐条连接的明细：只有「完整」档才落盘
    YTPLogDebug("lp: %s", line);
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

static void ytp_lp_finish(void) {
    pthread_mutex_lock(&gLpLock);
    if (gLpActive > 0) gLpActive--;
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

// 把连接的一对 fd 造成「本机 TCP 对」，而不是 socketpair(AF_UNIX)。
//
// 为什么必须用 TCP：1.6.1 的日志里 App 连上 127.0.0.1:1082 之后**同一毫秒就 close，
// 一个字节都没写**。CFNetwork 建链之后立刻会干这几件事，AF_UNIX 全部做不了：
//   · getpeername() 拿到的 sa_family 是 AF_UNIX，sin_port 是空的
//   · setsockopt(TCP_NODELAY / TCP_KEEPALIVE / TCP_CONNECTIONTIMEOUT / TCP_NOTSUP...)
//     一律返回 ENOPROTOOPT
//   · getsockopt(TCP_CONNECTION_INFO) 同样失败
// 任何一步失败它都会把这条连接判为不可用、立刻关掉，看起来就是「接管了但没流量」。
//
// 换成 127.0.0.1 上的真 TCP 对之后，App 手里的这个 fd 和自己 connect 出去的
// socket 在属性上完全一致（只有对端端口是个临时端口，没人会去校验它）。
static int ytp_lp_make_tcp_pair(int fam, int *peerOut) {
    int lfd = socket(fam, SOCK_STREAM, 0);
    if (lfd < 0) return -1;

    struct sockaddr_storage ss;
    memset(&ss, 0, sizeof(ss));
    socklen_t sl;
    if (fam == AF_INET6) {
        struct sockaddr_in6 *a6 = (struct sockaddr_in6 *)&ss;
        a6->sin6_family = AF_INET6;
        a6->sin6_addr   = in6addr_loopback;
        a6->sin6_port   = 0;
        sl = sizeof(*a6);
    } else {
        struct sockaddr_in *a4 = (struct sockaddr_in *)&ss;
        a4->sin_family      = AF_INET;
        a4->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        a4->sin_port        = 0;
        sl = sizeof(*a4);
    }

    if (bind(lfd, (struct sockaddr *)&ss, sl) != 0) { close(lfd); return -1; }
    if (listen(lfd, 8) != 0) { close(lfd); return -1; }

    sl = sizeof(ss);
    if (getsockname(lfd, (struct sockaddr *)&ss, &sl) != 0) { close(lfd); return -1; }

    int cfd = socket(fam, SOCK_STREAM, 0);
    if (cfd < 0) { close(lfd); return -1; }
    ytp_lp_nosigpipe(cfd);
    int one = 1;
    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

    if (connect(cfd, (struct sockaddr *)&ss, sl) != 0) {
        close(cfd); close(lfd);
        return -1;
    }

    int sfd = accept(lfd, NULL, NULL);
    close(lfd);
    if (sfd < 0) { close(cfd); return -1; }

    ytp_lp_nosigpipe(sfd);
    setsockopt(sfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

    *peerOut = sfd;
    return cfd;
}

// 原 fd 的地址族（App 可能用 AF_INET6 双栈 socket 连 IPv4 回环，得照着造）
static int ytp_lp_fd_family(int fd) {
    struct sockaddr_storage ss;
    socklen_t sl = sizeof(ss);
    if (getsockname(fd, (struct sockaddr *)&ss, &sl) == 0 && ss.ss_family == AF_INET6) {
        return AF_INET6;
    }
    return AF_INET;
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

#pragma mark - 带缓冲的读

// 首包可能一次读全，也可能分段到达。用一个带偏移的缓冲统一处理。
typedef struct {
    int     fd;
    char   *buf;
    size_t  len;    // buf 里有效字节数
    size_t  off;    // 已经消费掉多少
} ytp_lp_src;

/// 保证从 off 起至少有 need 字节。0 = 成功，-1 = 对端关闭/出错，-2 = 超时
static int ytp_lp_src_fill(ytp_lp_src *s, size_t need, int timeoutSec) {
    while ((s->len - s->off) < need) {
        if (s->off > 0) {
            memmove(s->buf, s->buf + s->off, s->len - s->off);
            s->len -= s->off;
            s->off  = 0;
        }
        if (s->len >= YTP_LP_HEAD_MAX) return -1;

        struct pollfd pf = { .fd = s->fd, .events = POLLIN, .revents = 0 };
        int pr = poll(&pf, 1, timeoutSec * 1000);
        if (pr < 0 && errno == EINTR) continue;
        if (pr <= 0) return -2;

        ssize_t n = read(s->fd, s->buf + s->len, YTP_LP_HEAD_MAX - s->len);
        if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        if (n <= 0) return -1;
        s->len += (size_t)n;
    }
    return 0;
}

static unsigned char *ytp_lp_src_ptr(ytp_lp_src *s) {
    return (unsigned char *)s->buf + s->off;
}

/// 等第一个字节，读到之后继续收到请求头结束。
/// why：0 = 对端立刻关掉（一个字节都没读到），1 = 读到内容，2 = 首字节超时，3 = 非 HTTP 首字节
static size_t ytp_lp_read_head(int fd, char *buf, size_t cap,
                               int firstTimeoutSec, int restTimeoutSec, int *why) {
    size_t len = 0;
    *why = 0;
    buf[0] = '\0';

    // 1) 等第一个字节（可以等很久，见 YTP_LP_FIRST_WAIT 的注释）
    struct pollfd pf = { .fd = fd, .events = POLLIN, .revents = 0 };
    int pr = poll(&pf, 1, firstTimeoutSec * 1000);
    if (pr < 0 && errno == EINTR) pr = 0;
    if (pr <= 0) { *why = 2; return 0; }

    ssize_t n = read(fd, buf, cap - 1);
    if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) { *why = 2; return 0; }
    if (n <= 0) { *why = 0; return 0; }

    len = (size_t)n;
    buf[len] = '\0';

    // 首字节不是大写字母：SOCKS5 二进制握手 / 其它私有协议
    if (buf[0] < 'A' || buf[0] > 'Z') { *why = 3; return len; }
    if (memmem(buf, len, "\r\n\r\n", 4)) { *why = 1; return len; }

    // 2) 收完整个请求头
    time_t deadline = time(NULL) + restTimeoutSec;
    while (len + 1 < cap) {
        int remain = (int)(deadline - time(NULL));
        if (remain <= 0) break;

        pf.fd = fd; pf.events = POLLIN; pf.revents = 0;
        pr = poll(&pf, 1, remain * 1000);
        if (pr < 0 && errno == EINTR) continue;
        if (pr <= 0) break;

        ssize_t m = read(fd, buf + len, cap - 1 - len);
        if (m < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
        if (m <= 0) break;

        size_t before = len;
        len += (size_t)m;
        buf[len] = '\0';
        size_t from = (before >= 3) ? before - 3 : 0;
        if (memmem(buf + from, len - from, "\r\n\r\n", 4)) break;
    }

    *why = 1;
    return len;
}

#pragma mark - 连上游代理

/// 连上配置里的代理并握手到 host:port。成功返回可用 fd，失败返回 -1（内部已写日志）
static int ytp_lp_open_upstream(const ytp_lp_job *job, const char *host, uint16_t port) {
    struct sockaddr_in paddr;
    if (!ytp_lp_resolve_proxy(&job->cfg, &paddr)) {
        ytp_lp_log("代理地址解析失败 host=%s", job->cfg.host);
        return -1;
    }

    int up = socket(AF_INET, SOCK_STREAM, 0);
    if (up < 0) return -1;
    ytp_lp_nosigpipe(up);

    if (ytp_lp_connect_timed(up, (struct sockaddr *)&paddr, sizeof(paddr), 5) != 0) {
        ytp_lp_log("连代理 %s:%u 失败（%s）",
                   job->cfg.host, (unsigned)job->cfg.port, strerror(errno));
        close(up);
        return -1;
    }

    // 握手必须带超时：代理通了但不回应答时，不带超时就是转发线程永久卡死。
    struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
    setsockopt(up, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(up, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    BOOL ok = YTPHandshakeC(up, job->cfg.type, host, port, job->cfg.user, job->cfg.pass);

    struct timeval none = { 0, 0 };
    setsockopt(up, SOL_SOCKET, SO_RCVTIMEO, &none, sizeof(none));
    setsockopt(up, SOL_SOCKET, SO_SNDTIMEO, &none, sizeof(none));

    if (!ok) {
        ytp_lp_log("%s:%u 握手失败（%s 代理 %s:%u）", host, (unsigned)port,
                   job->cfg.type == YTPProxyTypeHTTP ? "HTTP" : "SOCKS5",
                   job->cfg.host, (unsigned)job->cfg.port);
        close(up);
        return -1;
    }
    return up;
}

#pragma mark - 解析 HTTP 代理请求

/// 返回 YES 表示这是一个「代理请求」，host/port 已填好。
/// *isConnect = YES 表示 CONNECT 隧道（HTTPS 走这条）；
/// 否则是绝对 URI 的普通 HTTP 请求，*rewrite 里是改写后的 origin-form 请求。
static BOOL ytp_lp_parse_http(const char *head, size_t len,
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

static void ytp_lp_relay(int a, int b, const char *label,
                         unsigned long long *a2b, unsigned long long *b2a) {
    char buf[YTP_LP_RELAY_BUF];
    int aAlive = 1, bAlive = 1;
    *a2b = 0;
    *b2a = 0;

    // 「接管了、握手也成功了，但隧道里到底有没有数据」—— 这是判断
    // 「代理生效了」和「隧道是个死管子」唯一靠得住的地方，所以双向首个
    // 字节都打一条；12 秒还没有回包也单独告警，不用再等连接关闭。
    BOOL loggedUp = NO, loggedDown = NO, warned = NO;
    time_t begin = time(NULL);

    while (aAlive || bAlive) {
        struct pollfd pf[2];
        int n = 0, ia = -1, ib = -1;

        if (aAlive) { pf[n].fd = a; pf[n].events = POLLIN; pf[n].revents = 0; ia = n; n++; }
        if (bAlive) { pf[n].fd = b; pf[n].events = POLLIN; pf[n].revents = 0; ib = n; n++; }
        if (n == 0) break;

        int pr = poll(pf, (nfds_t)n, 15000);
        if (pr < 0) { if (errno == EINTR) continue; break; }
        if (pr == 0) {
            time_t now = time(NULL);
            if (!warned && !loggedDown && now - begin >= 12) {
                warned = YES;
                ytp_lp_log("隧道 12 秒没有回包（%s）：App→代理 %llu 字节，代理→App %llu 字节",
                           label, *a2b, *b2a);
            }
            if (now - begin >= 300) break;   // 5 分钟全程没数据，当作死连接
            continue;
        }

        if (ia >= 0 && (pf[ia].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t r = read(a, buf, sizeof(buf));
            if (r > 0) {
                if (ytp_lp_write_all(b, buf, (size_t)r) < 0) break;
                *a2b += (unsigned long long)r;
                if (!loggedUp) {
                    loggedUp = YES;
                    ytp_lp_log("隧道通了：App→代理 首个 %zd 字节（%s）", r, label);
                }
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
                *b2a += (unsigned long long)r;
                if (!loggedDown) {
                    loggedDown = YES;
                    ytp_lp_log("隧道通了：代理→App 首个 %zd 字节（%s）", r, label);
                }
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

#pragma mark - 兜底：原样交给本机代理

/// 把已经读到的字节原样发给本机代理，之后裸转发。
/// 接管失败也绝不能让 App 断网：这条路就是原来那条（走 VPN）的通道。
static void ytp_lp_passthrough(const ytp_lp_job *job, int peer,
                               const char *head, size_t headLen, const char *reason) {
    int direct = socket(AF_INET, SOCK_STREAM, 0);
    if (direct < 0) { close(peer); return; }

    ytp_lp_nosigpipe(direct);
    if (ytp_lp_connect_timed(direct, (struct sockaddr *)&job->origin,
                             sizeof(job->origin), 5) != 0) {
        ytp_lp_log("回落失败：连不上本机代理 %s:%u（%s），关闭连接",
                   inet_ntoa(job->origin.sin_addr),
                   (unsigned)ntohs(job->origin.sin_port), strerror(errno));
        close(direct);
        close(peer);
        return;
    }

    if (headLen > 0 && ytp_lp_write_all(direct, head, headLen) < 0) {
        close(direct);
        close(peer);
        return;
    }

    unsigned long long a2b = 0, b2a = 0;
    ytp_lp_relay(peer, direct, "原样转发", &a2b, &b2a);
    ytp_lp_log("原样转发结束（%s），App→本机 %llu 字节，本机→App %llu 字节",
               reason ? reason : "?", a2b, b2a);
}

#pragma mark - SOCKS5 客户端（App 把本机端口当 SOCKS5 用时）

/// 成功返回已完成握手的上游 fd（并且已经回好应答）；失败返回 -1
static int ytp_lp_socks5_server(const ytp_lp_job *job, int peer,
                                char *head, size_t headLen,
                                char *host, size_t hostCap, uint16_t *port) {
    ytp_lp_src src = { peer, head, headLen, 0 };

    // 问候：05 NMETHODS METHODS...
    if (ytp_lp_src_fill(&src, 2, 5) != 0) return -1;
    unsigned char *p = ytp_lp_src_ptr(&src);
    size_t nm = p[1];
    if (ytp_lp_src_fill(&src, 2 + nm, 5) != 0) return -1;

    static const char kNoAuth[] = { 0x05, 0x00 };
    if (ytp_lp_write_all(peer, kNoAuth, sizeof(kNoAuth)) < 0) return -1;
    src.off += 2 + nm;

    // 请求：05 CMD RSV ATYP DST.ADDR DST.PORT
    if (ytp_lp_src_fill(&src, 4, 5) != 0) return -1;
    p = ytp_lp_src_ptr(&src);
    unsigned char cmd  = p[1];
    unsigned char atyp = p[3];
    src.off += 4;

    char target[256] = {0};
    if (atyp == 0x01) {                     // IPv4
        if (ytp_lp_src_fill(&src, 4, 5) != 0) return -1;
        p = ytp_lp_src_ptr(&src);
        if (!inet_ntop(AF_INET, p, target, sizeof(target))) return -1;
        src.off += 4;
    } else if (atyp == 0x03) {              // 域名
        if (ytp_lp_src_fill(&src, 1, 5) != 0) return -1;
        p = ytp_lp_src_ptr(&src);
        size_t dl = p[0];
        src.off += 1;
        if (dl == 0 || dl >= sizeof(target)) return -1;
        if (ytp_lp_src_fill(&src, dl, 5) != 0) return -1;
        p = ytp_lp_src_ptr(&src);
        memcpy(target, p, dl);
        target[dl] = '\0';
        src.off += dl;
    } else {
        static const char kBad[] = { 0x05, 0x08, 0x00, 0x01, 0,0,0,0, 0,0 };
        ytp_lp_write_all(peer, kBad, sizeof(kBad));
        return -1;
    }

    if (ytp_lp_src_fill(&src, 2, 5) != 0) return -1;
    p = ytp_lp_src_ptr(&src);
    uint16_t tp = (uint16_t)((p[0] << 8) | p[1]);
    src.off += 2;

    if (cmd != 0x01) {                      // 只支持 CONNECT
        static const char kNoCmd[] = { 0x05, 0x07, 0x00, 0x01, 0,0,0,0, 0,0 };
        ytp_lp_write_all(peer, kNoCmd, sizeof(kNoCmd));
        return -1;
    }

    snprintf(host, hostCap, "%s", target);
    *port = tp;

    int up = ytp_lp_open_upstream(job, target, tp);
    if (up < 0) {
        static const char kFail[] = { 0x05, 0x05, 0x00, 0x01, 0,0,0,0, 0,0 };
        ytp_lp_write_all(peer, kFail, sizeof(kFail));
        return -1;
    }

    static const char kOK[] = { 0x05, 0x00, 0x00, 0x01, 0,0,0,0, 0,0 };
    if (ytp_lp_write_all(peer, kOK, sizeof(kOK)) < 0) {
        close(up);
        return -1;
    }
    return up;
}

#pragma mark - 线程主体

static void *ytp_lp_main(void *arg) {
    ytp_lp_job *job = (ytp_lp_job *)arg;
    int peer = job->peer;

    // 本线程内所有 connect / getaddrinfo 都走系统原生实现，
    // 否则自己连代理会被自己的 hook 再拦一次。
    YTPSetBypassHook(YES);

    char   head[YTP_LP_HEAD_MAX];
    int    why = 0;
    size_t headLen = ytp_lp_read_head(peer, head, sizeof(head),
                                      YTP_LP_FIRST_WAIT, 4, &why);

    if (headLen == 0) {
        pthread_mutex_lock(&gLpLock);
        int nth = ++gLpEmptyClose;
        int unixPair = gLpUnixPair;
        pthread_mutex_unlock(&gLpLock);

        if (why == 0) {
            ytp_lp_log("App 连上就关掉了（没发数据，第 %d 次）", nth);
            // 连着几次都这样，说明 App 拿到 fd 之后就判定这条连接不可用，
            // 不是「它不想发」，而是它验了 socket 属性没通过。
            if (nth == 3) {
                ytp_lp_log("lp: 连续 3 次连上就关 → fd 被 App 判死了（pair=%s，退回 unix %d 次）",
                           job->tcpPair ? "tcp" : "unix", unixPair);
            }
            close(peer);
        } else if (job->fromListener) {
            // 监听模式：这是 CFNetwork 预连接留下的空闲连接，直接关掉即可，
            // 没有「原来的目标」可以回退。
            ytp_lp_log("监听：连接空闲 %d 秒后关闭", YTP_LP_FIRST_WAIT);
            close(peer);
        } else {
            ytp_lp_log("等 %d 秒 App 没发任何数据，原样转发", YTP_LP_FIRST_WAIT);
            ytp_lp_passthrough(job, peer, head, 0, "空闲连接");
        }
        ytp_lp_finish();
        free(job);
        return NULL;
    }

    ytp_lp_log("收到 %zu 字节（首行 %.50s）", headLen,
               (head[0] >= 'A' && head[0] <= 'Z') ? head : "(二进制首包)");

    BOOL isSocks = ((unsigned char)head[0] == 0x05);

    // ---- SOCKS5 客户端 ----
    if (isSocks) {
        char     host[256] = {0};
        uint16_t port      = 0;
        int up = ytp_lp_socks5_server(job, peer, head, headLen, host, sizeof(host), &port);
        if (up >= 0) {
            ytp_lp_note(YES);
            ytp_lp_log("接管 SOCKS5 %s:%u → %s:%u", host, (unsigned)port,
                       job->cfg.host, (unsigned)job->cfg.port);
            unsigned long long a2b = 0, b2a = 0;
            char label[300];
            snprintf(label, sizeof(label), "%s:%u", host, (unsigned)port);
            ytp_lp_relay(peer, up, label, &a2b, &b2a);
            ytp_lp_log("SOCKS5 转发结束（%s），App→代理 %llu，代理→App %llu",
                       label, a2b, b2a);
        } else {
            ytp_lp_note(NO);
            ytp_lp_log("SOCKS5 接管失败，原样转发");
            if (job->fromListener) {
                ytp_lp_log("监听：SOCKS5 接管失败，关闭（无回退目标）");
                close(peer);
            } else {
                ytp_lp_passthrough(job, peer, head, headLen, "SOCKS5 失败");
            }
        }
        ytp_lp_finish();
        free(job);
        return NULL;
    }

    // ---- HTTP 代理（绝大多数情况）----
    char    host[256] = {0};
    uint16_t port     = 0;
    char   *rewrite   = NULL;
    size_t  rewriteLen = 0;
    BOOL    isConnect  = NO;
    BOOL    parsed     = NO;

    if (!ytp_lp_cooling()) {
        parsed = ytp_lp_parse_http(head, headLen, host, sizeof(host), &port,
                                   &rewrite, &rewriteLen, &isConnect);
    }

    if (parsed) {
        int up = ytp_lp_open_upstream(job, host, port);
        if (up >= 0) {
            ytp_lp_note(YES);

            if (isConnect) {
                static const char kOK[] =
                    "HTTP/1.1 200 Connection Established\r\n"
                    "Proxy-Agent: IOSAppProxy\r\n\r\n";
                if (ytp_lp_write_all(peer, kOK, sizeof(kOK) - 1) < 0) {
                    close(up); close(peer); free(rewrite);
                    ytp_lp_finish(); free(job);
                    return NULL;
                }
                ytp_lp_log("接管 CONNECT %s:%u → %s:%u", host, (unsigned)port,
                           job->cfg.host, (unsigned)job->cfg.port);
            } else {
                if (rewrite && rewriteLen > 0 && ytp_lp_write_all(up, rewrite, rewriteLen) < 0) {
                    close(up); close(peer); free(rewrite);
                    ytp_lp_finish(); free(job);
                    return NULL;
                }
                ytp_lp_log("接管 HTTP %s:%u → %s:%u", host, (unsigned)port,
                           job->cfg.host, (unsigned)job->cfg.port);
            }

            free(rewrite);
            unsigned long long a2b = 0, b2a = 0;
            char label[300];
            snprintf(label, sizeof(label), "%s:%u", host, (unsigned)port);
            ytp_lp_relay(peer, up, label, &a2b, &b2a);
            ytp_lp_log("转发结束（%s），App→代理 %llu，代理→App %llu",
                       label, a2b, b2a);
            ytp_lp_finish();
            free(job);
            return NULL;
        }
        ytp_lp_note(NO);
    } else {
        ytp_lp_log("不是 HTTP 代理请求，原样转发");
    }

    free(rewrite);
    if (job->fromListener) {
        ytp_lp_log("监听：%s，关闭（无回退目标）", parsed ? "上游不通" : "不是代理请求");
        close(peer);
        ytp_lp_finish();
        free(job);
        return NULL;
    }
    ytp_lp_passthrough(job, peer, head, headLen, parsed ? "代理不通" : "非代理请求");
    ytp_lp_finish();
    free(job);
    return NULL;
}

#pragma mark - 真实监听（v1.8.1）

//  为什么还要一个监听端口：
//
//  1.8.0 只是把系统代理指向**上游**（192.168.3.9:7890）。CFNetwork 确实来问了
//  （日志里 8 次），但之后发生了什么我们完全看不见 —— connect 命中 0、
//  隧道 0，视频依旧失败。三种可能（没采用 / 采用了但上游转发有问题 /
//  媒体加载根本不在本进程）在日志上长得一模一样。
//
//  指向自己的监听端口就把这三者分开了：
//    · 有连接进来 → CFNetwork 采纳了系统代理，问题在上游转发，我们可修；
//    · 一条都没有 → 这条路径压根不读我们给的系统代理（或媒体加载在
//      mediaplaybackd 里），进程内无解，别再往这个方向投入。
//
//  顺带的好处：所有走系统代理的 CFNetwork 流量都变成「我们主动建连 + 双向转发」，
//  不再依赖 connect 槽位（X 上它命中 0）。

static int             gLpListenFD   = -1;   // -1 = 当前没有可用监听，等自愈线程重建
static int             gLpListenPort = 0;    // 与 gLpListenFD 同生共死
static int             gLpPrefPort   = 0;    // 上次用过的端口：重建时优先绑回同一个
static int64_t         gLpNextTryAt  = 0;    // bind 失败冷却，别每条连接都撞一次
static uint64_t        gLpListenEpoch = 0;   // 监听世代号：重建时让旧 accept 线程的收尾失效
static pthread_mutex_t gLpListenLock = PTHREAD_MUTEX_INITIALIZER;

// accept 线程的参数。带上世代号，避免「旧线程退出时把刚建好的新 socket 关掉」：
// 内核复用 fd 号后，光比较 fd 数值分不出新旧。
typedef struct {
    int      fd;
    uint64_t epoch;
} ytp_lp_listener_arg;

// 哪些 accept 错误该重试。
//
// v2.1.0 之前只要 errno != EINTR 就 break —— 而锁屏 / 唤醒、Wi-Fi 重连、
// 内存告警这些场景内核回的是 ECONNABORTED / EMFILE / ENOBUFS 这类**临时**
// 错误。break 之后 accept 线程永久退出，但 gLpListenPort 还留着、
// 系统代理（CFNetworkCopySystemProxySettings）还指着这个端口，
// 于是之后每条请求都 ECONNREFUSED —— 表现就是「锁屏回来代理全挂，
// 必须重启 App 才能恢复」。
static BOOL ytp_lp_accept_retryable(int e) {
    switch (e) {
        case EINTR:
        case ECONNABORTED:
        case EPROTO:
        case EAGAIN:
#if EWOULDBLOCK != EAGAIN
        case EWOULDBLOCK:
#endif
        case EMFILE:
        case ENFILE:
        case ENOBUFS:
        case ENOMEM:
            return YES;
        default:
            return NO;
    }
}

/// 套接字是否仍在 LISTEN 态。锁屏唤醒后内核偶尔会把它悄悄收掉，
/// 这时 FD 看着是好的、accept 却永远等不到连接，只能靠这个判断。
static BOOL ytp_lp_fd_listening(int fd) {
    int accepting = 0;
    socklen_t sl = sizeof(accepting);
    if (getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &accepting, &sl) != 0) return NO;
    return accepting ? YES : NO;
}

static void *ytp_lp_accept_loop(void *arg) {
    ytp_lp_listener_arg *la = (ytp_lp_listener_arg *)arg;
    int lfd = la->fd;
    uint64_t epoch = la->epoch;
    free(la);

    YTPSetBypassHook(YES);

    useconds_t backoff = 20 * 1000;          // 20ms 起步，最多 200ms，别空转烧 CPU

    for (;;) {
        struct sockaddr_in from;
        socklen_t fl = sizeof(from);
        int cfd = accept(lfd, (struct sockaddr *)&from, &fl);
        if (cfd < 0) {
            int e = errno;
            if (ytp_lp_accept_retryable(e)) {
                // 临时错误：睡一下接着收。但如果套接字已经不在监听态，
                // 重试一万次也没用，直接走下面的收尾逻辑让自愈线程重建。
                if (!ytp_lp_fd_listening(lfd)) break;
                usleep(backoff);
                if (backoff < 200 * 1000) backoff *= 2;
                continue;
            }
            ytp_lp_log("监听：accept 出错（errno=%d），交给自愈线程重建", e);
            break;
        }
        backoff = 20 * 1000;

        pthread_mutex_lock(&gLpLock);
        BOOL tooMany = (gLpActive >= YTP_LP_MAX_ACTIVE);
        if (!tooMany) gLpActive++;
        pthread_mutex_unlock(&gLpLock);
        if (tooMany) {
            ytp_lp_log("监听：并发已满 %d，拒绝新连接", YTP_LP_MAX_ACTIVE);
            close(cfd);
            continue;
        }

        ytp_hook_config cfg;
        YTPHookConfigSnapshot(&cfg);

        ytp_lp_job *job = (ytp_lp_job *)calloc(1, sizeof(ytp_lp_job));
        if (!job) { close(cfd); ytp_lp_finish(); continue; }
        job->peer         = cfd;
        job->tcpPair      = YES;
        job->fromListener = YES;
        job->cfg          = cfg;

        int flags = fcntl(cfd, F_GETFL, 0);
        if (flags >= 0) fcntl(cfd, F_SETFL, flags & ~O_NONBLOCK);
        ytp_lp_nosigpipe(cfd);

        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        pthread_t th;
        int rc = pthread_create(&th, &attr, ytp_lp_main, job);
        pthread_attr_destroy(&attr);

        if (rc != 0) {
            close(cfd);
            free(job);
            ytp_lp_finish();
            continue;
        }

        pthread_mutex_lock(&gLpLock);
        gLpTotal++;
        pthread_mutex_unlock(&gLpLock);
    }

    // 收尾：标记「待重建」，然后由**自己**关掉这个 fd。
    // 谁 open 谁 close —— 自愈线程绝不碰别人的 fd，
    // 否则 fd 号被内核复用后会误关一条正在传数据的连接。
    // 世代号不匹配说明已经有新监听接管了，别动全局状态，也别 close
    // （这个 fd 号可能已经被新监听复用，close 掉就是关新的）。
    pthread_mutex_lock(&gLpListenLock);
    BOOL stale = (gLpListenEpoch != epoch);
    if (!stale && gLpListenFD == lfd) {
        gLpListenFD   = -1;
        gLpListenPort = 0;
    }
    pthread_mutex_unlock(&gLpListenLock);
    if (!stale) close(lfd);
    return NULL;
}

// 持 gLpListenLock 调用。优先绑回上次的端口：
// CFNetwork / 系统代理可能已经缓存了 127.0.0.1:<port>，换端口等于让缓存全失效。
static int ytp_lp_open_listener_locked(void) {
    int candidates[2];
    int nCand = 0;
    if (gLpPrefPort > 0) candidates[nCand++] = gLpPrefPort;
    candidates[nCand++] = 0;                 // 兜底：让内核挑一个

    int lfd = -1, port = 0;
    int lastErrno = 0;

    for (int i = 0; i < nCand; i++) {
        int s = socket(AF_INET, SOCK_STREAM, 0);
        if (s < 0) { lastErrno = errno; continue; }

        int one = 1;
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

        struct sockaddr_in sa;
        memset(&sa, 0, sizeof(sa));
        sa.sin_family      = AF_INET;
        sa.sin_port        = htons((uint16_t)candidates[i]);
        sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

        if (bind(s, (struct sockaddr *)&sa, sizeof(sa)) != 0 || listen(s, 64) != 0) {
            lastErrno = errno;
            close(s);
            continue;
        }

        struct sockaddr_in got;
        socklen_t gl = sizeof(got);
        if (getsockname(s, (struct sockaddr *)&got, &gl) != 0) {
            lastErrno = errno;
            close(s);
            continue;
        }

        lfd  = s;
        port = (int)ntohs(got.sin_port);
        break;
    }

    if (lfd < 0) {
        gLpNextTryAt = (int64_t)time(NULL) + 3;
        ytp_lp_log("监听：绑定 127.0.0.1 失败（errno=%d），3 秒后重试", lastErrno);
        return 0;
    }

    // 每次建监听都换一个世代号。强制重建时旧 accept 线程会被 shutdown 踢醒，
    // 它醒来后若发现世代号变了，就只退出、不碰全局状态、不 close fd。
    uint64_t epoch = ++gLpListenEpoch;
    ytp_lp_listener_arg *la = (ytp_lp_listener_arg *)calloc(1, sizeof(*la));
    if (!la) {
        close(lfd);
        gLpNextTryAt = (int64_t)time(NULL) + 3;
        return 0;
    }
    la->fd = lfd;
    la->epoch = epoch;

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    int rc = pthread_create(&th, &attr, ytp_lp_accept_loop, la);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        free(la);
        close(lfd);
        gLpNextTryAt = (int64_t)time(NULL) + 3;
        ytp_lp_log("监听：accept 线程起不来（rc=%d），3 秒后重试", rc);
        return 0;
    }

    gLpListenFD   = lfd;
    gLpListenPort = port;
    gLpPrefPort   = port;
    gLpNextTryAt  = 0;
    YTPLogDebug("lp: 监听已启动 127.0.0.1:%d（系统代理将指向本端口，视频流量由此接管）", port);
    return port;
}

int YTPLocalProxyEnsureListener(void) {
    pthread_mutex_lock(&gLpListenLock);
    if (gLpListenFD >= 0) {
        int p = gLpListenPort;
        pthread_mutex_unlock(&gLpListenLock);
        return p;
    }

    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);
    if (!cfg.ready || !cfg.enabled || cfg.scope <= YTP_SCOPE_OFF) {
        pthread_mutex_unlock(&gLpListenLock);
        return 0;
    }
    if (gLpNextTryAt > (int64_t)time(NULL)) {
        pthread_mutex_unlock(&gLpListenLock);
        return 0;
    }

    int p = ytp_lp_open_listener_locked();
    pthread_mutex_unlock(&gLpListenLock);
    return p;
}

int YTPLocalProxyHeal(void) {
    pthread_mutex_lock(&gLpListenLock);

    if (gLpListenFD >= 0) {
        if (ytp_lp_fd_listening(gLpListenFD)) {
            int p = gLpListenPort;
            pthread_mutex_unlock(&gLpListenLock);
            return p;
        }
        // 套接字还在，但已经不在监听态：shutdown 把阻塞在 accept 上的线程
        // 踢醒，让它自己 close 并把状态标记成「待重建」。
        int port = gLpListenPort;
        int fd   = gLpListenFD;
        pthread_mutex_unlock(&gLpListenLock);

        YTPLogLine("监听：127.0.0.1:%d 已失效，正在重建（锁屏/唤醒后常见）", port);
        shutdown(fd, SHUT_RDWR);
        usleep(50 * 1000);                    // 等 accept 线程收尾，否则同端口绑不上
        return YTPLocalProxyEnsureListener();
    }

    pthread_mutex_unlock(&gLpListenLock);
    return YTPLocalProxyEnsureListener();
}

int YTPLocalProxyRebuild(void) {
    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);
    if (!cfg.ready || !cfg.enabled || cfg.scope <= YTP_SCOPE_OFF) return 0;

    // 全程持锁：看护线程每 6 秒也会查 gLpListenFD < 0 就抢建，
    // 中间放锁会让它先建一个随机端口，旧端口就丢了。
    pthread_mutex_lock(&gLpListenLock);

    // 摘掉旧监听，并推进世代号。旧 accept 线程醒来后发现世代号变了，
    // 就只安静退出 —— 不 close fd、不动全局状态。
    // fd 由本函数接手关闭，避免「旧线程 close 掉的正好是内核复用给新 socket 的号」。
    int oldfd   = gLpListenFD;
    int oldport = gLpListenPort;
    gLpListenFD    = -1;
    gLpListenPort  = 0;
    gLpListenEpoch++;                         // 作废旧线程

    if (oldfd >= 0) {
        shutdown(oldfd, SHUT_RDWR);           // 唤醒阻塞在 accept 的旧线程
        close(oldfd);                         // 旧 socket 归本函数关
    }

    gLpNextTryAt = 0;                         // 强制重建不受冷却限制
    int port = ytp_lp_open_listener_locked(); // 优先绑回 gLpPrefPort = oldport
    pthread_mutex_unlock(&gLpListenLock);

    YTPLogDebug("lp: 唤醒后监听已重建 %d → %d", oldport, port);
    return port;
}

// 看护线程：每 6 秒看一眼，只有「没有监听」时才真的做事（一次判断，零系统调用）。
// 有了它，accept 线程无论因为什么原因退出，端口最多 6 秒后自己回来，
// 不用再让用户重启 App。
void YTPLocalProxyWatchStart(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_queue_t q = dispatch_queue_create("com.ytproxy.listen.watch",
                                                   DISPATCH_QUEUE_SERIAL);
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, 6ull * NSEC_PER_SEC),
                                  6ull * NSEC_PER_SEC,
                                  2ull * NSEC_PER_SEC);
        dispatch_source_set_event_handler(timer, ^{
            ytp_hook_config cfg;
            YTPHookConfigSnapshot(&cfg);
            if (!cfg.ready || !cfg.enabled || cfg.scope <= YTP_SCOPE_OFF) return;

            pthread_mutex_lock(&gLpListenLock);
            BOOL need = (gLpListenFD < 0);
            pthread_mutex_unlock(&gLpListenLock);
            if (!need) return;

            int p = YTPLocalProxyEnsureListener();
            if (p > 0) {
                YTPLogLine("监听：已自动重建 127.0.0.1:%d（系统代理层恢复）", p);
            }
        });
        dispatch_resume(timer);
        // 故意不持有 timer：dispatch_resume 之后由 GCD 持有，进程活着它就一直转。
    });
}

int YTPLocalProxyListenerPort(void) {
    pthread_mutex_lock(&gLpListenLock);
    int p = gLpListenPort;
    pthread_mutex_unlock(&gLpListenLock);
    return p;
}

#pragma mark - 接管入口

int YTPLocalProxyTakeover(int fd, const struct sockaddr *addr, const ytp_hook_config *cfg) {
    if (fd < 0 || !addr || !cfg) return -1;
    if (!cfg->ready || !cfg->enabled || cfg->scope <= YTP_SCOPE_OFF) return -1;
    if (addr->sa_family != AF_INET) return -1;

    pthread_mutex_lock(&gLpLock);
    BOOL tooMany = (gLpActive >= YTP_LP_MAX_ACTIVE);
    if (!tooMany) gLpActive++;
    pthread_mutex_unlock(&gLpLock);
    if (tooMany) return -1;

    int flags = fcntl(fd, F_GETFL, 0);

    // 优先造真 TCP 对；万一本机回环不可用（极端情况）才退回 AF_UNIX，
    // 退回的版本 CFNetwork 大概率还是不认，但总比直接失败强。
    int peer = -1;
    int appEnd = ytp_lp_make_tcp_pair(ytp_lp_fd_family(fd), &peer);
    BOOL   tcpPair = (appEnd >= 0);
    if (!tcpPair) {
        int sp[2] = { -1, -1 };
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, sp) != 0) {
            ytp_lp_finish();
            return -1;
        }
        appEnd = sp[0];
        peer   = sp[1];
    }

    // fd 号保持不变：App 那边的 poll / kqueue / dispatch_source 全部照旧
    if (dup2(appEnd, fd) < 0) {
        close(appEnd); close(peer);
        ytp_lp_finish();
        return -1;
    }
    close(appEnd);

    // 原来 fd 上的 O_NONBLOCK 得继承过来，否则 App 的读会阻塞在这条连接上
    if (flags >= 0) fcntl(fd, F_SETFL, flags);
    ytp_lp_nosigpipe(fd);
    ytp_lp_nosigpipe(peer);

    ytp_lp_job *job = (ytp_lp_job *)calloc(1, sizeof(ytp_lp_job));
    if (!job) {
        close(peer);
        ytp_lp_finish();
        return -1;
    }
    job->peer = peer;
    job->tcpPair = tcpPair;
    memcpy(&job->origin, addr, sizeof(struct sockaddr_in));
    job->cfg = *cfg;

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    int rc = pthread_create(&th, &attr, ytp_lp_main, job);
    pthread_attr_destroy(&attr);

    if (rc != 0) {
        close(peer);
        free(job);
        ytp_lp_finish();
        return -1;
    }

    pthread_mutex_lock(&gLpLock);
    gLpTotal++;
    if (!tcpPair) gLpUnixPair++;
    pthread_mutex_unlock(&gLpLock);

    return 0;
}
