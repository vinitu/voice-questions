SWIFT ?= swift
# The Command Line Tools toolchain on the local Macs lacks the SwiftUI macro
# plugins that the macOS 27 SDK property wrappers require. When the bundled
# macOS 26 SDK is present, build against it; Xcode toolchains ignore this.
SWIFT_SDK := $(shell p=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk; test -d "$$p" && echo "$$p")
ifneq ($(SWIFT_SDK),)
SWIFT_ENV := SDKROOT=$(SWIFT_SDK)
endif
REVMUX ?= revmux
APP_BUNDLE := dist/Voice Questions.app
INSTALL_BIN_DIR ?= $(HOME)/.local/bin
INSTALL_APPLICATIONS_DIR ?= $(HOME)/Applications

.DEFAULT_GOAL := help
.PHONY: help build app install run test test-skill check review-config proto-app

help:
	@printf '%s\n' 'make build         Build the CLI and SwiftUI app' \
		'make app           Assemble and ad hoc sign the macOS app' \
		'make install       Install the CLI and app for the current user' \
		'make run           Open the app' \
		'make test          Run the CLI smoke checks' \
		'make test-skill    Validate the shared agent skill contract' \
		'make check         Check the CLI and signed app bundle' \
		'make review-config Print the resolved RevMux configuration'

build:
	$(SWIFT_ENV) $(SWIFT) build

app: build
	plutil -lint Resources/Info.plist
	xmllint --noout Resources/VoiceQuestions.sdef
	mkdir -p "$(APP_BUNDLE)/Contents/MacOS" "$(APP_BUNDLE)/Contents/Resources"
	cp "$$($(SWIFT) build --show-bin-path)/VoiceQuestions" "$(APP_BUNDLE)/Contents/MacOS/"
	cp Resources/Info.plist "$(APP_BUNDLE)/Contents/Info.plist"
	cp Resources/VoiceQuestions.sdef "$(APP_BUNDLE)/Contents/Resources/VoiceQuestions.sdef"
	codesign --force --sign - "$(APP_BUNDLE)"

install: app
	mkdir -p "$(INSTALL_BIN_DIR)" "$(INSTALL_APPLICATIONS_DIR)"
	cp "$$($(SWIFT_ENV) $(SWIFT) build --show-bin-path)/voice-questions" "$(INSTALL_BIN_DIR)/voice-questions"
	ditto "$(APP_BUNDLE)" "$(INSTALL_APPLICATIONS_DIR)/Voice Questions.app"
	codesign --verify --strict "$(INSTALL_APPLICATIONS_DIR)/Voice Questions.app"
	@printf 'CLI: %s\nApp: %s\n' \
		"$(INSTALL_BIN_DIR)/voice-questions" \
		"$(INSTALL_APPLICATIONS_DIR)/Voice Questions.app"

run: app
	open "$(APP_BUNDLE)"

# One-command acceptance battery: opens the signed app with the synthetic
# 30-question fixture and waits for the submission. The CLI prints the session
# id and the output path; a quit mid-battery is resumed with
# `voice-questions resume <id>`.
# Battery: N ?= 30 questions (make acceptance N=5 for a short run).
N ?= 30
acceptance: app
	$(SWIFT_ENV) $(SWIFT) build --show-bin-path >/dev/null
	@mkdir -p "$(HOME)/.config/VoiceQuestions"
	# battery fixture outside the checkout: first N questions, fresh session id
	python3 -c "import json,uuid,os; home=os.environ['HOME']; d=json.load(open('$(CURDIR)/Examples/acceptance-30.json')); d['questions']=d['questions'][:$(N)]; d['session_id']=str(uuid.uuid4()); json.dump(d, open(home+'/.config/VoiceQuestions/battery.json','w'), ensure_ascii=False, indent=2)"
	"$$($(SWIFT_ENV) $(SWIFT) build --show-bin-path)/voice-questions" run \
		--input "$(HOME)/.config/VoiceQuestions/battery.json" \
		--output "$(HOME)/Desktop/voice-questions-acceptance.json" \
		--timeout 5400
	@printf 'Acceptance result: %s\n' "$(HOME)/Desktop/voice-questions-acceptance.json"

PROTO_APP_BUNDLE := dist/Prototype.app

proto-app: build
	plutil -lint Resources/Prototype-Info.plist
	mkdir -p "$(PROTO_APP_BUNDLE)/Contents/MacOS"
	cp "$$($(SWIFT_ENV) $(SWIFT) build --show-bin-path)/voice-questions-prototype" "$(PROTO_APP_BUNDLE)/Contents/MacOS/"
	cp Resources/Prototype-Info.plist "$(PROTO_APP_BUNDLE)/Contents/Info.plist"
	codesign --force --sign - "$(PROTO_APP_BUNDLE)"

test: build test-skill
	@set -eu; \
		cli="$$($(SWIFT) build --show-bin-path)/voice-questions"; \
		version="$$(plutil -extract CFBundleShortVersionString raw Resources/Info.plist)"; \
		"$$cli" --help | grep -F 'Usage: voice-questions'; \
		test "$$("$$cli" --version)" = "voice-questions $$version"; \
	$(SWIFT_ENV) $(SWIFT) run VoiceQuestionsTestRunner; \
	$(SWIFT_ENV) $(SWIFT) run VoiceQuestionsAppTestRunner; \
		exit_code=0; "$$cli" unknown >/dev/null 2>&1 || exit_code=$$?; \
		test "$$exit_code" -eq 64; \
	scripts/integration-test.sh "$$cli"

test-skill:
	scripts/skill-contract-test.sh

check: app test
	codesign --verify --strict --verbose=2 "$(APP_BUNDLE)"

review-config:
	@$(REVMUX) config
