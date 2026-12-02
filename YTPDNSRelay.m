//
//  YTPDNSRelay.m
//
//  ⚠️ 1.7.0：本机 DNS 中继整体停用，UDP 53 一律原样直连。
//
//  1.6.3~1.6.5 的日志里，connect 明明被改写成
//    conn: [2001:4860:4860::8888]:53 udp53 → 本机 DNS 中继
//  但中继端口同时报
//    dns: 本机端口起来 6 秒没收到任何查询
//  包根本没到中继。对已 connect 的 UDP socket，App 再带地址 sendto 会
//  拿到 EISCONN 或直接发到改写后的 peer，DNS 查询既不成功也不超时 ——
//  这就是「啥都打不开」的直接原因。
//
//  参考实现 PerAppProxy 完全不碰 DNS，首页 / 列表照样能开：NSURLSession
//  的域名解析走系统 mDNSResponder（VPN 全局接管下可达），Cronet 的
//  8.8.8.8 自检包通不通都不影响首页 API（那批请求走 127.0.0.1:1082 的
//  CONNECT，域名在请求头里，不需要本地解析）。
//
//  这个中继从上线起就没成功处理过一条查询，只有破坏。下面的 #if 0 保留
//  1.6.x 完整实现作为存档，编译时不产生任何符号。
//

#import "YTPDNSRelay.h"
#import "YTPLog.h"

int YTPDNSRewrite(const struct sockaddr *addr,
                  struct sockaddr_storage *out,
                  socklen_t *outLen) {
    (void)addr; (void)out; (void)outLen;
    return 0;
}

int YTPDNSRelayTotal(void)   { return 0; }
int YTPDNSRelayOkCount(void) { return 0; }

#if 0   // ===== 以下为 1.6.x 存档，不参与编译 =====

//
//  YTPDNSRelay.m
//  见头文件。整体就三件事：本机收 UDP、经代理做 TCP DNS、把应答回给 App。
//

#import "YTPDNSRelay.h"

#import "YTPHookConfig.h"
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
#include <sys/socket.h>
#include <stdint.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define YTP_DNS_BUF      2048     // 单个 DNS 报文上限（EDNS 通常也就 1232）
#define YTP_DNS_MAX_JOBS 16       // 同时处理的查询上限
#define YTP_DNS_PROXY_TO 3        // 经代理查询超时（秒）
#define YTP_DNS_DIRECT_TO 2       // 直连 8.8.8.8 兜底超时（秒）

#pragma mark - 状态

static pthread_mutex_t gDnsLock  = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t  gDnsOnce  = PTHREAD_ONCE_INIT;

static int gDnsPort4 = -1;
static int gDnsPort6 = -1;

static int gDnsActive = 0;
static int gDnsTotal  = 0;
static int gDnsOk     = 0;
static int gDnsLogLeft = 40;

static void ytp_dns_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static void ytp_dns_log(const char *fmt, ...) {
    pthread_mutex_lock(&gDnsLock);
    BOOL allow = (gDnsLogLeft > 0);
    if (allow) gDnsLogLeft--;
    pthread_mutex_unlock(&gDnsLock);
    if (!allow) return;

    va_list ap;
    va_start(ap, fmt);
    char line[512];
    vsnprintf(line, sizeof(line), fmt, ap);
    va_end(ap);

    YTPLogLine("dns: %s", line);
}

int YTPDNSRelayTotal(void) {
    pthread_mutex_lock(&gDnsLock);
    int v = gDnsTotal;
    pthread_mutex_unlock(&gDnsLock);
    return v;
}

int YTPDNSRelayOkCount(void) {
    pthread_mutex_lock(&gDnsLock);
    int v = gDnsOk;
    pthread_mutex_unlock(&gDnsLock);
    return v;
}

#pragma mark - 私有小工具

static void ytp_dns_nosigpipe(int fd) {
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
}

