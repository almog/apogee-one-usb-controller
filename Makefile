BUILD_DIR := .build
APP_DIR := $(BUILD_DIR)/OneMaestro.app
APP_ZIP := $(BUILD_DIR)/OneMaestro.zip
OBJCFLAGS := -fobjc-arc -Wall -Wextra
SWIFTFLAGS := -O -parse-as-library -module-cache-path $(BUILD_DIR)/swift-module-cache
FRAMEWORKS := -framework Foundation -framework IOKit -framework IOUSBHost
COREAUDIO_FRAMEWORKS := -framework CoreAudio -framework CoreFoundation
ONE_CONTROL_FRAMEWORKS := -framework Foundation -framework IOKit -framework IOUSBHost -framework CoreAudio -framework CoreFoundation
APP_FRAMEWORKS := -framework SwiftUI -framework AppKit $(ONE_CONTROL_FRAMEWORKS)
LEVEL_HEADER := tools/one-control/ONELevelSession.h
LEVEL_OBJECT := $(BUILD_DIR)/ONELevelSession.o
LEVEL_FLAGS := -import-objc-header $(LEVEL_HEADER) -Xlinker -dead_strip

.PHONY: all clean probe coreaudio-probe one-control app sign-app package test

all: probe coreaudio-probe one-control

probe: $(BUILD_DIR)/apogee-one-probe

coreaudio-probe: $(BUILD_DIR)/coreaudio-probe

one-control: $(BUILD_DIR)/one-control

app: $(APP_DIR)/Contents/MacOS/OneMaestro

sign-app: app
	codesign --force --deep --sign - $(APP_DIR)

package: sign-app
	ditto -c -k --keepParent $(APP_DIR) $(APP_ZIP)

test: $(BUILD_DIR)/one-control-tests $(BUILD_DIR)/device-model-tests
	$(BUILD_DIR)/one-control-tests
	$(BUILD_DIR)/device-model-tests

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/apogee-one-probe: tools/apogee-one-probe/main.m | $(BUILD_DIR)
	clang $(OBJCFLAGS) $(FRAMEWORKS) $< -o $@

$(BUILD_DIR)/coreaudio-probe: tools/coreaudio-probe/main.c | $(BUILD_DIR)
	clang -Wall -Wextra $(COREAUDIO_FRAMEWORKS) $< -o $@

$(BUILD_DIR)/one-control: tools/one-control/main.m $(LEVEL_HEADER) | $(BUILD_DIR)
	clang $(OBJCFLAGS) $(ONE_CONTROL_FRAMEWORKS) $< -o $@

$(BUILD_DIR)/one-control-tests: tests/OneControlTests.m tools/one-control/main.m $(LEVEL_HEADER) | $(BUILD_DIR)
	clang $(OBJCFLAGS) $(ONE_CONTROL_FRAMEWORKS) $< -o $@

$(LEVEL_OBJECT): tools/one-control/main.m $(LEVEL_HEADER) | $(BUILD_DIR)
	clang $(OBJCFLAGS) -O2 -DONE_LEVELS_ONLY -c $< -o $@

$(BUILD_DIR)/device-model-tests: tests/DeviceModelTests.swift apps/OneMaestro/OneMaestroApp.swift $(LEVEL_OBJECT) | $(BUILD_DIR)
	swiftc $(SWIFTFLAGS) $(LEVEL_FLAGS) -D ONE_MAESTRO_TESTS $(APP_FRAMEWORKS) $^ -o $@

$(APP_DIR)/Contents/MacOS/OneMaestro: apps/OneMaestro/OneMaestroApp.swift apps/OneMaestro/Info.plist $(BUILD_DIR)/one-control $(LEVEL_OBJECT) | $(BUILD_DIR)
	mkdir -p $(APP_DIR)/Contents/MacOS $(APP_DIR)/Contents/Resources
	cp apps/OneMaestro/Info.plist $(APP_DIR)/Contents/Info.plist
	cp $(BUILD_DIR)/one-control $(APP_DIR)/Contents/Resources/one-control
	swiftc $(SWIFTFLAGS) $(LEVEL_FLAGS) $(APP_FRAMEWORKS) $< $(LEVEL_OBJECT) -o $@

clean:
	rm -rf $(BUILD_DIR)
