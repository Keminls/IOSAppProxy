//
//  YTPMediaProbe.h
//  媒体探针（只观察，不改行为）。
//
//  为什么需要它：
//  1.8.1 的日志给出了一个很硬的结论 —— 我们把系统代理指向自己的监听端口
//  127.0.0.1:55565，CFNetworkCopySystemProxySettings 也来问了 14 次，
//  但**一条连接都没进来**（隧道累计=0）。说明这个函数的返回值并不是
//  CFNetwork 做代理决策时用的入口，改它没用。
//
//  于是问题变成：视频的网络 I/O 到底发生在哪一层？
//    · AVURLAsset / AVPlayerItem 被创建，且 URL 指向 video.twimg.com
//      → 是 AVFoundation 在本进程加载，可以用 AVAssetResourceLoader 接管；
//    · 完全没有 AVAsset 创建，但视频在播 → 加载发生在别的进程
//      （mediaplaybackd），进程内无解。
//
//  这一步只打日志、不动任何行为，风险为零，但能把方向定死。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 安装媒体探针。构造函数里调一次即可；代理未启用时它什么都不做。
FOUNDATION_EXPORT void YTPMediaProbeInstall(void);

/// 已观察到的 AVAsset / AVPlayerItem 创建次数、NSURLSession 视频请求次数。
FOUNDATION_EXPORT int YTPMediaAssetCount(void);
FOUNDATION_EXPORT int YTPMediaSessionCount(void);

NS_ASSUME_NONNULL_END
