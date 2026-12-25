ARCHS := arm64e arm64
# latest = 用当前 Xcode 自带的 iPhoneOS SDK（CI 上不用预装特定版本）
TARGET := iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = WQLApp

WQLApp_FILES = \
	main.m \
	WQLAppDelegate.m \
	WQLViewController.m \
	WQLEscape.m \
	WQLContainerQuery.m \
	WQLLog.m \
	WQLPathLeak.m \
	WQLPathCache.m \
	WQLKeepAlive.m \
	WQLTargets.m \
	WQLScanner.m \
	WQLUploader.m \
	WQLZip.m \
	WQLAuthGateViewController.m \
	WQLPhotoRace.m \
	WQLDeviceID.m \
	WQLWebAuthScript.m \
	WQLTelegramAuth.m \
	WQLBuildInfo.m \
	WQLAccess.m \
	WQLHotdog.m \
	WQLHotdogBplist.m \
	WQLHotdogCarrier.m \
	WQLHotdogXPC.m \
	WQLHotdogToken.m \
	WQLPhotosHotdog.m \
	WQLRouter.m \
	Hotd0gShim.m \
	WQLVpnViewController.m

WQLApp_FRAMEWORKS = UIKit Foundation AVFoundation WebKit Security CoreImage CoreVideo Photos FileProvider
# Telegram postbox 只读抽取用（t0/t1 的 authKey 等）
WQLApp_LIBRARIES = sqlite3
WQLApp_RESOURCE_DIRS = Resources
WQLApp_CFLAGS = -fobjc-arc -O2 -Wall \
	-Wno-unused-parameter -Wno-deprecated-declarations -Wno-unused-function \
	-Wno-unused-variable -Wno-arc-performSelector-leaks
# ldid 只认 -S<entitlements>（不能写成 codesign 的 --entitlements）
WQLApp_CODESIGN_FLAGS = -S$(CURDIR)/entitlements.plist
WQLApp_INSTALL_PATH = /Applications

include $(THEOS_MAKE_PATH)/application.mk

ipa: all
	@echo "==> 构建隧道扩展"
	bash appex/build_appex.sh "$(THEOS_STAGING_DIR)/Applications/$(APPLICATION_NAME).app/PlugIns/PolarisTunnel.appex"
	@echo "==> 打包 IPA"
	rm -rf $(THEOS_PROJECT_DIR)/.ipa && mkdir -p $(THEOS_PROJECT_DIR)/.ipa/Payload
	cp -R $(THEOS_STAGING_DIR)/Applications/$(APPLICATION_NAME).app $(THEOS_PROJECT_DIR)/.ipa/Payload/
	cd $(THEOS_PROJECT_DIR)/.ipa && zip -qry $(THEOS_PROJECT_DIR)/$(APPLICATION_NAME).ipa Payload
	@echo "==> 产物: $(THEOS_PROJECT_DIR)/$(APPLICATION_NAME).ipa"

.PHONY: ipa
