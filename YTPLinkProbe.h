//
//  YTPLinkProbe.h
//  外链探针：记录「App 把哪个链接交给了系统浏览器」。
//
//  这一层**不代理任何东西**，只负责把事实记下来。
//
//  为什么需要它：
//  iOS 上 App 里的网页有两种加载方式，代理效果完全不同 ——
//    · App 自己的 WKWebView / SFSafariViewController？
//      WKWebView 的渲染在 WebContent 进程，网络在 WebKit.Networking 进程；
//    · SFSafariViewController 整个跑在 com.apple.SafariViewService 进程里；
//    · "在 Safari 中打开" 跑在 com.apple.mobilesafari 进程里。
//  后两种都在**别的进程**，注入到宿主 App 的 dylib 一行代码都执行不到，
//  所以那部分流量一定不走本代理。这是进程边界，不是配置问题。
//
//  探针的作用：当用户说「这个页面代理没生效」时，日志里能直接看到
//  「ext: openURL 把 xxx 交给系统浏览器」，不用再猜是判定漏了还是进程边界。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT void YTPLinkProbeInstall(void);

/// 累计观察到的外链次数（给设置界面诊断用）
FOUNDATION_EXPORT int YTPLinkProbeCount(void);

NS_ASSUME_NONNULL_END
