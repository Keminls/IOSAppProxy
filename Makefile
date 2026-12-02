TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = YouTube

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YTProxy

# fishhook 直接随仓库走（vendor 进来的），CI 不需要联网拉依赖
YTProxy_FILES = Tweak.xm \
                YTProxyConfig.m \
                YTPTunnel.m \
                YTPGestureController.m \
                YTProxySettingsViewController.m \
                fishhook/fishhook_wrapper.m

YTProxy_CFLAGS = -fobjc-arc \
                 -I. \
                 -I$(THEOS_PROJECT_DIR) \
                 -Ifishhook \
                 -Wno-deprecated-declarations \
                 -Wno-error

YTProxy_FRAMEWORKS = UIKit Foundation QuartzCore

# 注意：这里**不要**加 YTProxy_LIBRARIES = substrate。
# 一旦链上它，dylib 就多一条 libsubstrate.dylib 的加载依赖；
# 注入器只搬 dylib 不搬依赖时，dyld 找不到就直接闪退。
# 代码里已经改成运行时 dlopen/dlsym 探测 ElleKit / Substrate / libhooker。

include $(THEOS_MAKE_PATH)/tweak.mk
