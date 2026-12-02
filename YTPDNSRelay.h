//
//  YTPDNSRelay.h
//  本机 DNS 中继：把 App 发往公网 DNS 的 UDP 查询接到本机，再经代理用 TCP DNS 转发。
//
//  为什么需要它：Google 系 App（YouTube / Cronet）自带解析器，会直接往
//  8.8.8.8 发 UDP DNS，完全不经过系统的 mDNSResponder。手机上开了代理、
//  又是蜂窝网络时，这个包要么被丢、要么被污染，结果就是「接口全通但界面
//  一片骨架屏」—— 一个域名都解析不出来，请求根本发不出去。
//
//  做法：connect() 看到目标是「公网 DNS + UDP 53」时，把目的地址改写成
//  127.0.0.1:<本机端口>（IPv6 同理 ::1）。App 照旧发 UDP，我们在本机收下来，
//  把同样的报文用 DNS-over-TCP 送进代理（SOCKS5 / HTTP 都支持 TCP 到 53），
//  拿到应答再按原地址回给 App。App 的 socket 已经 connect 到本机端口，
//  所以回包的源地址天然对得上，不用改它任何一行逻辑。
//
//  兜底：代理那条路失败时，直接向 8.8.8.8 发一次普通 UDP 查询；两条都不通
//  就什么都不回（跟今天一样，App 自己超时）。
//

#import <Foundation/Foundation.h>

#include <stdint.h>
#include <sys/socket.h>

NS_ASSUME_NONNULL_BEGIN

/// 判断一个 UDP connect 目标是不是「公网 DNS」，是的话把地址改写成本机中继。
/// 返回 1 表示已改写（out/outLen 可用，直接拿去 connect 即可）；
/// 返回 0 表示不管这个地址，按原样直连。
FOUNDATION_EXPORT int YTPDNSRewrite(const struct sockaddr *addr,
                                    struct sockaddr_storage *out,
                                    socklen_t *outLen);

/// 中继统计（给设置界面用）
FOUNDATION_EXPORT int YTPDNSRelayTotal(void);
FOUNDATION_EXPORT int YTPDNSRelayOkCount(void);

NS_ASSUME_NONNULL_END
