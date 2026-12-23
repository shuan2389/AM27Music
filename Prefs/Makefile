TARGET := iphone:clang:latest:16.0
ARCHS := arm64e arm64
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AM27MusicPrefs
AM27MusicPrefs_FILES = AM27MusicRootListController.m
AM27MusicPrefs_FRAMEWORKS = Foundation UIKit
AM27MusicPrefs_PRIVATE_FRAMEWORKS = Preferences
AM27MusicPrefs_INSTALL_PATH = /Library/PreferenceBundles
AM27MusicPrefs_CFLAGS = -fobjc-arc -O2 -Wall -Wno-deprecated-declarations

# Build-host only: classic ld64 for correct arm64e linking (ld64.lld rejects arm64e __cfstring relocations).
ifneq ($(wildcard $(HOME)/ld64-957/bin/ld),)
AM27MusicPrefs_LDFLAGS += -fuse-ld=$(HOME)/ld64-957/bin/ld
endif

include $(THEOS_MAKE_PATH)/bundle.mk
