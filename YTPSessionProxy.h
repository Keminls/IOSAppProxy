//
//  YTPSessionProxy.h
//  高层代理：把代理字典塞进 NSURLSessionConfiguration / CFNetwork。
//
//  为什么需要这一层：
//  YouTube 的首页 API、订阅列表、缩略图全部走 NSURLSession / CFNetwork。
//  这些请求在进程内**不经过我们 hook 的 connect**（CFNetwork 有自己的
//  连接池、自己的 socket 创建路径，且大量镜像用 chained fixups，导入槽位
//  根本换不上）。只在 C 层 connect 上打转，就会出现「隧道通了但首页空白」。
//
//  ObjC method swizzle 不依赖任何符号重绑定，100% 生效，也不需要
//  ElleKit / Substrate。这是参考实现 PerAppProxy 第一版就能开首页的原因。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 在构造函数里同步调用，越早越好（App 创建第一个 NSURLSession 之前）。
FOUNDATION_EXPORT void YTPSessionProxyInstall(void);

/// 会话层 swizzle 是否已安装（给设置界面显示状态用）
FOUNDATION_EXPORT BOOL YTPSessionProxyInstalled(void);

/// 当前配置对应的 CFNetwork 代理字典；代理关闭 / 配置无效时返回 nil。
/// 供 CFNetworkCopySystemProxySettings 的替换函数使用。
FOUNDATION_EXPORT NSDictionary * _Nullable YTPSessionProxyDictionary(void);

/// 忽略「Hook 范围」，只要代理本身启用且配置有效就返回字典。
/// 自检用：用户把范围改成关闭时字典是 nil，但仍然需要测「他填的代理通不通」。
FOUNDATION_EXPORT NSDictionary * _Nullable YTPSessionProxyDictionaryIgnoringScope(void);

/// 代理字典 getter 被读取的累计次数（CFNetwork 每建一条连接读一次）。
/// 用来看 App 是否在反复重建连接 —— 读次数异常高通常意味着连接复用失败。
FOUNDATION_EXPORT int YTPSessionProxyGetterReads(void);

/// 成功把代理字典写进 configuration 的累计次数（不等于建连次数）。
FOUNDATION_EXPORT int YTPSessionProxyInjectCount(void);

NS_ASSUME_NONNULL_END
