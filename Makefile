CONFIGURATION ?= debug
SCENE ?= tasks
SHOT ?= after
SIMULATOR_UDID ?=

.PHONY: help build run lint test test-hardware preflight ios ios-run ipa release clean ios-ui ios-test ios-ui-test ios-shot ios-ui-clean ios-scene
help:
	@echo 'make build/run       Build or launch the Mac app (CONFIGURATION=debug|release)'
	@echo 'make test            Core tests (FILTER=SuiteName QUIET=1)'
	@echo 'make test-hardware   Native frame processing with installed Apple model'
	@echo 'make preflight       Local release checks and packages in tmp/preflight'
	@echo 'make benchmark       Run Release benchmarks (SUITE=all|video|workflow|download|playback|speech, RUNS=3)'
	@echo 'make lint            Check Swift module boundaries'
	@echo 'make ios/ios-run     Build or launch the iPhone 17e Simulator (SIMULATOR_UDID=...)'
	@echo 'make ios-ui          Build and reset the iPhone 17e preview (SCENE=tasks, see docs/ios-ui.md)'
	@echo 'make ios-scene       Reset and open a scene without rebuilding'
	@echo 'make ios-shot        Add the current screen to the gallery (SCENE=tasks SHOT=before|after)'
	@echo 'make ios-test        Run iOS unit and UI tests (IOS_TEST_SCOPE=unit for unit tests only)'
	@echo 'make ios-ui-test     Run native UI tests on a fresh test app'
	@echo 'make ios-ui-clean    Uninstall preview and remove UI output and simulator build products'
	@echo 'make ipa             Build an unsigned iOS Release IPA'
	@echo 'make release         Build versioned Mac ZIP, iOS IPA and checksums'
	@echo 'make clean           Remove local build products and indexes, keeping dependencies and dist/'

.PHONY: tinyasr
tinyasr:
	@Scripts/build-tinyasr.sh
lint benchmark build run ios ios-run ios-ui ios-test ios-ui-test ipa release: tinyasr

clean:
	Scripts/clean.sh
build:
	Scripts/build-app.sh $(CONFIGURATION)
run:
	Scripts/compile_and_run.sh $(CONFIGURATION)
lint:
	@toolchain=$$(dirname "$$(xcrun --find swift)"); \
	host="$$toolchain/../lib/swift/host"; \
	manifest=$$("$$toolchain/swift" package dump-package) && \
	printf '%s\n' "$$manifest" | \
	"$$toolchain/swift" -I "$$host" -L "$$host" -Xlinker -rpath -Xlinker "$$host" Scripts/check-module-boundaries.swift
test: lint
	@bash Scripts/test.sh mac
test-hardware:
	@$(MAKE) test VOXLINE_TEST_APPLE_SR=1 FILTER=SubtitleBurnInTests
preflight:
	@bash Scripts/preflight.sh
ios:
	Scripts/build-ios.sh simulator $(CONFIGURATION)
ios-run:
	Scripts/compile_and_run_ios.sh "$(SIMULATOR_UDID)" $(CONFIGURATION)
ios-test ios-ui-test:
	@bash Scripts/test.sh "$@" "$(SIMULATOR_UDID)"
ios-ui ios-scene ios-shot ios-ui-clean:
	@Scripts/compile_and_run_ios.sh "$(SIMULATOR_UDID)" debug "$@" "$(SCENE)" "$(SHOT)"
ipa:
	Scripts/build-ios-ipa.sh release
release:
	Scripts/build-release.sh all

.PHONY: benchmark
benchmark: export CONFIGURATION = release
benchmark: export VOXLINE_MODEL_DIRECTORY ?= $(HOME)/Library/Containers/dev.voxline.app/Data/Library/Application Support/Voxline/Models
benchmark:
	@python3 Scripts/benchmark.py
