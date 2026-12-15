# Pipeline Island — build the .app bundle around the SPM binary.
# Staying on SPM (not an Xcode project) so contributors can `git clone && make`.

BINARY   := PipelineIsland
CONFIG   ?= debug
SCRATCH_PATH ?= .build
SIGN_APP ?= 1
BUILDDIR := $(SCRATCH_PATH)/$(CONFIG)
APP      := $(BUILDDIR)/$(BINARY).app
CONTENTS := $(APP)/Contents

# The macOS 27 Command Line Tools SDK uses SwiftUI macros that its toolchain
# does not supply. Use the installed macOS 26 SDK with SwiftPM's native builder.
DEVELOPER_PATH := $(shell xcode-select -p 2>/dev/null)
ifeq ($(notdir $(DEVELOPER_PATH)),CommandLineTools)
ifeq ($(shell xcrun --sdk macosx --show-sdk-version | cut -d. -f1),27)
ifeq ($(wildcard $(DEVELOPER_PATH)/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib),)
ifneq ($(wildcard $(DEVELOPER_PATH)/SDKs/MacOSX26.sdk),)
SWIFT_FLAGS := --build-system native --sdk "$(DEVELOPER_PATH)/SDKs/MacOSX26.sdk"
TEST_FRAMEWORKS := $(DEVELOPER_PATH)/Library/Developer/Frameworks
TEST_FLAGS := -Xswiftc -F$(TEST_FRAMEWORKS) \
              -Xswiftc -plugin-path -Xswiftc $(DEVELOPER_PATH)/usr/lib/swift/host/plugins/testing \
              -Xlinker -rpath -Xlinker $(TEST_FRAMEWORKS)
endif
endif
endif
endif
SWIFT_BUILD = swift build $(SWIFT_FLAGS) --scratch-path "$(SCRATCH_PATH)" -c $(CONFIG)

.PHONY: all build test app run clean demo demo-notch verify verify-ui spikes spikes-offline demo-media icon signing-identity

all: app

build:
	$(SWIFT_BUILD)

test:
	swift test $(SWIFT_FLAGS) $(TEST_FLAGS) --scratch-path "$(SCRATCH_PATH)" -c $(CONFIG) --disable-xctest

# Assemble a minimal LSUIElement app bundle around the built executable.
app: build
	@rm -rf "$(APP)"
	@mkdir -p "$(CONTENTS)/MacOS" "$(CONTENTS)/Resources"
	@bin_dir="$$($(SWIFT_BUILD) --show-bin-path)" && \
		cp "$$bin_dir/$(BINARY)" "$(CONTENTS)/MacOS/$(BINARY)"
	@cp Resources/Info.plist "$(CONTENTS)/Info.plist"
	@if [ -f Resources/AppIcon.icns ]; then cp Resources/AppIcon.icns "$(CONTENTS)/Resources/AppIcon.icns"; fi
	@echo "APPL????" > "$(CONTENTS)/PkgInfo"
	@# Sign with the local self-signed identity when it exists, else ad-hoc.
	@# This matters for the Keychain: an ad-hoc signature's designated
	@# requirement is the binary's cdhash, which changes on EVERY rebuild, so
	@# macOS treats each build as a new app and re-prompts for the password.
	@# A certificate-based requirement is stable. See scripts/create-signing-identity.sh
	@if [ "$(SIGN_APP)" = 0 ]; then \
		:; \
	elif security find-certificate -c "Pipeline Island Dev" >/dev/null 2>&1; then \
		codesign --force --sign "Pipeline Island Dev" --identifier "com.pipelineisland.app" "$(APP)" 2>/dev/null \
			&& echo "  signed with 'Pipeline Island Dev' (stable identity)"; \
	else \
		codesign --force --sign - "$(APP)" 2>/dev/null \
			&& echo "  ad-hoc signed - run 'make signing-identity' to stop keychain prompts"; \
	fi
	@echo "built $(APP)"

run: app
	open "$(APP)"

# Scripted fake pipelines — no GitLab calls, no keychain, no real CI minutes.
# Loops: success run -> island exits -> failing run -> exits -> repeat.
demo: build
	@pkill -f PipelineIsland 2>/dev/null || true
	@bin_dir="$$($(SWIFT_BUILD) --show-bin-path)" && "$$bin_dir/$(BINARY)" --demo

# Demo with a SIMULATED MacBook notch (190x32pt), so the notched layout can be
# worked on with the laptop lid closed.
demo-notch: build
	@pkill -f PipelineIsland 2>/dev/null || true
	@bin_dir="$$($(SWIFT_BUILD) --show-bin-path)" && "$$bin_dir/$(BINARY)" --demo-notch

# Token/auth CLI commands. `watch` was the pre-UI harness and is now `run`.
verify: build
	@bin_dir="$$($(SWIFT_BUILD) --show-bin-path)" && "$$bin_dir/$(BINARY)" verify

# Stand the real panel up, print its measured frame, exit non-zero if no window
# with non-zero bounds ever appears. Must run from the bundle so LSUIElement
# applies.
verify-ui: app
	@"$(CONTENTS)/MacOS/$(BINARY)" --verify-ui

# Regression suite for the data layer — each was validated against live GitLab.
spikes:
	@echo "── auth ──"      && bash spike/run-live AuthSpike check
	@echo "── query ──"     && bash spike/run-live QuerySpike
	@echo "── poll ──"      && bash spike/run-live PollSpike
	@echo "── screen ──"    && swift spike/ScreenSpike.swift
	@echo "── scope ──"     && bash spike/run-live ScopeVerify
	@echo "── stale ──"     && bash spike/run-live StaleFilterVerify
	@echo "── centering ──" && swift spike/CenteringVerify.swift
	@echo "── notch ──"     && swift spike/NotchPlacementVerify.swift

# The geometry spikes need no network or token, so they are safe to run in CI
# or on a machine that has never been signed in.
spikes-offline:
	@echo "── centering ──" && swift spike/CenteringVerify.swift
	@echo "── notch ──"     && swift spike/NotchPlacementVerify.swift
	@echo "── screen ──"    && swift spike/ScreenSpike.swift

# Create a stable local signing identity so the keychain stops re-prompting on
# every rebuild. Run once; asks for the login password a single time.
# Record the README demo (GIF + MP4 + stills). Uses scripted data only.
demo-media: build
	@bin_dir="$$($(SWIFT_BUILD) --show-bin-path)" && \
		PIPELINE_ISLAND_BINARY="$$bin_dir/$(BINARY)" bash scripts/make-demo.sh

# Regenerate the app icon from scripts/make-icon.swift.
icon:
	@swift scripts/make-icon.swift
	@iconutil -c icns AppIcon.iconset -o Resources/AppIcon.icns
	@rm -rf AppIcon.iconset
	@echo "  built Resources/AppIcon.icns"

signing-identity:
	@bash scripts/create-signing-identity.sh

clean:
	rm -rf .build
