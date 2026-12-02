//
//  YTPLog.h
//  启动检查点日志。dylib 一进构造函数就落盘，闪退后能直接看出死在哪一步。
//  日志位置：<App 沙盒>/Library/Caches/ytproxy.log，同时用 NSLog 打一份。
//
//  读日志的三种办法：
//   1) 设置界面 →「诊断」→「查看运行日志」，可直接复制
//   2) Filza 打开 /var/mobile/Containers/Data/Application/<App 的 UUID>/Library/Caches/ytproxy.log
//   3) Mac 上 Console.app 过滤 YTProxy
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 打开（截断重建）日志文件。可以重复调用，只有第一次生效。
FOUNDATION_EXPORT void YTPLogOpen(void);

/// 写一行日志，自动加时间戳、自动 flush。任意线程可调。
FOUNDATION_EXPORT void YTPLogLine(const char *format, ...) NS_FORMAT_FUNCTION(1, 2);

/// 日志文件绝对路径；拿不到时返回 nil
FOUNDATION_EXPORT NSString * _Nullable YTPLogFilePath(void);

/// 读取日志尾部（最多 maxBytes），给界面展示用
FOUNDATION_EXPORT NSString *YTPLogTail(NSUInteger maxBytes);

NS_ASSUME_NONNULL_END
