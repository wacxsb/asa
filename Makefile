# Makefile - SuperFudai dylib 编译
# 产物: SuperFudai.dylib (arm64 iOS), 注入抖音用
# 环境: GitHub Actions macOS runner / 本地 Xcode

PROJ_NAME     = SuperFudai
SOURCE        = $(PROJ_NAME).m
DYLIB_OUT     = $(PROJ_NAME).dylib
TEMP_DIR      = .build

ARCH          = arm64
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
    -dynamiclib \
    -fPIC \
    -fobjc-arc \
    -fblocks \
    -O2 \
    -Wall \
    -Wno-unused-function \
    -Wno-unused-variable

LDFLAGS       = \
    -arch $(ARCH) \
    -isysroot $(SDK_PATH) \
    -miphoneos-version-min=$(DEPLOYMENT) \
    -dynamiclib \
    -install_name @executable_path/Frameworks/$(DYLIB_OUT) \
    -framework Foundation \
    -framework UIKit \
    -framework CoreFoundation

.PHONY: all build strip sign verify install clean debug

all: build

build: $(TEMP_DIR) $(DYLIB_OUT)
	@echo "[OK] 编译完成: $(DYLIB_OUT)"

$(TEMP_DIR):
	@mkdir -p $(TEMP_DIR)

$(DYLIB_OUT): $(SOURCE) $(TEMP_DIR)
	@echo "[>>] 编译 $(SOURCE) -> $(DYLIB_OUT) (arm64)..."
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $(SOURCE)
	@echo "[OK] dylib 已生成"

strip: $(DYLIB_OUT)
	@echo "[>>] 移除调试符号..."
	$(STRIP) -x $(DYLIB_OUT)

sign: $(DYLIB_OUT)
	@echo "[>>] ad-hoc 签名..."
	$(CODESIGN) -s - --force $(DYLIB_OUT)

verify: $(DYLIB_OUT)
	@echo "[>>] 验证..."
	@file $(DYLIB_OUT)
	@lipo -info $(DYLIB_OUT)
	@otool -L $(DYLIB_OUT)

install: build strip sign verify
	@echo "[OK] $(DYLIB_OUT) 就绪，可注入"

clean:
	@rm -rf $(TEMP_DIR) $(DYLIB_OUT)

debug: CFLAGS += -g -DDEBUG
debug: clean build
	@echo "[OK] 调试版完成"
