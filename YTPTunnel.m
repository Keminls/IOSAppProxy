//
//  YTPTunnel.m
//

#import "YTPTunnel.h"
#import "YTPRuntime.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <string.h>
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

BOOL YTPSocks5Handshake(int fd, const char *host, uint16_t port,
                        NSString *user, NSString *pass) {
    if (!host || !host[0]) return NO;

    BOOL useAuth = (user.length > 0);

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
        const char *u = user.UTF8String;
        const char *p = pass.UTF8String ?: "";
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

NSString *YTPRunProxyTest(NSString *proxyHost, uint16_t proxyPort,
                          NSString *user, NSString *pass,
                          NSString *targetHost, uint16_t targetPort,
                          NSTimeInterval timeout) {
    if (proxyHost.length == 0) return @"❌ 代理服务器为空";
    if (proxyPort == 0)        return @"❌ 代理端口无效";

    NSTimeInterval begin = [NSDate timeIntervalSinceReferenceDate];

    struct in_addr proxyAddr;
    if (!ytp_resolve_ipv4(proxyHost.UTF8String, &proxyAddr)) {
        return [NSString stringWithFormat:@"❌ 解析不了代理地址 %@", proxyHost];
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return [NSString stringWithFormat:@"❌ 创建 socket 失败：%s", strerror(errno)];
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

    // 这条连接是「测试用」的，必须保持直连，不能被自己的 hook 再改写一次
    YTPSetBypassHook(YES);
    BOOL ok = ytp_timed_connect(fd, (struct sockaddr *)&sa, sizeof(sa), timeout);
    int e  = errno;
    YTPSetBypassHook(NO);

    if (!ok) {
        close(fd);
        if (e == ETIMEDOUT) {
            return [NSString stringWithFormat:@"❌ 连 %@:%u 超时（%.0f 秒）\n检查手机与代理是否同一网段、代理是否允许局域网接入",
                    proxyHost, (unsigned int)proxyPort, timeout];
        }
        return [NSString stringWithFormat:@"❌ 连不上 %@:%u（%s）\n检查手机与代理是否同一网段、代理是否允许局域网接入",
                proxyHost, (unsigned int)proxyPort, strerror(e)];
    }

    if (!YTPSocks5Handshake(fd, targetHost.UTF8String, targetPort, user, pass)) {
        close(fd);
        return [NSString stringWithFormat:@"❌ 已连上 %@:%u，但握手/认证失败\n端口确认是 SOCKS5、账号密码是否正确",
                proxyHost, (unsigned int)proxyPort];
    }

    close(fd);
    NSTimeInterval cost = ([NSDate timeIntervalSinceReferenceDate] - begin) * 1000.0;
    return [NSString stringWithFormat:@"✅ 代理可用 %.0f ms（经 %@:%u 访问 %@:%u）",
            cost, proxyHost, (unsigned int)proxyPort, targetHost, (unsigned int)targetPort];
}
