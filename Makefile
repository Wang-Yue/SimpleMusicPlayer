MODE ?= release

ifeq ($(MODE),release)
	SWIFT_FLAGS = -c release
	BUILD_DIR = release
else
	SWIFT_FLAGS = -c debug
	BUILD_DIR = debug
endif

APP_NAME = Simple Music Player
APP_BUNDLE = $(APP_NAME).app
CONTENTS = $(APP_BUNDLE)/Contents
MACOS = $(CONTENTS)/MacOS
RESOURCES = $(CONTENTS)/Resources
EXECUTABLE_NAME = simple-music-player
EXECUTABLE = .build/$(BUILD_DIR)/$(EXECUTABLE_NAME)
SOURCE_FILES := $(shell find Sources -type f)

.PHONY: all build app run install clean test help

all: app

$(EXECUTABLE): $(SOURCE_FILES) Package.swift
	swift build $(SWIFT_FLAGS)

build: $(EXECUTABLE)
	@echo "Build complete: $(EXECUTABLE)"

app: build
	mkdir -p "$(MACOS)" "$(RESOURCES)"
	cp "$(EXECUTABLE)" "$(MACOS)/$(EXECUTABLE_NAME)"
	cp Info.plist "$(CONTENTS)/Info.plist"
	codesign --force --sign - "$(APP_BUNDLE)"
	@echo "App bundle created: $(APP_BUNDLE)"

run: app
	open "$(APP_BUNDLE)"

install: app
	ditto "$(APP_BUNDLE)" "/Applications/$(APP_BUNDLE)"

test:
	swift test

clean:
	rm -rf .build "$(APP_BUNDLE)"

help:
	@echo "Usage: make [target] [MODE=release|debug]"
	@echo "Targets: build app run install test clean"
