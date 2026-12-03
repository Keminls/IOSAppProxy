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

/// 写一行「基本」档日志，自动加时间戳、自动 flush。任意线程可调。
///
/// 等级为「无」时直接返回（连文件都不开）。这一档只放启动骨架和失败/异常，
/// 正常请求的流水账请用 YTPLogDebug*。
///
/// 注意：这是 **printf 语义**，最终走 vsnprintf。`%@` 在这里不成立——
/// vsnprintf 不认它，会原样打出 `@` 并且不吃掉那个参数，后面的参数全部错位
/// （v1.9.0 的 `video:` 行就是这么变成 `@ @@ · @` 的）。要打 NSString 用
/// YTPLogText()。
FOUNDATION_EXPORT void YTPLogLine(const char *format, ...) __attribute__((format(printf, 1, 2)));

/// 写一行日志，支持 `%@` / `%ld` 等 NSString 风格格式符。
///
/// 内部先用 +[NSString initWithFormat:arguments:] 拼成字符串再落盘，
/// 所以可以放心写 `YTPLogText(@"video: 转发 %@ · HTTP %ld", host, (long)status)`。
/// 代价是一次 NSString 分配，只用在需要打对象的日志上。
FOUNDATION_EXPORT void YTPLogText(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

/// 日志等级。只有一个开关太粗：用户要的是「出了事能看到骨架，
/// 平时一条都不写」，中间那档才是日常。
typedef NS_ENUM(int, YTPLogLevel) {
    YTPLogLevelNone  = 0,   ///< 无：不写文件、不打 NSLog，进程里一行日志都没有
    YTPLogLevelBasic = 1,   ///< 基本：启动骨架 + 失败/异常，正常请求一律不记
    YTPLogLevelFull  = 2,   ///< 完整：再加请求级明细（转发、清单、扫描、心跳、自检）
};

/// 切换等级。默认「基本」。降级到「无」时这一行本身也不写。
FOUNDATION_EXPORT void YTPLogSetLevel(YTPLogLevel level);
FOUNDATION_EXPORT YTPLogLevel YTPLogCurrentLevel(void);
FOUNDATION_EXPORT NSString *YTPLogLevelName(YTPLogLevel level);

/// 请求级日志（只有「完整」才输出）。printf 语义，不支持 %@。
///
/// 归一原则：**正常路径静默，异常才出声**。心跳、逐条转发、镜像扫描这些
/// 只在排查时有用，全放这一档；等级不足时连格式化都不做。
FOUNDATION_EXPORT void YTPLogDebug(const char *format, ...) __attribute__((format(printf, 1, 2)));

/// 请求级日志，支持 %@。
FOUNDATION_EXPORT void YTPLogDebugText(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

/// 日志文件绝对路径；一个都没写成功时返回 nil
FOUNDATION_EXPORT NSString * _Nullable YTPLogFilePath(void);

/// 所有尝试过的路径 + 失败原因（给自检用）
FOUNDATION_EXPORT NSString *YTPLogPathAttempts(void);

/// 读取日志尾部（最多 maxBytes）；文件不可用时返回内存缓冲
FOUNDATION_EXPORT NSString *YTPLogTail(NSUInteger maxBytes);

/// 内存缓冲里的内容（最近 64KB），文件写不进去时兜底用
FOUNDATION_EXPORT NSString *YTPLogBufferText(void);

/// 清空日志：截断文件、清内存缓冲，然后继续往同一个文件追加。
/// 不会丢掉「日志在哪」这个信息，路径不变。
FOUNDATION_EXPORT void YTPLogClear(void);

NS_ASSUME_NONNULL_END
