//
//  YTPProbe.h
//  后台自检：定期记一次计数器心跳，并做并发隧道探测。
//
//  为什么需要它：
//  X 这类 App 的流量完全不走 connect hook（槽位替换了 24 处，conn 命中 0 次），
//  所有请求都由 CFNetwork 用我们塞进去的代理字典自己发。这条路上我们没有任何
//  日志，用户只能描述「卡 → 突然通 → 又卡」。所以要在进程内主动造几条连接，
//  把「上游到底慢不慢、是不是一慢全慢」变成可量化的数字。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 构造函数里调一次即可（内部自己延迟启动，只在本进程跑一轮）。
FOUNDATION_EXPORT void YTPProbeStart(void);

/// 立刻跑一次端到端自检（真实 HTTPS 请求，带各阶段耗时）。
/// YTPProbeStart 会在启动 3 秒后自动调一次；设置界面也可以手动触发。
FOUNDATION_EXPORT void YTPProbeSelfTestNow(void);

NS_ASSUME_NONNULL_END
