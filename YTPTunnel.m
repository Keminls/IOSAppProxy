//
//  YTPTunnel.m
//

#import "YTPTunnel.h"
#import "YTPLog.h"
#import "YTPRuntime.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#pragma mark - DNS 反查表（IP -> 域名）

#define kYTPMapSize 1024

typedef struct {
    struct in_addr addr;
    char domain[256];
} ytp_dns_entry;

static ytp_dns_entry g_dnsMap[kYTPMapSize];
static int g_dnsCount = 0;
static int g_dnsNext  = 0;
static pthread_mutex_t g_dnsLock = PTHREAD_MUTEX_INITIALIZER;

void YTPRememberDomain(struct in_addr addr, const char *domain) {
    if (!domain || !domain[0]) return;
    pthread_mutex_lock(&g_dnsLock);
    for (int i = 0; i < g_dnsCount && i < kYTPMapSize; i++) {
        if (g_dnsMap[i].addr.s_addr == addr.s_addr) {
            strncpy(g_dnsMap[i].domain, domain, sizeof(g_dnsMap[i].domain) - 1);
            g_dnsMap[i].domain[sizeof(g_dnsMap[i].domain) - 1] = '\0';
            pthread_mutex_unlock(&g_dnsLock);
            return;
        }
    }
    int idx = (g_dnsCount < kYTPMapSize) ? g_dnsCount++ : (g_dnsNext++ % kYTPMapSize);
    g_dnsMap[idx].addr = addr;
    strncpy(g_dnsMap[idx].domain, domain, sizeof(g_dnsMap[idx].domain) - 1);
    g_dnsMap[idx].domain[sizeof(g_dnsMap[idx].domain) - 1] = '\0';
    pthread_mutex_unlock(&g_dnsLock);
}

BOOL YTPLookupDomain(struct in_addr addr, char *out, size_t outLen) {
    if (!out || outLen == 0) return NO;
    BOOL found = NO;
    pthread_mutex_lock(&g_dnsLock);
    for (int i = 0; i < g_dnsCount && i < kYTPMapSize; i++) {
        if (g_dnsMap[i].addr.s_addr == addr.s_addr) {
            strncpy(out, g_dnsMap[i].domain, outLen - 1);
            out[outLen - 1] = '\0';
            found = YES;
            break;
        }
    }
    pthread_mutex_unlock(&g_dnsLock);
    return found;
}

#pragma mark - 地址判断

BOOL YTPAddressIsLocal(struct in_addr a) {
    uint32_t ip = ntohl(a.s_addr);
    if (ip == 0) return YES;
    if ((ip & 0xFF000000) == 0x7F000000) return YES;  // 127.0.0.0/8
    if ((ip & 0xFF000000) == 0x0A000000) return YES;  // 10.0.0.0/8
    if ((ip & 0xFFF00000) == 0xAC100000) return YES;  // 172.16.0.0/12
    if ((ip & 0xFFFF0000) == 0xC0A80000) return YES;  // 192.168.0.0/16
    if ((ip & 0xFFFF0000) == 0xA9FE0000) return YES;  // 169.254.0.0/16
    if ((ip & 0xFFC00000) == 0x64400000) return YES;  // 100.64.0.0/10
    if ((ip & 0xF0000000) == 0xE0000000) return YES;  // 组播
    return NO;
}

#pragma mark - 读写小工具

static BOOL ytp_write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = send(fd, p, len, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        p   += n;
        len -= (size_t)n;
    }
    return YES;
}

static BOOL ytp_read_all(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = recv(fd, p, len, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        p   += n;
        len -= (size_t)n;
    }
    return YES;
}

#pragma mark - SOCKS5

BOOL YTPSocks5HandshakeC(int fd, const char *host, uint16_t port,
                         const char *user, const char *pass) {
    if (!host || !host[0]) return NO;

    const char *u = (user && user[0]) ? user : NULL;
    const char *p = (pass && pass[0]) ? pass : "";
    BOOL useAuth = (u != NULL);

    uint8_t greet[4];
    size_t glen = 0;
    greet[glen++] = 0x05;
    if (useAuth) {
        greet[glen++] = 0x02;  // 支持「无认证」和「用户名密码」两种
        greet[glen++] = 0x00;
        greet[glen++] = 0x02;
    } else {
        greet[glen++] = 0x01;
        greet[glen++] = 0x00;
    }
    if (!ytp_write_all(fd, greet, glen)) return NO;

    uint8_t resp[2] = {0};
    if (!ytp_read_all(fd, resp, 2)) return NO;
    if (resp[0] != 0x05) return NO;

    if (resp[1] == 0x02) {
        if (!useAuth) return NO;
        size_t ul = strlen(u), pl = strlen(p);
        if (ul > 255 || pl > 255) return NO;

        uint8_t authBuf[513];
        size_t off = 0;
        authBuf[off++] = 0x01;
        authBuf[off++] = (uint8_t)ul;
        memcpy(authBuf + off, u, ul); off += ul;
        authBuf[off++] = (uint8_t)pl;
        memcpy(authBuf + off, p, pl); off += pl;
        if (!ytp_write_all(fd, authBuf, off)) return NO;

        uint8_t ar[2] = {0};
        if (!ytp_read_all(fd, ar, 2)) return NO;
        if (ar[1] != 0x00) return NO;
    } else if (resp[1] != 0x00) {
        return NO;
    }

    // CONNECT：目标写成域名时让代理解析，避免本地 DNS 泄露
    uint8_t req[300];
    size_t off = 0;
    req[off++] = 0x05;
    req[off++] = 0x01;
    req[off++] = 0x00;

    struct in_addr ipv4;
    if (inet_pton(AF_INET, host, &ipv4) == 1) {
        req[off++] = 0x01;
        memcpy(req + off, &ipv4, 4);
        off += 4;
    } else {
        size_t hl = strlen(host);
        if (hl == 0 || hl > 255) return NO;
        req[off++] = 0x03;
        req[off++] = (uint8_t)hl;
        memcpy(req + off, host, hl);
        off += hl;
    }
    req[off++] = (uint8_t)(port >> 8);
    req[off++] = (uint8_t)(port & 0xFF);
    if (!ytp_write_all(fd, req, off)) return NO;

    uint8_t head[4] = {0};
    if (!ytp_read_all(fd, head, 4)) return NO;
    if (head[0] != 0x05 || head[1] != 0x00) return NO;

    size_t skip = 0;
    if (head[3] == 0x01)      skip = 4;
    else if (head[3] == 0x04) skip = 16;
    else if (head[3] == 0x03) {
        uint8_t l = 0;
        if (!ytp_read_all(fd, &l, 1)) return NO;
        skip = l;
    } else {
        return NO;
    }
    skip += 2;  // 绑定端口

    uint8_t drain[300];
    if (skip > sizeof(drain)) return NO;
    if (!ytp_read_all(fd, drain, skip)) return NO;

    return YES;
}

BOOL YTPSocks5Handshake(int fd, const char *host, uint16_t port,
                        NSString *user, NSString *pass) {
    return YTPSocks5HandshakeC(fd, host, port, user.UTF8String, pass.UTF8String);
}

#pragma mark - HTTP 代理（CONNECT 隧道）

static BOOL ytp_base64(const char *in, char *out, size_t cap) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    if (!in || !out) return NO;

    size_t len  = strlen(in);
    size_t need = ((len + 2) / 3) * 4 + 1;
    if (cap < need) return NO;

    const uint8_t *p = (const uint8_t *)in;
    size_t o = 0;
    for (size_t i = 0; i < len; i += 3) {
        uint32_t v = (uint32_t)p[i] << 16;
        BOOL has2 = (i + 1 < len);
        BOOL has3 = (i + 2 < len);
        if (has2) v |= (uint32_t)p[i + 1] << 8;
        if (has3) v |= (uint32_t)p[i + 2];

        out[o++] = tbl[(v >> 18) & 0x3F];
        out[o++] = tbl[(v >> 12) & 0x3F];
        out[o++] = has2 ? tbl[(v >> 6) & 0x3F] : '=';
        out[o++] = has3 ? tbl[v & 0x3F]        : '=';
    }
    out[o] = '\0';
    return YES;
}

BOOL YTPHttpConnectHandshakeC(int fd, const char *host, uint16_t port,
                              const char *user, const char *pass) {
    if (!host || !host[0]) return NO;

    char req[1024];
    int n = 0;

    if (user && user[0]) {
        char cred[384];
        snprintf(cred, sizeof(cred), "%s:%s", user, (pass && pass[0]) ? pass : "");

        char b64[560];
        if (!ytp_base64(cred, b64, sizeof(b64))) return NO;

        n = snprintf(req, sizeof(req),
                     "CONNECT %s:%u HTTP/1.1\r\n"
                     "Host: %s:%u\r\n"
                     "Proxy-Connection: keep-alive\r\n"
                     "Proxy-Authorization: Basic %s\r\n"
                     "\r\n",
                     host, (unsigned int)port, host, (unsigned int)port, b64);
    } else {
        n = snprintf(req, sizeof(req),
                     "CONNECT %s:%u HTTP/1.1\r\n"
                     "Host: %s:%u\r\n"
                     "Proxy-Connection: keep-alive\r\n"
                     "\r\n",
                     host, (unsigned int)port, host, (unsigned int)port);
    }

    if (n <= 0 || (size_t)n >= sizeof(req)) return NO;
    if (!ytp_write_all(fd, req, (size_t)n)) return NO;

    // 逐字节读到空行为止：多读一个字节都可能把后面的 TLS 数据吃掉，
    // 而 socket 里没有 ungetc。
    char line[256];
    size_t used = 0;
    int status = 0;
    BOOL firstLine = YES;

    for (;;) {
        char c = 0;
        ssize_t r = recv(fd, &c, 1, 0);
        if (r != 1) return NO;

        if (c != '\n') {
            if (used + 1 < sizeof(line)) line[used++] = c;
            continue;
        }

        if (used > 0 && line[used - 1] == '\r') used--;
        line[used] = '\0';

        if (firstLine) {
            // 形如 "HTTP/1.1 200 Connection established"
            const char *sp = strchr(line, ' ');
            if (sp) status = atoi(sp + 1);
            firstLine = NO;
        }

        if (used == 0) break;   // 空行 = 响应头结束
        used = 0;
    }

    return (status >= 200 && status < 300);
}

BOOL YTPHandshakeC(int fd, NSInteger proxyType, const char *host, uint16_t port,
                   const char *user, const char *pass) {
    if (proxyType == YTPProxyTypeHTTP) {
        return YTPHttpConnectHandshakeC(fd, host, port, user, pass);
    }
    return YTPSocks5HandshakeC(fd, host, port, user, pass);
}

#pragma mark - 一次性连通性测试

// SO_SNDTIMEO 管不住 connect()：目标不可达且不回 RST 时，阻塞 connect 会卡几十秒，
// 界面上的「正在测试…」就会一直转。这里自己用非阻塞 + poll 卡住时间上限。
static BOOL ytp_timed_connect(int fd, const struct sockaddr *addr, socklen_t len, NSTimeInterval timeout) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    int rc = connect(fd, addr, len);
    if (rc != 0 && errno != EINPROGRESS) {
        int e = errno;
        if (flags >= 0) fcntl(fd, F_SETFL, flags);
        errno = e;
        return NO;
    }

    if (rc != 0) {
        struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
        int ms = (int)(MAX(1.0, timeout) * 1000.0);
        if (poll(&pfd, 1, ms) <= 0) {
            if (flags >= 0) fcntl(fd, F_SETFL, flags);
            if (errno == 0 || errno == EINPROGRESS) errno = ETIMEDOUT;
            return NO;
        }
        int soErr = 0;
        socklen_t soLen = sizeof(soErr);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0) {
            if (flags >= 0) fcntl(fd, F_SETFL, flags);
            errno = soErr ? soErr : ECONNREFUSED;
            return NO;
        }
    }

    // 后续握手用阻塞读写 + SO_RCVTIMEO，恢复原来的标志
    if (flags >= 0) fcntl(fd, F_SETFL, flags);
    return YES;
}