static int ytp_dns_connect_timed(int fd, const struct sockaddr *sa, socklen_t sl, int timeoutSec) {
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
        if (poll(&pf, 1, timeoutSec * 1000) <= 0) {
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

static int ytp_dns_write_all(int fd, const void *buf, size_t len) {
    const char *p = (const char *)buf;
    size_t left = len;
    while (left > 0) {
        ssize_t n = send(fd, p, left, MSG_NOSIGNAL);
        if (n > 0) { p += n; left -= (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pf = { .fd = fd, .events = POLLOUT, .revents = 0 };
            if (poll(&pf, 1, 3000) <= 0) return -1;
            continue;
        }
        return -1;
    }
    return 0;
}

static int ytp_dns_read_all(int fd, void *buf, size_t len) {
    char *p = (char *)buf;
    size_t got = 0;
    while (got < len) {
        ssize_t n = read(fd, p + got, len - got);
        if (n > 0) { got += (size_t)n; continue; }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pf = { .fd = fd, .events = POLLIN, .revents = 0 };
            if (poll(&pf, 1, 3000) <= 0) return -1;
            continue;
        }
        return -1;
    }
    return 0;
}

static BOOL ytp_dns_resolve4(const char *host, struct sockaddr_in *out) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family   = AF_INET;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *res = NULL;
    if (getaddrinfo(host, NULL, &hints, &res) != 0 || !res) return NO;
    *out = *(struct sockaddr_in *)res->ai_addr;
    freeaddrinfo(res);
    return YES;
}

#pragma mark - 两条腿：经代理 / 直连

// 经代理做 DNS-over-TCP。成功返回应答长度。
static int ytp_dns_via_proxy(const unsigned char *q, size_t qlen,
                             unsigned char *out, size_t outCap) {
    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);
    if (!cfg.ready || !cfg.enabled || !cfg.host[0]) return -1;

    struct sockaddr_in paddr;
    if (!ytp_dns_resolve4(cfg.host, &paddr)) return -1;
    paddr.sin_port = htons(cfg.port);

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    ytp_dns_nosigpipe(fd);

    if (ytp_dns_connect_timed(fd, (struct sockaddr *)&paddr, sizeof(paddr), 3) != 0) {
        close(fd);
        return -1;
    }

    struct timeval tv = { .tv_sec = YTP_DNS_PROXY_TO, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    // 让代理解析 8.8.8.8 再把 TCP 连过去：域名交给代理，本地不需要 DNS
    if (!YTPHandshakeC(fd, cfg.type, "8.8.8.8", 53, cfg.user, cfg.pass)) {
        close(fd);
        return -1;
    }

    unsigned char hdr[2] = { (unsigned char)((qlen >> 8) & 0xff),
                             (unsigned char)(qlen & 0xff) };
    if (ytp_dns_write_all(fd, hdr, 2) != 0 || ytp_dns_write_all(fd, q, qlen) != 0) {
        close(fd);
        return -1;
    }

    unsigned char l2[2];
    if (ytp_dns_read_all(fd, l2, 2) != 0) { close(fd); return -1; }
    size_t n = ((size_t)l2[0] << 8) | (size_t)l2[1];
    if (n == 0 || n > outCap) { close(fd); return -1; }
    if (ytp_dns_read_all(fd, out, n) != 0) { close(fd); return -1; }

    close(fd);
    return (int)n;
}

// 直接向 8.8.8.8 发一次 UDP 查询（不受代理影响，纯兜底）
static int ytp_dns_via_direct(const unsigned char *q, size_t qlen,
                              unsigned char *out, size_t outCap) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    ytp_dns_nosigpipe(fd);

    struct sockaddr_in dns;
    memset(&dns, 0, sizeof(dns));
    dns.sin_family = AF_INET;
    dns.sin_port   = htons(53);
    inet_pton(AF_INET, "8.8.8.8", &dns.sin_addr);

    if (connect(fd, (struct sockaddr *)&dns, sizeof(dns)) != 0) { close(fd); return -1; }
    if (send(fd, q, qlen, 0) != (ssize_t)qlen) { close(fd); return -1; }

    struct pollfd pf = { .fd = fd, .events = POLLIN, .revents = 0 };
    if (poll(&pf, 1, YTP_DNS_DIRECT_TO * 1000) <= 0) { close(fd); return -1; }

    ssize_t n = recv(fd, out, outCap, 0);
    close(fd);
    if (n <= 0) return -1;
    return (int)n;
}

#pragma mark - 每个查询的处理

typedef struct {
    int                   sock;
    struct sockaddr_storage from;
    socklen_t             fromLen;
    size_t                qlen;
    unsigned char         q[YTP_DNS_BUF];
} ytp_dns_job;

// 从 DNS 报文里抠出 QNAME，只用于日志
static void ytp_dns_qname(const unsigned char *q, size_t qlen, char *out, size_t outCap) {
    out[0] = '\0';
    if (qlen < 13) return;
    size_t i = 12;
    size_t w = 0;
    while (i < qlen && q[i] != 0 && w + 2 < outCap) {
        size_t l = q[i];
        if (l > 63 || i + 1 + l > qlen) break;
        if (w) out[w++] = '.';
        memcpy(out + w, q + i + 1, l);
        w += l;
        i += 1 + l;
    }
    out[w] = '\0';
}

// 合成一个「占位 IP」（198.18.0.0/15，专门的基准测试网段，公网不会用）。
// 只要同时登记 IP→域名，connect hook 反查到域名后就会用 SOCKS5 的域名 ATYP
// 把解析交给代理侧，这个 IP 本身永远不会被真正连接。
static uint32_t gDnsFakeSeq = 0;

static struct in_addr ytp_dns_fake_ip(void) {
    pthread_mutex_lock(&gDnsLock);
    uint32_t n = ++gDnsFakeSeq;
    pthread_mutex_unlock(&gDnsLock);
    struct in_addr a;
    a.s_addr = htonl(0xC6120000u + (n & 0x7FFF));
    return a;
}

// 本地即时应答：不走网络，用系统解析器取 A 记录（取不到就给占位 IP），
// 并把「IP → 域名」登记给 connect hook。
//
// 为什么不继续用「经代理 TCP 到 8.8.8.8:53」：
//   · 很多代理/节点不放 53 出站，握手直接失败；
//   · 直连 8.8.8.8 在蜂窝网络下也基本不通；
//   · 两条腿各带 3s / 2s 超时，App 的 DNS 3 秒重试会被拖成一轮 5 秒。
// 而这里根本不需要真解析 —— 所有外网 TCP 连接都会被 connect hook 改成
// 「连代理 + 用域名握手」，App 拿到哪个 IP 都无所谓，只要域名映射在。
// 所以本地合成应答是又快又稳的一条路，代理/直连只留作异常兜底。
//
// AAAA 查询返回「空 NOERROR」：立刻告诉 App 这个域名没有 IPv6，逼它回落
// IPv4，比让它干等超时再重试强得多（也和 getaddrinfo 摘 AAAA 的策略一致）。
static int ytp_dns_via_system(const unsigned char *q, size_t qlen,
                              unsigned char *out, size_t outCap) {
    if (qlen < 17 || outCap < qlen + 16) return -1;

    // 定位 question 段结尾：QNAME(labels + 0) + QTYPE(2) + QCLASS(2)
    size_t p = 12;
    while (p < qlen && q[p]) {
        size_t l = q[p];
        if (l > 63 || p + 1 + l > qlen) return -1;
        p += 1 + l;
    }
    if (p >= qlen) return -1;
    p += 1;                       // 跳过 QNAME 终止 0
    size_t qEnd = p + 4;          // QTYPE + QCLASS
    if (qEnd > qlen || qEnd + 16 > outCap) return -1;

    uint16_t qtype = (uint16_t)((q[p] << 8) | q[p + 1]);

    memcpy(out, q, qEnd);
    out[2] = 0x81; out[3] = 0x80;   // QR=1, RD=1, RA=1, RCODE=0
    out[6] = 0;    out[7] = 0;      // ANCOUNT 先置 0
    out[8] = 0;    out[9] = 0;      // NSCOUNT
    out[10] = 0;   out[11] = 0;     // ARCOUNT（丢掉 EDNS0，App 会自行重试）

    if (qtype != 1 && qtype != 255) {   // 不是 A / ANY：给空 NOERROR，立刻回落 IPv4
        ytp_dns_log("qtype=%u → 空 NOERROR（逼 IPv4）", (unsigned)qtype);
        return (int)qEnd;
    }

    char name[256];
    ytp_dns_qname(q, qlen, name, sizeof(name));
    if (!name[0]) return -1;

    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family   = AF_INET;
    hints.ai_socktype = SOCK_STREAM;

    struct in_addr ips[8];
    int count = 0;
    if (getaddrinfo(name, NULL, &hints, &res) == 0 && res) {
        for (struct addrinfo *ai = res; ai && count < 8; ai = ai->ai_next) {
            if (ai->ai_family != AF_INET || !ai->ai_addr) continue;
            ips[count++] = ((struct sockaddr_in *)ai->ai_addr)->sin_addr;
        }
        freeaddrinfo(res);
    }
    if (count == 0) ips[count++] = ytp_dns_fake_ip();

    size_t off = qEnd;
    for (int i = 0; i < count && off + 16 <= outCap; i++) {
        out[off++] = 0xC0; out[off++] = 0x0C;   // NAME → 指向偏移 12 的 QNAME
        out[off++] = 0x00; out[off++] = 0x01;   // TYPE = A
        out[off++] = 0x00; out[off++] = 0x01;   // CLASS = IN
        out[off++] = 0x00; out[off++] = 0x00;
        out[off++] = 0x00; out[off++] = 0x3C;   // TTL = 60s
        out[off++] = 0x00; out[off++] = 0x04;   // RDLENGTH = 4
        memcpy(out + off, &ips[i], 4);
        off += 4;
        YTPRememberDomain(ips[i], name);        // connect hook 靠它把域名交给代理
    }
    int n = (int)(count > 0 ? count : 0);
    out[6] = (unsigned char)((n >> 8) & 0xff);
    out[7] = (unsigned char)(n & 0xff);

    char first[32];
    inet_ntop(AF_INET, &ips[0], first, sizeof(first));
    ytp_dns_log("%s A → 本地合成 %d 条（首 IP %s，已登记域名映射）", name, n, first);
    return (int)off;
}

