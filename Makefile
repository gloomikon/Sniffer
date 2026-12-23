PROJECT = Sniffer.xcodeproj
DERIVED = build.noindex
XCB = xcodebuild -project $(PROJECT) -scheme Sniffer -destination 'platform=macOS' -derivedDataPath $(DERIVED)

# A hung NIO test would block `swift test` forever: every package run is capped.
SWIFT_TEST = perl -e 'alarm 900; exec @ARGV' swift test
PACKAGES = Packages/SnifferCore Packages/SnifferRules Packages/SnifferMCP Packages/SnifferLink

.PHONY: doctor open generate build test core-test package-test ios-check run install

# Checks Xcode, XcodeGen and macOS before building. Changes nothing.
doctor:
	@scripts/doctor.sh

generate:
	@command -v xcodegen >/dev/null || { echo "xcodegen is missing: brew install xcodegen  (or run: make doctor)"; exit 1; }
	xcodegen generate

open: generate
	open $(PROJECT)

build: generate
	$(XCB) build

test: package-test generate
	$(XCB) test

# Fast: only the Swift packages, no Xcode project.
package-test:
	@for p in $(PACKAGES); do echo "== $$p"; (cd $$p && $(SWIFT_TEST)) || exit 1; done

# The iOS app (separate repo) reuses these packages: check they still build for iOS.
ios-check:
	@for p in SnifferCore SnifferRules SnifferLink; do echo "== $$p (iOS)"; (cd Packages/$$p && xcodebuild -quiet -scheme $$p -destination 'generic/platform=iOS' -derivedDataPath ../../$(DERIVED)/ios-$$p CODE_SIGNING_ALLOWED=NO build) || exit 1; done

core-test:
	cd Packages/SnifferCore && $(SWIFT_TEST)

run: build
	open "$(DERIVED)/Build/Products/Debug/Sniffer Debug.app"

# Release build, ad-hoc signed, copied to /Applications. Works without an Apple account.
install: generate
	$(XCB) -configuration Release build
	rm -rf /Applications/Sniffer.app
	cp -R "$(DERIVED)/Build/Products/Release/Sniffer.app" /Applications/
	@echo "Installed /Applications/Sniffer.app"
