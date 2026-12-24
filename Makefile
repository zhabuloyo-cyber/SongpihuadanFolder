# 怂皮花蛋的文件夹 - 自定义文件夹背景 - 怂皮花蛋
# 目标环境：Dopamine rootless / ElleKit / iOS 16.2
THEOS_PACKAGE_SCHEME = rootless

TARGET := iphone:clang:latest:12.0
TARGET_VERSION := 0.0.2

# SpringBoard 是 arm64e 进程，编译 fat binary 避免 incompatible architecture
ARCHS := arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SongpihuadanFolder
SongpihuadanFolder_FILES = Tweak.xm
SongpihuadanFolder_CFLAGS = -fobjc-arc
SongpihuadanFolder_FRAMEWORKS = UIKit AVFoundation QuartzCore ImageIO

include $(THEOS_MAKE_PATH)/tweak.mk

# Theos 的 rootless scheme 会强制把包架构设成 iphoneos-arm64，
# 但这台设备重新越狱后 dpkg 架构是 iphoneos-arm64e，必须在 include 之后覆盖。
override THEOS_PACKAGE_ARCH = iphoneos-arm64e

after-install::
	install.exec "killall -9 SpringBoard"
