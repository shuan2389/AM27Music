TARGET := iphone:clang:latest:16.0
ARCHS := arm64e arm64
INSTALL_TARGET_PROCESSES = Music
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AM27Music
AM27Music_FILES = Tweak.m AM27Common.m AM27LiquidGlassBar.m
AM27Music_CFLAGS = -fobjc-arc -O2 -Wall -Wno-unused-function -Wno-deprecated-declarations
AM27Music_FRAMEWORKS = Foundation UIKit CoreImage AVFoundation MediaPlayer AVKit
AM27Music_LIBRARIES = substrate

# Build-host only: classic ld64 for a correct arm64e link (ld64.lld rejects arm64e __cfstring relocations).
ifneq ($(wildcard $(HOME)/ld64-957/bin/ld),)
AM27Music_LDFLAGS += -fuse-ld=$(HOME)/ld64-957/bin/ld
endif

include $(THEOS_MAKE_PATH)/tweak.mk

# M8: build the Settings preference bundle and stage it into the main package layout.
.PHONY: prefs
prefs:
	$(MAKE) -C Prefs
	rm -rf layout/Library/PreferenceBundles/AM27MusicPrefs.bundle
	mkdir -p layout/Library/PreferenceBundles
	cp -R Prefs/.theos/obj/debug/AM27MusicPrefs.bundle layout/Library/PreferenceBundles/

all:: prefs