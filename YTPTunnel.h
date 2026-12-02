//
//  YTPTunnel.h
//  SOCKS5 隧道与地址工具：hook 侧和「测试连接」按钮共用同一套实现。
//

#import <Foundation/Foundation.h>

#include <netinet/in.h>
#include <sys/socket.h>

NS_ASSUME_NONNULL_BEGIN

/// 回环 / 内网 / 链路本地 / 组播，一律不走代理
FOUNDATION_EXPORT BOOL YTPAddressIsLocal(struct in_addr addr);

/// getaddrinfo 时登记 IP -> 域名，connect 时反查，好把域名交给代理解析
FOUNDATION_EXPORT void YTPRememberDomain(struct in_addr addr, const char *domain);
FOUNDATION_EXPORT BOOL YTPLookupDomain(struct in_addr addr, char *out, size_t outLen);

/// fd 必须已经连到代理服务器。成功返回 YES。
FOUNDATION_EXPORT BOOL YTPSocks5Handshake(int fd, const char *host, uint16_t port,
                                          NSString * _Nullable user, NSString * _Nullable pass);

/// 完整跑一次「连代理 + SOCKS5 握手到 targetHost」并返回给用户看的中文结果。
/// 内部会建自己的 socket，可在任意后台线程调用。
FOUNDATION_EXPORT NSString *YTPRunProxyTest(NSString *proxyHost, uint16_t proxyPort,
                                            NSString * _Nullable user, NSString * _Nullable pass,
                                            NSString *targetHost, uint16_t targetPort,
                                            NSTimeInterval timeout);

NS_ASSUME_NONNULL_END
