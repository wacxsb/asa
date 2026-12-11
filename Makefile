# Makefile - SuperRedPacketAuto dylib 编译脚本
# 目标: 编译 arm64 dylib, 注入抖音 AwemeCore.framework
# 编译环境: GitHub Actions macOS runner / 本地 Xcode

PROJ_NAME     = SuperRedPacketAuto
SOURCE        = $(PROJ_NAME).m
DYLIB_OUT     = $(PROJ_NAME).dylib
TEMP_DIR      = .build

ARCH          = arm64
SDK           = iphoneos
DEPLOYMENT    = 14.0

XCODE_PATH    = $(shell xcode-select -p)
SDK_PATH      = $(XCODE_PATH)/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk
CC            = clang
STRIP         = strip
CODESIGN      = codesign

CFLAGS        = \
    -arch $(ARCH) \
    -isysroot $(SDK_PATH) \
    -miphoneos-version-min=$(DEPLOYMENT) \
    -shared \
    -fPIC \
    -fobjc-arc \
    -fmodules \
    -fmodules-cache-path=$(TEMP_DIR)/modules \
    -Wall \
    -O2

FRAMEWORKS    = \
    -framework UIKit \
    -framework Foundation \
    -framework CoreFoundation

LDFLAGS       = \
    -arch $(ARCH) \
    -isysroot $(SDK_PATH) \
    -miphoneos-version-min=$(DEPLOYMENT) \
    -shared \
    -install_name @executable_path/Frameworks/$(DYLIB_OUT) \
    -undefined dynamic_lookup \
    $(FRAMEWORKS)

.PHONY: all clean build strip sign verify install debug

all: build

build: $(TEMP_DIR) $(DYLIB_OUT)
	@echo "[✓] 编译完成: $(DYLIB_OUT)"

$(TEMP_DIR):
	@mkdir -p $(TEMP_DIR)
	@mkdir -p $(TEMP_DIR)/modules

$(DYLIB_OUT): $(SOURCE) $(TEMP_DIR)
	@echo "[→] 编译 $(SOURCE) → $(DYLIB_OUT) (arm64)..."
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $<
	@echo "[✓] dylib 已生成"

strip: $(DYLIB_OUT)
	@echo "[→] 移除调试符号..."
	$(STRIP) -x $(DYLIB_OUT)
	@echo "[✓] 已精简"

sign: $(DYLIB_OUT)
	@echo "[→] 签名 dylib..."
	$(CODESIGN) -s - $(DYLIB_OUT)
	@echo "[✓] 已签名 (ad-hoc)"

verify: $(DYLIB_OUT)
	@echo "[→] 验证 dylib..."
	@file $(DYLIB_OUT)
	@otool -L $(DYLIB_OUT)
	@echo "[✓] 验证完成"

install: build strip sign verify
	@echo "[✓] dylib 已就绪，可用于注入"

clean:
	@rm -rf $(TEMP_DIR) $(DYLIB_OUT)
	@echo "[✓] 清理完成"

debug: CFLAGS += -g -DDEBUG
debug: clean build
	@echo "[✓] 调试版本编译完成"
