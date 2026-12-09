export THEOS_PACKAGE_SCHEME = rootless
TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = EdgePanel
EdgePanel_FILES = Tweak.x
EdgePanel_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
EdgePanel_FRAMEWORKS = UIKit

include $(THEOS_MAKE_PATH)/tweak.mk
SUBPROJECTS += edgepanelprefs
include $(THEOS_MAKE_PATH)/aggregate.mk
