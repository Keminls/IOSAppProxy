//
//  YTPHookConfig.m
//

#import "YTPHookConfig.h"
#import "YTProxyConfig.h"
#import "YTPLog.h"

#include <pthread.h>
#include <string.h>

static ytp_hook_config  gSnapshot;
static pthread_mutex_t  gSnapshotLock = PTHREAD_MUTEX_INITIALIZER;

// 每条 connect / sendto / getaddrinfo 都要读一次快照，而配置一天也改不了几次。
// 用「发布序号 + 线程本地副本」让稳态读取完全不进锁：
//   publish 时 gPublishSeq++（锁内）；读者发现序号没变就直接用本线程缓存。
static volatile int gPublishSeq = 0;
static __thread int tSeenSeq = -1;
static __thread ytp_hook_config tCached;

static void ytp_copy_cstr(char *dst, size_t cap, NSString *src) {
    if (!dst || cap == 0) return;
    const char *s = src.UTF8String;
    if (!s) s = "";
    strncpy(dst, s, cap - 1);
    dst[cap - 1] = '\0';
}

void YTPHookConfigPublish(void) {
    YTProxyConfig *cfg = [YTProxyConfig shared];

    ytp_hook_config snap;
    memset(&snap, 0, sizeof(snap));
    snap.ready     = 1;
    snap.enabled   = cfg.enabled ? 1 : 0;
    snap.blockQUIC = cfg.blockQUIC ? 1 : 0;
    snap.videoRelay = cfg.videoRelay ? 1 : 0;
    snap.videoRelayAll = cfg.videoRelayAll ? 1 : 0;
    snap.logLevel  = (int)cfg.logLevel;
    snap.launchNotice = cfg.launchNotice ? 1 : 0;
    snap.scope     = (int)cfg.hookScope;
    snap.type      = (int)cfg.proxyType;
    snap.port      = cfg.port;
    ytp_copy_cstr(snap.host, sizeof(snap.host), cfg.host);
    ytp_copy_cstr(snap.user, sizeof(snap.user), cfg.username);
    ytp_copy_cstr(snap.pass, sizeof(snap.pass), cfg.password);

    pthread_mutex_lock(&gSnapshotLock);
    memcpy(&gSnapshot, &snap, sizeof(gSnapshot));
    gPublishSeq++;
    pthread_mutex_unlock(&gSnapshotLock);

    // 日志等级跟着配置走：每次 publish（启动 / 保存设置 / 回前台）都同步一次，
    // 用户不必重启 App 就能切「无 / 基本 / 完整」。
    YTPLogSetLevel((YTPLogLevel)snap.logLevel);
}

void YTPHookConfigSnapshot(ytp_hook_config *out) {
    if (!out) return;

    // 快路径：本线程缓存的序号与全局一致 → 配置没变，直接拷贝 TLS。
    // gPublishSeq 用 volatile 读即可：即使偶尔读到旧值，也只是多用一次慢路径，
    // 不会拿到半写的快照（写入在锁内，慢路径也进同一把锁）。
    int seq = gPublishSeq;
    if (seq == tSeenSeq) {
        memcpy(out, &tCached, sizeof(*out));
        return;
    }

    pthread_mutex_lock(&gSnapshotLock);
    memcpy(&tCached, &gSnapshot, sizeof(tCached));
    tSeenSeq = gPublishSeq;                   // 用锁内读到的最新序号，避免重复慢路径
    pthread_mutex_unlock(&gSnapshotLock);
    memcpy(out, &tCached, sizeof(*out));
}