static void *ytp_dns_worker(void *arg) {
    ytp_dns_job *job = (ytp_dns_job *)arg;

    // 本线程里所有 connect / getaddrinfo 都走原生实现，
    // 否则自己连代理会被自己的 hook 再拦一次。
    YTPSetBypassHook(YES);

    char qname[128];
    ytp_dns_qname(job->q, job->qlen, qname, sizeof(qname));

    unsigned char answer[YTP_DNS_BUF];
    // 本地合成应答是首选：毫秒级、不依赖代理放不放 53、不依赖蜂窝能不能到 8.8.8.8。
    // 只有它构造不出来（畸形报文）才退回网络两条腿。
    int n = ytp_dns_via_system(job->q, job->qlen, answer, sizeof(answer));
    const char *via = "本地";

    if (n <= 0) {
        n = ytp_dns_via_proxy(job->q, job->qlen, answer, sizeof(answer));
        via = "代理";
    }
    if (n <= 0) {
        n = ytp_dns_via_direct(job->q, job->qlen, answer, sizeof(answer));
        via = "直连";
    }

    if (n > 0) {
        ssize_t sent = sendto(job->sock, answer, (size_t)n, 0,
                              (struct sockaddr *)&job->from, job->fromLen);
        if (sent > 0) {
            pthread_mutex_lock(&gDnsLock);
            gDnsOk++;
            pthread_mutex_unlock(&gDnsLock);
            ytp_dns_log("%s → %s 应答 %d 字节已回给 App",
                        qname[0] ? qname : "(未知)", via, n);
        } else {
            ytp_dns_log("%s → 应答回不去 App（sendto %s）",
                        qname[0] ? qname : "(未知)", strerror(errno));
        }
    } else {
        ytp_dns_log("%s → 三条腿都不通（本地/代理/直连）", qname[0] ? qname : "(未知)");
    }

    pthread_mutex_lock(&gDnsLock);
    if (gDnsActive > 0) gDnsActive--;
    pthread_mutex_unlock(&gDnsLock);

    free(job);
    return NULL;
}

