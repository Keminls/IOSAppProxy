//
//  YTPMediaRelay.h
//  视频转发：把 AVFoundation 的媒体地址改写成 127.0.0.1 上的本地服务，
//  字节由插件用「带代理字典的 NSURLSession」拉回来再转给播放器。
//
//  为什么需要它（1.9.0 的出发点）：
//  帖子、图片、接口全都走 NSURLSession，代理字典一注入就好；只有视频不动。
//  因为连接代理字典只作用于 NSURLSession，而视频是 AVFoundation 自己的
//  网络栈：AVPlayer / AVURLAsset 取 m3u8 与分片时不看那个字典。
//  结果是同一份配置下「接口走代理、视频直连」，直连在国内必然失败 ——
//  现象就是「一切正常，只有视频转圈」。
//
//  1.8.2 的探针（IOSAppProxy-19.log）给出了硬证据：
//      media: AVURLAsset(类方法) → https://video.twimg.com/amplify_video/.../pl/xxx.m3u8
//  出现了 20 次，全部在本进程内 —— 说明改写 URL 这条路走得通，
//  同时说明「把系统代理指向自己」那条路走不通（被查询 14 次、0 连接进来）。
//
//  为什么不用 AVAssetResourceLoader：
//  隔壁 PerAppProxy 在 dev.22 / dev.23 试过两次，都失败。
//  dev.22：改写 34 次，回填成功 0、失败 0（回调一次都没被调用）；
//  dev.23：改写 57、接管 57、取数 0（delegate 挂上了，AVFoundation 一个字节
//  都不来要）。结论是这个 App 不用我们改写过的那个 asset 实例去加载媒体，
//  任何「自定义 scheme + resource loader」的方案都不会生效。
//  本地 HTTP 服务不依赖这一点：AVFoundation 对 http:// 是原生支持的。
//
//  为什么改整个 URL 而不是只改 scheme：
//  播放器要的是一个能播的地址。本地服务把原始地址编码进路径，
//  收到请求后自己用代理取流、按 Range 裁剪、把 m3u8 里的分片地址
//  再改写一遍，整条链路都在代理里。
//
//  v2.0 的两处改动（通用版）：
//  ① 判定不再只认 twimg / googlevideo 这类白名单，改成
//     「后缀 → 已知 CDN → 路径线索」三档，另有「全量改写」兜底，
//     所以同一份 dylib 也能拿去注入别的 App；
//  ② 转发改成流式：响应头一到就转给播放器，字节边收边发，
//     不再把整条响应读进内存（旧版 32 MiB 上限之外的文件直接播不了）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 安装改写（只 hook AVURLAsset 的两个公开 URL 入口，其余一律不动）。
/// 构造函数里同步调用一次；是否真的改写由配置里的「视频转发」开关决定，
/// 所以开关可以随时切换，不需要重启 App。
FOUNDATION_EXPORT void YTPMediaRelayInstall(void);

/// 本地媒体服务是否已启动 / 端口（未启动返回 0）。
FOUNDATION_EXPORT int YTPMediaRelayPort(void);

/// 统计：AVURLAsset 入口命中 / 实际改写 / 本地服务收到的请求 / 转发成功 / 失败。
FOUNDATION_EXPORT int YTPMediaRelayHookCount(void);
FOUNDATION_EXPORT int YTPMediaRelayRewriteCount(void);
FOUNDATION_EXPORT int YTPMediaRelayServeCount(void);
FOUNDATION_EXPORT int YTPMediaRelayOKCount(void);
FOUNDATION_EXPORT int YTPMediaRelayFailCount(void);
FOUNDATION_EXPORT int YTPMediaRelayPlaylistCount(void);

/// 最后一次失败的原因（HTTP 状态 / NSError code），给面板直接显示。
FOUNDATION_EXPORT NSString * _Nullable YTPMediaRelayLastFail(void);

/// 一行状态，如「127.0.0.1:51234 · 改写 12 · 转发 40 · 成功 39 · 失败 1」。
FOUNDATION_EXPORT NSString *YTPMediaRelayStatusLine(void);

NS_ASSUME_NONNULL_END
