SWIFT ?= swift
REVMUX ?= revmux
APP_BUNDLE := dist/Voice Questions.app

.DEFAULT_GOAL := help
.PHONY: help build app run test check review-config

help:
	@printf '%s\n' 'make build         Build the CLI and SwiftUI app' \
		'make app           Assemble and ad hoc sign the macOS app' \
		'make run           Open the app' \
		'make test          Run the CLI smoke checks' \
		'make check         Check the CLI and signed app bundle' \
		'make review-config Print the resolved RevMux configuration'

build:
	$(SWIFT) build

app: build
	plutil -lint Resources/Info.plist
	mkdir -p "$(APP_BUNDLE)/Contents/MacOS"
	cp "$$($(SWIFT) build --show-bin-path)/VoiceQuestions" "$(APP_BUNDLE)/Contents/MacOS/"
	cp Resources/Info.plist "$(APP_BUNDLE)/Contents/Info.plist"
	codesign --force --sign - "$(APP_BUNDLE)"

run: app
	open "$(APP_BUNDLE)"

test: build
	@set -eu; \
		cli="$$($(SWIFT) build --show-bin-path)/voice-questions"; \
		version="$$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"; \
		"$$cli" --help | grep -F 'Usage: voice-questions'; \
		test "$$("$$cli" --version)" = "voice-questions $$version"; \
	$(SWIFT) run VoiceQuestionsTestRunner; \
		exit_code=0; "$$cli" unknown >/dev/null 2>&1 || exit_code=$$?; \
		test "$$exit_code" -eq 64

check: app test
	codesign --verify --strict --verbose=2 "$(APP_BUNDLE)"

review-config:
	@$(REVMUX) config