static void ytp_dns_dispatch(int sock, const struct sockaddr_storage *from,
                             socklen_t fromLen, const unsigned char *buf, size_t len) {
    pthread_mutex_lock(&gDnsLock);
    BOOL tooMany = (gDnsActive >= YTP_DNS_MAX_JOBS);
    if (!tooMany) { gDnsActive++; gDnsTotal++; }
    pthread_mutex_unlock(&gDnsLock);
    if (tooMany) return;

    ytp_dns_job *job = (ytp_dns_job *)calloc(1, sizeof(ytp_dns_job));
    if (!job) {
        pthread_mutex_lock(&gDnsLock);
        if (gDnsActive > 0) gDnsActive--;
        pthread_mutex_unlock(&gDnsLock);
        return;
    }
    job->sock = sock;
    job->from = *from;
    job->fromLen = fromLen;
    job->qlen = len;
    memcpy(job->q, buf, len);

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    if (pthread_create(&th, &attr, ytp_dns_worker, job) != 0) {
        free(job);
        pthread_mutex_lock(&gDnsLock);
        if (gDnsActive > 0) gDnsActive--;
        pthread_mutex_unlock(&gDnsLock);
    }
    pthread_attr_destroy(&attr);
}

static void *ytp_dns_loop(void *arg) {
    int sock = (int)(intptr_t)arg;
    YTPSetBypassHook(YES);

    time_t started = time(NULL);
    BOOL sawAny = NO, warned = NO;
    unsigned char buf[YTP_DNS_BUF];
    for (;;) {
        // 用 poll 开窗，才能区分「App 根本没把查询发到本机」和
        // 「查询发了但没答上」—— 之前这两种情况日志里长得一模一样。
        struct pollfd pf = { .fd = sock, .events = POLLIN, .revents = 0 };
        int pr = poll(&pf, 1, 2000);
        if (pr < 0) { if (errno == EINTR) continue; usleep(50 * 1000); continue; }
        if (pr == 0) {
            if (!sawAny && !warned && time(NULL) - started >= 6) {
                warned = YES;
                ytp_dns_log("本机端口起来 6 秒没收到任何查询（App 可能用 sendto 带地址直发）");
            }
            continue;
        }

        struct sockaddr_storage from;
        socklen_t fromLen = sizeof(from);
        ssize_t n = recvfrom(sock, buf, sizeof(buf), 0,
                             (struct sockaddr *)&from, &fromLen);
        if (n <= 0) {
            if (n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) continue;
            usleep(50 * 1000);
            continue;
        }
        sawAny = YES;
        ytp_dns_log("收到 DNS 查询 %zd 字节", n);
        ytp_dns_dispatch(sock, &from, fromLen, buf, (size_t)n);
    }
    return NULL;
}

#pragma mark - 起服务

