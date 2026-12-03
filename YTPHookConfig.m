//
//  YTPHookConfig.m
//

#import "YTPHookConfig.h"
#import "YTProxyConfig.h"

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
    snap.scope     = (int)cfg.hookScope;
    snap.type      = (int)cfg.proxyType;
    snap.port      = cfg.port;
    ytp_copy_cstr(snap.host, sizeof(snap.host), cfg.host);
    ytp_copy_cstr(snap.user, sizeof(snap.user), cfg.username);
    ytp_copy_cstr(snap.pass, sizeof(snap.pass), cfg.password);

    pthread_mutex_lock(&gSnapshotLock);
    memcpy(&gSnapshot, &snap, sizeof(gSnapshot));
    pthread_mutex_unlock(&gSnapshotLock);
}

void YTPHookConfigSnapshot(ytp_hook_config *out) {
    if (!out) return;
    pthread_mutex_lock(&gSnapshotLock);
    memcpy(out, &gSnapshot, sizeof(*out));
    pthread_mutex_unlock(&gSnapshotLock);
}
