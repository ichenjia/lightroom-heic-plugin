PLUGIN      := HEICLive.lrplugin
TOOL_SRC    := tools/heictool/heictool.swift
TOOL_BIN    := $(PLUGIN)/bin/heictool
BUILD       := build
FIXTURES    := $(BUILD)/fixtures
LR_MODULES  := $(HOME)/Library/Application Support/Adobe/Lightroom/Modules
SWIFTFLAGS  := -O -parse-as-library -swift-version 5

.PHONY: all build fixtures test test-tool test-lua install clean

all: build

build: $(TOOL_BIN)

# Universal binary so the plugin runs on Apple Silicon and Intel Macs.
$(TOOL_BIN): $(TOOL_SRC)
	@mkdir -p $(BUILD) $(dir $@)
	swiftc $(SWIFTFLAGS) -target arm64-apple-macos12.0  -o $(BUILD)/heictool-arm64  $<
	swiftc $(SWIFTFLAGS) -target x86_64-apple-macos12.0 -o $(BUILD)/heictool-x86_64 $<
	lipo -create -output $@ $(BUILD)/heictool-arm64 $(BUILD)/heictool-x86_64
	codesign --force --sign - $@

$(BUILD)/make_fixtures: tests/fixtures/make_fixtures.swift
	@mkdir -p $(BUILD)
	swiftc $(SWIFTFLAGS) -o $@ $<

fixtures: $(BUILD)/make_fixtures
	rm -rf $(FIXTURES) && mkdir -p $(FIXTURES)
	$(BUILD)/make_fixtures $(FIXTURES)

test: build fixtures test-tool test-lua

test-tool:
	HEICTOOL=$(abspath $(TOOL_BIN)) FIXTURES=$(abspath $(FIXTURES)) python3 -m unittest discover -s tests/tool -v

test-lua:
	cd tests/lua && HEICTOOL=$(abspath $(TOOL_BIN)) FIXTURES=$(abspath $(FIXTURES)) luajit run.lua

install: build
	mkdir -p "$(LR_MODULES)"
	rm -rf "$(LR_MODULES)/$(PLUGIN)"
	cp -R $(PLUGIN) "$(LR_MODULES)/"
	@echo "Installed to $(LR_MODULES)/$(PLUGIN) — restart Lightroom Classic."

clean:
	rm -rf $(BUILD) $(TOOL_BIN)
