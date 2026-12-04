//
//  YTPLocalProxy.h
//  本机代理接管（Loopback Proxy Takeover）。
//
//  为什么需要它：
//  VPN / 公司代理 / Shadowrocket 这类工具在 iOS 上是靠 NEProxySettings
//  给「所有 App」下发一个系统 HTTP 代理，地址形如 127.0.0.1:1082。
//  这种情况下 App 的 CFNetwork 根本不解析目标域名、也不连目标 IP，
//  而是把 "CONNECT www.youtube.com:443" 发给 127.0.0.1:1082 这个本机端口。
//
//  于是原来那条「回环地址一律直连」的规则就把全部流量放过去了 ——
//  hook 明明装上了（日志里 7 处），却一条外网连接都拦不到。
//
//  接管方式：
//    connect(127.0.0.1:1082)  ->  把 fd 换成 socketpair 的一端
//                                  另一端交给一个后台线程
//    后台线程读懂 App 发来的 CONNECT / GET http://... 请求头，
//    自己连上我们配置的代理（SOCKS5 或 HTTP）并完成握手，
//    然后双向转发原始字节。
//
//  为什么用 socketpair 而不是直接把 fd 连到代理：
//    App 会用 poll / kqueue / dispatch_source 等 fd 上的可读事件。
//    如果数据被转发到另一个 fd 上，App 永远等不到可读通知（死等）。
//    socketpair 让 App 的那个 fd 号本身就是真实管道，事件语义完全不变。
//
//  失败一律 fail-open：握手不成功就把缓冲区原样转发给 127.0.0.1:1082，
//  连接照旧能用（走原来那条 VPN 通道），只是没经过我们的代理。
//

#import <Foundation/Foundation.h>

#import "YTPHookConfig.h"

#include <netinet/in.h>
#include <sys/socket.h>

NS_ASSUME_NONNULL_BEGIN

/// 目标是不是回环地址（127.0.0.0/8 或 ::1）
FOUNDATION_EXPORT BOOL YTPIsLoopbackAddr(const struct sockaddr *addr);

/// 接管一条发往本机代理端口的连接。
/// 成功返回 0（调用方直接 return 0，等价于 connect 成功）；
/// 失败返回 -1（调用方应当回退到 orig_connect）。
FOUNDATION_EXPORT int YTPLocalProxyTakeover(int fd,
                                            const struct sockaddr *addr,
                                            const ytp_hook_config *cfg);

/// 当前正在接管的连接数 / 累计接管数，给设置界面展示
FOUNDATION_EXPORT int YTPLocalProxyActiveCount(void);
FOUNDATION_EXPORT int YTPLocalProxyTotalCount(void);

/// 确保本机监听已启动，返回监听端口号（失败返回 0）。
///
/// v1.8.1：系统代理（CFNetworkCopySystemProxySettings）不再直接指向上游代理，
/// 而是指向这个本机端口。这样视频的每条连接都会先进到我们手里：
///   · 有连接进来 → 证明 CFNetwork 采纳了系统代理，问题在上游转发，可以修；
///   · 一条都没进来 → 这条路径不读我们的系统代理（或媒体加载在
///     mediaplaybackd 进程里），进程内无解，不用再往这里投入。
/// 只绑定 127.0.0.1，端口由内核分配，不对外暴露。
FOUNDATION_EXPORT int YTPLocalProxyEnsureListener(void);

/// 监听端口（未启动返回 0）。
FOUNDATION_EXPORT int YTPLocalProxyListenerPort(void);

/// 自愈：检查监听是否还活着，没有就重建（端口尽量沿用原来的）。
/// 锁屏 / 唤醒、Wi-Fi 重连之后调用。返回当前可用的监听端口，0 表示没起来。
FOUNDATION_EXPORT int YTPLocalProxyHeal(void);

/// 强制重建：每次回到前台无条件拆掉旧监听、绑回原端口再起 accept 线程。
/// 与 Heal 的区别：不依赖 SO_ACCEPTCONN 判断。内核有时保留了 LISTEN 态、
/// accept 却已经永久阻塞，Heal 会误判为「还活着」；强制重建不赌这个。
/// 已建立的 TCP 连接不受影响，只影响重建那一瞬间的**新**连接（几十毫秒）。
FOUNDATION_EXPORT int YTPLocalProxyRebuild(void);

/// 启动看护线程：每 6 秒确认一次监听还在，断了自动重建。
/// 只做一次判断，正常情况下不产生任何系统调用。
FOUNDATION_EXPORT void YTPLocalProxyWatchStart(void);

NS_ASSUME_NONNULL_END
