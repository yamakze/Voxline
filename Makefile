CONFIGURATION ?= debug
SIMULATOR_UDID ?=

.PHONY: help build run lint test ios ios-run ipa release clean
help:
	@echo 'make build/run       Build or launch the Mac app (CONFIGURATION=debug|release)'
	@echo 'make test            Run core workflow tests'
	@echo 'make lint            Check Swift module boundaries'
	@echo 'make ios/ios-run     Build or launch the iPhone 17 Pro Simulator (SIMULATOR_UDID=...)'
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
ipa:
	Scripts/build-ios-ipa.sh release
release:
	Scripts/build-release.sh all
