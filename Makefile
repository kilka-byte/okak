export THEOS_PACKAGE_SCHEME = rootless
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = eptest
eptest_FILES = Tweak.x
eptest_CFLAGS = -fobjc-arc
eptest_FRAMEWORKS = AudioToolbox

include $(THEOS_MAKE_PATH)/tweak.mk