static BOOL ytp_resolve_ipv4(const char *host, struct in_addr *out) {
    if (inet_pton(AF_INET, host, out) == 1) return YES;

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family   = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *res = NULL;
    if (getaddrinfo(host, NULL, &hints, &res) != 0 || !res) return NO;
    *out = ((struct sockaddr_in *)res->ai_addr)->sin_addr;
    freeaddrinfo(res);
    return YES;
}

// 「测速」和「后台探测」其实是同一个动作的两件外衣：
// 解析代理 → 建 TCP → 握手到目标。抽成一个核心，避免两份实现各修各的。
typedef enum {
    YTP_TEST_OK = 0,
    YTP_TEST_EMPTY,
    YTP_TEST_RESOLVE,
    YTP_TEST_SOCKET,
    YTP_TEST_TIMEOUT,
    YTP_TEST_CONNECT,
    YTP_TEST_HANDSHAKE,
} ytp_test_code;

static double ytp_test_once(const char *proxyHost, uint16_t proxyPort,
                            NSInteger proxyType,
                            const char *user, const char *pass,
                            const char *targetHost, uint16_t targetPort,
                            NSTimeInterval timeout,
                            int *errnoOut, ytp_test_code *codeOut) {
    if (codeOut)  *codeOut  = YTP_TEST_OK;
    if (errnoOut) *errnoOut = 0;
    if (!proxyHost || !proxyHost[0] || proxyPort == 0) {
        if (codeOut) *codeOut = YTP_TEST_EMPTY;
        return -1;
    }

    NSTimeInterval begin = [NSDate timeIntervalSinceReferenceDate];

    if (codeOut) *codeOut = YTP_TEST_RESOLVE;
    struct in_addr proxyAddr;
    if (!ytp_resolve_ipv4(proxyHost, &proxyAddr)) return -1;

    if (codeOut) *codeOut = YTP_TEST_SOCKET;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        if (errnoOut) *errnoOut = errno;
        return -1;
    }

    struct timeval tv;
    tv.tv_sec  = (time_t)MAX(1, (int)timeout);
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port   = htons(proxyPort);
    sa.sin_addr   = proxyAddr;

    // 测试连接必须保持直连，不能被自己的 hook 再改写一次
    YTPSetBypassHook(YES);
    BOOL ok = ytp_timed_connect(fd, (struct sockaddr *)&sa, sizeof(sa), timeout);
    int e  = errno;
    YTPSetBypassHook(NO);

    if (!ok) {
        close(fd);
        if (errnoOut) *errnoOut = e;
        if (codeOut) *codeOut = (e == ETIMEDOUT) ? YTP_TEST_TIMEOUT : YTP_TEST_CONNECT;
        return -1;
    }

    BOOL hs = YTPHandshakeC(fd, proxyType, targetHost, targetPort, user, pass);
    close(fd);
    if (!hs) {
        if (codeOut) *codeOut = YTP_TEST_HANDSHAKE;
        return -1;
    }
    if (codeOut) *codeOut = YTP_TEST_OK;
    return ([NSDate timeIntervalSinceReferenceDate] - begin) * 1000.0;
}

static NSString *ytp_run_proxy_test_inner(NSString *proxyHost, uint16_t proxyPort,
                                          NSString *user, NSString *pass,
                                          NSInteger proxyType,
                                          NSString *targetHost, uint16_t targetPort,
                                          NSTimeInterval timeout) {
    if (proxyHost.length == 0) return @"❌ 代理服务器地址为空";
    if (proxyPort == 0)        return @"❌ 代理端口号无效";

    int eno = 0;
    ytp_test_code code = YTP_TEST_OK;
    double cost = ytp_test_once(proxyHost.UTF8String, proxyPort, proxyType,
                                user.UTF8String, pass.UTF8String,
                                targetHost.UTF8String, targetPort, timeout,
                                &eno, &code);
    switch (code) {
        case YTP_TEST_RESOLVE:
            return [NSString stringWithFormat:@"❌ 无法解析代理地址 %@", proxyHost];
        case YTP_TEST_SOCKET:
            return [NSString stringWithFormat:@"❌ 创建套接字失败：%s", strerror(eno)];
        case YTP_TEST_TIMEOUT:
            return [NSString stringWithFormat:@"❌ 连接 %@:%u 超时（%.0f 秒）\n请确认设备与代理处于同一网段，且代理允许局域网接入",
                    proxyHost, (unsigned int)proxyPort, timeout];
        case YTP_TEST_CONNECT:
            return [NSString stringWithFormat:@"❌ 无法连接 %@:%u（%s）\n请确认设备与代理处于同一网段，且代理允许局域网接入",
                    proxyHost, (unsigned int)proxyPort, strerror(eno)];
        case YTP_TEST_HANDSHAKE:
            return [NSString stringWithFormat:@"❌ 已连接 %@:%u，但 %@ 握手或认证失败\n请确认端口对应的协议及账号密码是否正确",
                    proxyHost, (unsigned int)proxyPort,
                    proxyType == YTPProxyTypeHTTP ? @"HTTP 代理" : @"SOCKS5"];
        default:
            break;
    }
    return [NSString stringWithFormat:@"✅ 代理可用，延迟 %.0f ms（%@ 经 %@:%u 访问 %@:%u）",
            cost, proxyType == YTPProxyTypeHTTP ? @"HTTP" : @"SOCKS5",
            proxyHost, (unsigned int)proxyPort, targetHost, (unsigned int)targetPort];
}

// 并发探测用的单次版本：同一套核心，只把结果翻成毫秒 + 简短原因。
// 「卡住 → 突然全通 → 又卡」通常是隧道建立被串行化，所以要同时发多条看分布。
double YTPProbeOnce(const char *proxyHost, uint16_t proxyPort,
                    NSInteger proxyType,
                    const char *targetHost, uint16_t targetPort,
                    NSTimeInterval timeout,
                    char *errOut, size_t errCap) {
    if (errOut && errCap) errOut[0] = '\0';
    int eno = 0;
    ytp_test_code code = YTP_TEST_OK;
    double ms = ytp_test_once(proxyHost, proxyPort, proxyType, NULL, NULL,
                              targetHost, targetPort, timeout, &eno, &code);
    if (code == YTP_TEST_OK) return ms;

    if (errOut && errCap) {
        switch (code) {
            case YTP_TEST_EMPTY:     snprintf(errOut, errCap, "proxy empty"); break;
            case YTP_TEST_RESOLVE:   snprintf(errOut, errCap, "resolve proxy failed"); break;
            case YTP_TEST_SOCKET:    snprintf(errOut, errCap, "socket(%s)", strerror(eno)); break;
            case YTP_TEST_TIMEOUT:   snprintf(errOut, errCap, "connect timeout"); break;
            case YTP_TEST_CONNECT:   snprintf(errOut, errCap, "connect %s", strerror(eno)); break;
            case YTP_TEST_HANDSHAKE: snprintf(errOut, errCap, "handshake failed"); break;
            default: break;
        }
    }
    return -1;
}

// 外层只负责把开始和结果写进日志。
// 用户点「测试连通性」的时候，日志里必须留下痕迹 —— 否则「代理到底通不通」
// 这件事永远只能靠猜。
NSString *YTPRunProxyTest(NSString *proxyHost, uint16_t proxyPort,
                          NSString *user, NSString *pass,
                          NSInteger proxyType,
                          NSString *targetHost, uint16_t targetPort,
                          NSTimeInterval timeout) {
    YTPLogLine("test: 开始 %s %s:%u -> %s:%u（超时 %.0f 秒）",
               proxyType == YTPProxyTypeHTTP ? "HTTP" : "SOCKS5",
               proxyHost.UTF8String ?: "?", (unsigned int)proxyPort,
               targetHost.UTF8String ?: "?", (unsigned int)targetPort,
               (double)timeout);

    NSString *result = ytp_run_proxy_test_inner(proxyHost, proxyPort, user, pass,
                                                proxyType, targetHost, targetPort, timeout);
    YTPLogLine("test: 结果 %s", result.UTF8String ?: "?");
    return result;
}
