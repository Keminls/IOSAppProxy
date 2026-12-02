TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = YouTube

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YTProxy
YTProxy_FILES = Tweak.xm
YTProxy_CFLAGS = -fobjc-arc
YTProxy_FRAMEWORKS = UIKit Foundation QuartzCore
YTProxy_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk
