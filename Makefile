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
    -framework CoreFoundation \
    -framework CoreGraphics \
    -framework IOKit
.PHONY: all build strip sign verify install clean debug

all: build

build: $(TEMP_DIR) $(DYLIB_OUT)
	@echo "[OK] build done: $(DYLIB_OUT)"

$(TEMP_DIR):
	@mkdir -p $(TEMP_DIR)

$(DYLIB_OUT): $(SOURCE) $(TEMP_DIR)
	@echo "[>>] compile $(SOURCE) -> $(DYLIB_OUT) (arm64)..."
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $(SOURCE)
	@echo "[OK] dylib built"

strip: $(DYLIB_OUT)
	@echo "[>>] strip symbols..."
	$(STRIP) -x $(DYLIB_OUT)

sign: $(DYLIB_OUT)
	@echo "[>>] ad-hoc sign..."
	$(CODESIGN) -s - --force $(DYLIB_OUT)

verify: $(DYLIB_OUT)
	@echo "[>>] verify..."
	@file $(DYLIB_OUT)
	@lipo -info $(DYLIB_OUT)
	@otool -L $(DYLIB_OUT)

install: build strip sign verify
	@echo "[OK] $(DYLIB_OUT) ready"

clean:
	@rm -rf $(TEMP_DIR) $(DYLIB_OUT)

debug: CFLAGS += -g -DDEBUG
debug: clean build
	@echo "[OK] debug build done"
