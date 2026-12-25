CONFIGURATION ?= debug
SCENE ?= tasks
SHOT ?= after
SIMULATOR_UDID ?=

.PHONY: help build run lint test ios ios-run ipa release clean ios-ui ios-test ios-ui-test ios-shot ios-ui-clean ios-scene
help:
	@echo 'make build/run       Build or launch the Mac app (CONFIGURATION=debug|release)'
	@echo 'make test            Run core workflow tests'
	@echo 'make quality         Evaluate local Whisper on FLEURS (MODEL=<installed model ID>, LEVEL_SPEECH=1 for experimental gain)'
	@echo 'make lint            Check Swift module boundaries'
	@echo 'make ios/ios-run     Build or launch the iPhone 17 Simulator (SIMULATOR_UDID=...)'
	@echo 'make ios-ui          Build and reset the iPhone 17 preview (SCENE=tasks, see docs/ios-ui.md)'
	@echo 'make ios-scene       Reset and open a scene without rebuilding'
	@echo 'make ios-shot        Add the current screen to the gallery (SCENE=tasks SHOT=before|after)'
	@echo 'make ios-test        Run iOS unit and UI tests (IOS_TEST_SCOPE=unit for unit tests only)'
	@echo 'make ios-ui-test     Run native UI tests on a fresh test app'
	@echo 'make ios-ui-clean    Uninstall preview and remove UI output and simulator build products'
	@echo 'make ipa             Build an unsigned iOS Release IPA'
	@echo 'make release         Build versioned Mac ZIP, iOS IPA and checksums'
	@echo 'make clean           Remove local build products and indexes, keeping dependencies and dist/'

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
	python3 Tests/Distribution/test_altstore.py
	swift test --no-parallel --filter 'VoxlineCoreTests|VoxlineMediaTests|VoxlineTranslationTests|VoxlineWorkflowTests|VoxlineAppTests|VoxlineWhisperKitTests'
ios:
	Scripts/build-ios.sh simulator $(CONFIGURATION)
ios-run:
	Scripts/compile_and_run_ios.sh "$(SIMULATOR_UDID)" $(CONFIGURATION)
ios-ui ios-scene ios-test ios-ui-test ios-shot ios-ui-clean:
	@Scripts/compile_and_run_ios.sh "$(SIMULATOR_UDID)" debug "$@" "$(SCENE)" "$(SHOT)"
ipa:
	Scripts/build-ios-ipa.sh release
release:
	Scripts/build-release.sh all

.PHONY: quality
VOXLINE_MODEL_DIRECTORY ?= $(HOME)/Library/Containers/dev.voxline.app/Data/Library/Application Support/Voxline/Models
quality:
	VOXLINE_QUALITY=1 VOXLINE_LEVEL_SPEECH="$(LEVEL_SPEECH)" VOXLINE_MODEL_DIRECTORY="$(VOXLINE_MODEL_DIRECTORY)" VOXLINE_QUALITY_MODEL="$(MODEL)" swift test --filter localSpeechQuality
