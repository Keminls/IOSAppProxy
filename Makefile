TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = YouTube

include $(THEOS)/makefiles/common.mk

# 产物名 = 项目名：IOSAppProxy.dylib
TWEAK_NAME = IOSAppProxy

# 注意：fishhook/ 目录保留在仓库里只作参考，**不再参与编译**。
# 官方 fishhook 不支持 iOS 15+ 的 chained fixups，去扫 __la_symbol_ptr 的
# 间接符号表会越界，注入后在启动阶段直接 EXC_BAD_ACCESS。
# 现在的兜底方案在 Tweak.xm 里：vm_read_overwrite 安全扫 __got / __auth_got。
IOSAppProxy_FILES = Tweak.xm \
                    YTProxyConfig.m \
                    YTPHookConfig.m \
                    YTPTunnel.m \
                    YTPLocalProxy.m \
                    YTPSessionProxy.m \
                    YTPProbe.m \
                    YTPMediaRelay.m \
                    YTPLinkProbe.m \
                    YTPNotifier.m \
                    YTPLog.m \
                    YTPGestureController.m \
                    YTProxySettingsViewController.m

# 优化等级：Theos 的 tweak.mk 会固定追加 -O2，实测 OPTIMFLAGS=-Os /
# IOSAppProxy_CFLAGS 里的 -Os 都被覆盖，对最终体积无影响，故不在此设置。
# __text 约 105KB，文件 272KB 的大头是 ObjC 元数据与段对齐，非编译器选项可调。

# 体积：链接期的 -Wl,-x 会被 Theos 的链接顺序吃掉（实测无效），
# 真正生效的是 scripts/collect-artifacts.sh 里对最终切片执行 strip -x。

IOSAppProxy_CFLAGS = -fobjc-arc \
                     -I. \
                     -I$(THEOS_PROJECT_DIR) \
                     -Wno-deprecated-declarations \
                     -Wno-error

# SystemConfiguration：网络波动监控（SCNetworkReachability），代理地址通了立刻复查
IOSAppProxy_FRAMEWORKS = UIKit Foundation QuartzCore UserNotifications AVFoundation SystemConfiguration

# 安全模式：完全不 hook，只加载设置界面。
# 用来二分定位闪退——安全模式也闪退，就说明问题在注入 / 签名，不在代码。
ifeq ($(SAFE_MODE),1)
IOSAppProxy_CFLAGS += -DYTP_SAFE_MODE=1
endif

# 注意：这里**不要**加 IOSAppProxy_LIBRARIES = substrate。
# 一旦链上它，dylib 就多一条 libsubstrate.dylib 的加载依赖；
# 注入器只搬 dylib 不搬依赖时，dyld 找不到就直接闪退。
# 代码里已经改成运行时 dlopen/dlsym 探测 ElleKit / Substrate / libhooker。

include $(THEOS_MAKE_PATH)/tweak.mk
