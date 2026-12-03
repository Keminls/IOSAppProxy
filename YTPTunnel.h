//
//  YTPTunnel.h
//  SOCKS5 隧道与地址工具：hook 侧和「测试连接」按钮共用同一套实现。
//

#import <Foundation/Foundation.h>

#import "YTPHookConfig.h"

#include <netinet/in.h>
#include <sys/socket.h>

NS_ASSUME_NONNULL_BEGIN

/// 回环 / 内网 / 链路本地 / 组播，一律不走代理
FOUNDATION_EXPORT BOOL YTPAddressIsLocal(struct in_addr addr);

/// getaddrinfo 时登记 IP -> 域名，connect 时反查，好把域名交给代理解析
FOUNDATION_EXPORT void YTPRememberDomain(struct in_addr addr, const char *domain);
FOUNDATION_EXPORT BOOL YTPLookupDomain(struct in_addr addr, char *out, size_t outLen);

/// fd 必须已经连到代理服务器。成功返回 YES。
/// hook 里用这个版本：纯 C，不碰任何 ObjC 对象。
FOUNDATION_EXPORT BOOL YTPSocks5HandshakeC(int fd, const char *host, uint16_t port,
                                           const char * _Nullable user, const char * _Nullable pass);

/// 同上，ObjC 便利版本
FOUNDATION_EXPORT BOOL YTPSocks5Handshake(int fd, const char *host, uint16_t port,
                                          NSString * _Nullable user, NSString * _Nullable pass);

/// HTTP 代理的 CONNECT 隧道。fd 必须已经连到代理服务器。成功（2xx）返回 YES。
/// 只读到响应头的空行为止，不会把后面的 TLS 数据读进缓冲区。
FOUNDATION_EXPORT BOOL YTPHttpConnectHandshakeC(int fd, const char *host, uint16_t port,
                                                const char * _Nullable user, const char * _Nullable pass);

/// 按协议选路：SOCKS5 或 HTTP
FOUNDATION_EXPORT BOOL YTPHandshakeC(int fd, NSInteger proxyType, const char *host, uint16_t port,
                                     const char * _Nullable user, const char * _Nullable pass);

/// 完整跑一次「连代理 + SOCKS5 握手到 targetHost」并返回给用户看的中文结果。
/// 内部会建自己的 socket，可在任意后台线程调用。
FOUNDATION_EXPORT NSString *YTPRunProxyTest(NSString *proxyHost, uint16_t proxyPort,
                                            NSString * _Nullable user, NSString * _Nullable pass,
                                            NSInteger proxyType,
                                            NSString *targetHost, uint16_t targetPort,
                                            NSTimeInterval timeout);

/// 单次探测，「连代理 + 握手到 target」的纯数字版本，给并发探测用。
/// 返回耗时毫秒（>=0）；失败返回 -1，原因写进 errOut。
/// 全程直连（自动旁路自己的 hook），可在任意后台线程调用。
FOUNDATION_EXPORT double YTPProbeOnce(const char *proxyHost, uint16_t proxyPort,
                                      NSInteger proxyType,
                                      const char *targetHost, uint16_t targetPort,
                                      NSTimeInterval timeout,
                                      char * _Nullable errOut, size_t errCap);

NS_ASSUME_NONNULL_END
