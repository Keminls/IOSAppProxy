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
    pthread_mutex_unlock(&gSnapshotLock);

    // 日志等级跟着配置走：每次 publish（启动 / 保存设置 / 回前台）都同步一次，
    // 用户不必重启 App 就能切「无 / 基本 / 完整」。
    YTPLogSetLevel((YTPLogLevel)snap.logLevel);
}

void YTPHookConfigSnapshot(ytp_hook_config *out) {
    if (!out) return;
    pthread_mutex_lock(&gSnapshotLock);
    memcpy(out, &gSnapshot, sizeof(*out));
    pthread_mutex_unlock(&gSnapshotLock);
}
