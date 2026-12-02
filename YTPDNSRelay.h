//
//  YTPDNSRelay.h
//
//  ⚠️ v1.7.0：本机 DNS 中继整体停用，UDP 53 一律原样直连。
//
//  1.6.3~1.6.5 里它把 DNS 的 connect 改写成本机中继端口，但中继端口
//  从未收到过一条查询（日志里 "udp53 → 本机 DNS 中继" 与 "6 秒没收到
//  任何查询" 同时出现）。对已 connect 的 UDP socket，App 再带地址 sendto
//  会拿到 EISCONN，DNS 直接断掉 —— 表现就是「啥都打不开」。
//
//  参考实现 PerAppProxy 完全不碰 DNS 也能开首页：NSURLSession 的域名
//  解析走系统 mDNSResponder，Cronet 的 8.8.8.8 自检包通不通都不影响
//  首页 API（那批请求走 127.0.0.1:1082 的 CONNECT，域名在请求头里）。
//
//  实现存档在 YTPDNSRelay.m 的 #if 0 块里，保留供日后参考；对外三个
//  接口现在都是空实现（YTPDNSRewrite 永远返回 0）。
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
