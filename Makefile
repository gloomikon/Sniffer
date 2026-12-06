PROJECT = Sniffer.xcodeproj
DERIVED = build.noindex
XCB = xcodebuild -project $(PROJECT) -scheme Sniffer -destination 'platform=macOS' -derivedDataPath $(DERIVED)

.PHONY: open generate build test core-test run install

generate:
	xcodegen generate

open: generate
	open $(PROJECT)

build: generate
	$(XCB) build

test: generate
	cd Packages/SnifferCore && swift test
	$(XCB) test

core-test:
	cd Packages/SnifferCore && swift test

run: build
	open "$(DERIVED)/Build/Products/Debug/Sniffer Debug.app"

# Release build, ad-hoc signed, copied to /Applications. Works without an Apple account.
install: generate
	$(XCB) -configuration Release build
	rm -rf /Applications/Sniffer.app
	cp -R "$(DERIVED)/Build/Products/Release/Sniffer.app" /Applications/
	@echo "Installed /Applications/Sniffer.app"
