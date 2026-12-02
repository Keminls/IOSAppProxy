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

NS_ASSUME_NONNULL_END
