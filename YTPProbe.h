//
//  YTPProbe.h
//  后台自检：定期记一次计数器心跳，并做并发隧道探测。
//
//  为什么需要它：
//  很多 App 的流量完全不走 connect hook，所有请求都由 CFNetwork 用我们塞进去的
//  代理字典自己发。这条路上我们没有任何日志，用户只能描述「卡 → 突然通 → 又卡」。
//  所以要在进程内主动造几条连接，把「上游到底慢不慢、是不是一慢全慢」变成数字。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 构造函数里调一次即可（内部自己延迟启动，只在本进程跑一轮）。
FOUNDATION_EXPORT void YTPProbeStart(void);

/// 立刻跑一次端到端自检（真实 HTTPS 请求，带各阶段耗时）。
/// YTPProbeStart 会在启动 3 秒后自动调一次；设置界面也可以手动触发。
FOUNDATION_EXPORT void YTPProbeSelfTestNow(void);

/// 测速 + 出口信息：通过当前代理取一条纯文本 trace，回报
/// 「出口 IP · 地区 · 节点 · 往返耗时」。
///
/// 用中性服务（Cloudflare）而不是某个具体 App 的域名 —— 结论对所有 App 都成立。
/// 没有代理时会直连，报告里的出口就是本机出口。
FOUNDATION_EXPORT void YTPProbeFetchExitInfo(void (^ _Nullable completion)(NSString *summary));

NS_ASSUME_NONNULL_END
