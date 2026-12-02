//
//  YTPLog.h
//  启动检查点日志。dylib 一进构造函数就落盘，闪退后能直接看出死在哪一步。
//
//  日志位置按顺序尝试（第一个能写的就固定下来）：
//    1) ~/Library/Caches/IOSAppProxy.log        ← 正常沙盒 App 都走这条
//    2) ~/Documents/IOSAppProxy.log             ← Caches 不可写时退到这里
//    3) ~/IOSAppProxy.log                       ← 再退一步
//    4) <tmp>/IOSAppProxy.log
//    5) /var/mobile/Library/Caches/IOSAppProxy.log  ← 非沙盒（TrollStore 系统级）情况
//
//  同时：
//    · 用 NSLog 打一份（log stream / Console 能看到）
//    · 在内存里留一份最近 64KB，即使一个路径都写不进去，
//      设置界面「诊断 → 查看运行日志」也能看到内容
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 打开（截断重建）日志文件。可以重复调用，只有第一次成功生效。
FOUNDATION_EXPORT void YTPLogOpen(void);

/// 写一行日志，自动加时间戳、自动 flush。任意线程可调。
FOUNDATION_EXPORT void YTPLogLine(const char *format, ...) __attribute__((format(printf, 1, 2)));

/// 日志文件绝对路径；一个都没写成功时返回 nil
FOUNDATION_EXPORT NSString * _Nullable YTPLogFilePath(void);

/// 所有尝试过的路径 + 失败原因（给自检用）
FOUNDATION_EXPORT NSString *YTPLogPathAttempts(void);

/// 读取日志尾部（最多 maxBytes）；文件不可用时返回内存缓冲
FOUNDATION_EXPORT NSString *YTPLogTail(NSUInteger maxBytes);

/// 内存缓冲里的内容（最近 64KB），文件写不进去时兜底用
FOUNDATION_EXPORT NSString *YTPLogBufferText(void);

NS_ASSUME_NONNULL_END