static int ytp_dns_start_family(int fam) {
    int fd = socket(fam, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    ytp_dns_nosigpipe(fd);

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

    if (bind(fd, (struct sockaddr *)&ss, sl) != 0) { close(fd); return -1; }

    sl = sizeof(ss);
    if (getsockname(fd, (struct sockaddr *)&ss, &sl) != 0) { close(fd); return -1; }
    int port = (fam == AF_INET6)
             ? ntohs(((struct sockaddr_in6 *)&ss)->sin6_port)
             : ntohs(((struct sockaddr_in *)&ss)->sin_port);
    if (port <= 0) { close(fd); return -1; }

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    int rc = pthread_create(&th, &attr, ytp_dns_loop, (void *)(intptr_t)fd);
    pthread_attr_destroy(&attr);

    if (rc != 0) { close(fd); return -1; }
    return port;
}

static void ytp_dns_setup(void) {
    gDnsPort4 = ytp_dns_start_family(AF_INET);
    gDnsPort6 = ytp_dns_start_family(AF_INET6);
    YTPLogLine("dns: 中继已启动（v4 端口 %d，v6 端口 %d）", gDnsPort4, gDnsPort6);
}

#pragma mark - 对外：改写 connect 目标

static BOOL ytp_dns_is_relayable_v4(struct in_addr a) {
    uint32_t v = ntohl(a.s_addr);
    if ((v >> 24) == 0) return NO;                 // 0.0.0.0/8
    if ((v >> 24) == 127) return NO;               // 回环
    if ((v >> 24) == 10) return NO;                // 私有
    if ((v >> 20) == 0xAC1) return NO;             // 172.16/12
    if ((v >> 16) == 0xC0A8) return NO;            // 192.168/16
    if ((v >> 16) == 0xA9FE) return NO;            // 169.254/16
    if ((v >> 28) == 0xE) return NO;               // 组播
    return YES;
}

int YTPDNSRewrite(const struct sockaddr *addr,
                  struct sockaddr_storage *out,
                  socklen_t *outLen) {
    (void)addr; (void)out; (void)outLen;

    // ⚠️ 1.7.0 起整个 DNS 中继停用，UDP 53 一律原样直连。
    //
    // 原因：1.6.3~1.6.5 的日志里，connect 明明被改写成
    //   conn: [2001:4860:4860::8888]:53 udp53 → 本机 DNS 中继
    // 但中继端口同时报
    //   dns: 本机端口起来 6 秒没收到任何查询
    // —— 包根本没到中继。对已 connect 的 UDP socket，App 再带地址 sendto
    // 会拿到 EISCONN 或直接发到改写后的 peer，DNS 查询既不成功也不超时，
    // 界面就是「啥都打不开」。
    //
    // 更关键的是：参考实现 PerAppProxy 完全不碰 DNS，首页 / 列表照样能开。
    // 因为 NSURLSession 的域名解析走系统 mDNSResponder（VPN 全局接管下可达），
    // Cronet 的 8.8.8.8 自检包通不通都不影响首页 API —— 那批请求走
    // 127.0.0.1:1082 的 CONNECT，域名在请求头里，压根不需要本地解析。
    //
    // 结论：这个中继从上线起就没成功处理过一条查询，只有破坏。保留代码
    // 作为存档，但对外永远返回「不改写」。
    return 0;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
static int YTPDNSRewrite_disabled_impl(const struct sockaddr *addr,
                                       struct sockaddr_storage *out,
                                       socklen_t *outLen) {
    if (!addr || !out || !outLen) return 0;

    ytp_hook_config cfg;
    YTPHookConfigSnapshot(&cfg);
    if (!cfg.ready || !cfg.enabled || cfg.scope <= YTP_SCOPE_OFF) return 0;

    pthread_once(&gDnsOnce, ytp_dns_setup);

    if (addr->sa_family == AF_INET) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)addr;
        if (ntohs(sin->sin_port) != 53) return 0;
        if (!ytp_dns_is_relayable_v4(sin->sin_addr)) return 0;
        if (gDnsPort4 <= 0) return 0;

        struct sockaddr_in r = *sin;
        r.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        r.sin_port = htons((uint16_t)gDnsPort4);
        memset(out, 0, sizeof(*out));
        memcpy(out, &r, sizeof(r));
        *outLen = sizeof(r);
        return 1;
    }

    if (addr->sa_family == AF_INET6) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)addr;
        if (ntohs(sin6->sin6_port) != 53) return 0;
        if (IN6_IS_ADDR_LOOPBACK(&sin6->sin6_addr)) return 0;
        if (IN6_IS_ADDR_LINKLOCAL(&sin6->sin6_addr)) return 0;
        if (gDnsPort6 <= 0) return 0;

        struct sockaddr_in6 r = *sin6;
        r.sin6_addr = in6addr_loopback;
        r.sin6_port = htons((uint16_t)gDnsPort6);
        memset(out, 0, sizeof(*out));
        memcpy(out, &r, sizeof(r));
        *outLen = sizeof(r);
        return 1;
    }

    return 0;
}
#pragma clang diagnostic pop

#endif  // ===== 存档结束 =====
