PLUGIN      := HEICLive.lrplugin
CORE_SRC    := $(wildcard tools/core/*.swift)
TOOL_SRC    := $(CORE_SRC) tools/heictool/main.swift
TOOL_BIN    := $(PLUGIN)/bin/heictool
APP_SRC     := $(CORE_SRC) $(wildcard tools/selector/*.swift)
APP         := $(PLUGIN)/bin/LiveKeySelector.app
APP_BIN     := $(APP)/Contents/MacOS/LiveKeySelector
BUILD       := build
FIXTURES    := $(BUILD)/fixtures
LR_MODULES  := $(HOME)/Library/Application Support/Adobe/Lightroom/Modules
SWIFTFLAGS  := -O -parse-as-library -swift-version 5

.PHONY: all build app fixtures test test-tool test-lua test-selector bench quality-report eval-synthetic snapshots install clean

all: build

build: $(TOOL_BIN) $(APP_BIN)

app: $(APP_BIN)

# Companion app (macOS 13+), universal, ad-hoc signed. See docs/companion-app.md
# for Developer ID signing / notarisation when distributing.
$(APP_BIN): $(APP_SRC) tools/selector/bundle/Info.plist
	@mkdir -p $(BUILD) $(APP)/Contents/MacOS
	swiftc $(SWIFTFLAGS) -target arm64-apple-macos13.0  -o $(BUILD)/LiveKeySelector-arm64  $(APP_SRC)
	swiftc $(SWIFTFLAGS) -target x86_64-apple-macos13.0 -o $(BUILD)/LiveKeySelector-x86_64 $(APP_SRC)
	lipo -create -output $@ $(BUILD)/LiveKeySelector-arm64 $(BUILD)/LiveKeySelector-x86_64
	cp tools/selector/bundle/Info.plist $(APP)/Contents/Info.plist
	codesign --force --sign - $(APP)

# Universal binary so the plugin runs on Apple Silicon and Intel Macs.
$(TOOL_BIN): $(TOOL_SRC)
	@mkdir -p $(BUILD) $(dir $@)
	swiftc $(SWIFTFLAGS) -target arm64-apple-macos12.0  -o $(BUILD)/heictool-arm64  $(TOOL_SRC)
	swiftc $(SWIFTFLAGS) -target x86_64-apple-macos12.0 -o $(BUILD)/heictool-x86_64 $(TOOL_SRC)
	lipo -create -output $@ $(BUILD)/heictool-arm64 $(BUILD)/heictool-x86_64
	codesign --force --sign - $@

$(BUILD)/make_fixtures: $(wildcard tests/fixtures/*.swift)
	@mkdir -p $(BUILD)
	swiftc $(SWIFTFLAGS) -o $@ $^

fixtures: $(BUILD)/make_fixtures
	rm -rf $(FIXTURES) && mkdir -p $(FIXTURES)
	$(BUILD)/make_fixtures $(FIXTURES)

test: build fixtures test-tool test-selector test-lua

test-selector:
	SELECTOR=$(abspath $(APP_BIN)) HEICTOOL=$(abspath $(TOOL_BIN)) FIXTURES=$(abspath $(FIXTURES)) python3 -m unittest discover -s tests/selector -v

test-tool:
	HEICTOOL=$(abspath $(TOOL_BIN)) FIXTURES=$(abspath $(FIXTURES)) python3 -m unittest discover -s tests/tool -v

test-lua:
	cd tests/lua && HEICTOOL=$(abspath $(TOOL_BIN)) SELECTOR=$(abspath $(APP_BIN)) FIXTURES=$(abspath $(FIXTURES)) luajit run.lua

# --- Benchmarks & reports (numbers are measured on the machine that runs them) ---
BENCH_COUNT ?= 500

$(BUILD)/generator-vs-reader: $(CORE_SRC) tools/bench/GeneratorVsReader.swift
	swiftc $(SWIFTFLAGS) -o $@ $(CORE_SRC) tools/bench/GeneratorVsReader.swift

bench: build fixtures $(BUILD)/generator-vs-reader
	@mkdir -p docs/benchmarks
	$(BUILD)/make_fixtures --bench $(BUILD)/bench
	$(BUILD)/generator-vs-reader $(FIXTURES) $(BUILD)/bench/IMG_B001 > docs/benchmarks/generator-vs-reader.json
	$(TOOL_BIN) bench $(BUILD)/bench/IMG_B001.HEIC --seeks 30 > docs/benchmarks/single-sdr-1920x1440.json
	$(TOOL_BIN) bench $(BUILD)/bench/IMG_B002.HEIC --seeks 30 > docs/benchmarks/single-hlg-1920x1440.json
	HEICTOOL_FORCE_FACE_PASS=1 $(TOOL_BIN) bench $(BUILD)/bench/IMG_B001.HEIC --seeks 30 > docs/benchmarks/single-sdr-forced-face-pass.json
	python3 tools/bench/batch_bench.py --clip $(BUILD)/bench/IMG_B001 --count $(BENCH_COUNT) --out docs/benchmarks/batch-$(BENCH_COUNT).json

quality-report: build fixtures
	python3 tools/bench/quality_report.py --synthetic --out docs/benchmarks/quality-synthetic.md

eval-synthetic: build fixtures
	python3 tools/eval/make_synthetic_dataset.py $(BUILD)/eval-synthetic
	python3 tools/eval/evaluate.py --dataset $(BUILD)/eval-synthetic --out docs/benchmarks/eval-synthetic.json

snapshots: build fixtures
	python3 tools/bench/snapshots.py

install: build
	mkdir -p "$(LR_MODULES)"
	rm -rf "$(LR_MODULES)/$(PLUGIN)"
	cp -R $(PLUGIN) "$(LR_MODULES)/"
	@echo "Installed to $(LR_MODULES)/$(PLUGIN) — restart Lightroom Classic."

clean:
	rm -rf $(BUILD) $(TOOL_BIN) $(APP)
