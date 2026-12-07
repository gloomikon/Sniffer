#!/bin/bash
# Checks that this Mac can build and install Sniffer. Changes nothing; prints the fix for each problem.
# Exit code: 0 = ready, 1 = something to fix.

ok=1
pass() { printf '  ✓ %s\n' "$1"; }
fail() { printf '  ✗ %s\n    fix: %s\n' "$1" "$2"; ok=0; }

echo "Sniffer doctor"

# macOS 26+
major=$(sw_vers -productVersion | cut -d. -f1)
if [ "${major:-0}" -ge 26 ]; then pass "macOS $(sw_vers -productVersion)"
else fail "macOS $(sw_vers -productVersion) is too old (needs 26+)" "update macOS"; fi

# Full Xcode (not only Command Line Tools), selected and licensed
dev=$(xcode-select -p 2>/dev/null)
if [ -z "$dev" ]; then
    fail "no Xcode developer directory" "install Xcode from the App Store, then the user runs: sudo xcode-select -s /Applications/Xcode.app"
elif [[ "$dev" == *CommandLineTools* ]]; then
    fail "xcode-select points to Command Line Tools ($dev)" "the user runs: sudo xcode-select -s /Applications/Xcode.app   (adjust the path if Xcode is named differently)"
elif ! xcodebuild -version >/dev/null 2>&1; then
    fail "xcodebuild doesn't run (license not accepted or first launch not finished)" "the user runs: sudo xcodebuild -license accept && sudo xcodebuild -runFirstLaunch"
else
    pass "$(xcodebuild -version | head -1) at $dev"
fi

# macOS SDK 26+
sdk=$(xcrun --sdk macosx --show-sdk-version 2>/dev/null | cut -d. -f1)
if [ "${sdk:-0}" -ge 26 ]; then pass "macOS SDK $(xcrun --sdk macosx --show-sdk-version)"
else fail "macOS SDK ${sdk:-missing} (needs 26+)" "update Xcode"; fi

# XcodeGen
if command -v xcodegen >/dev/null 2>&1; then pass "xcodegen $(xcodegen --version 2>/dev/null | tail -1)"
elif command -v brew >/dev/null 2>&1; then fail "xcodegen is not installed" "brew install xcodegen"
else fail "xcodegen is not installed (and no Homebrew)" "install Homebrew from https://brew.sh, then: brew install xcodegen"; fi

# git
if command -v git >/dev/null 2>&1; then pass "git $(git --version | awk '{print $3}')"
else fail "git is missing" "comes with Xcode: finish the Xcode steps above"; fi

# Port 9190 free (Sniffer's default). lsof lives in /usr/sbin, which a stripped PATH may lack.
LSOF=/usr/sbin/lsof
if [ ! -x "$LSOF" ]; then
    printf '  ? port 9190: lsof not found, skipped\n'
elif "$LSOF" -nP -iTCP:9190 -sTCP:LISTEN >/dev/null 2>&1; then
    holder=$("$LSOF" -nP -iTCP:9190 -sTCP:LISTEN | awk 'NR==2{print $1}')
    if [ "$holder" = "Sniffer" ]; then pass "port 9190 is used by Sniffer (already running)"
    else fail "port 9190 is taken by $holder" "quit $holder, or change Sniffer's port later in Settings → General"; fi
else
    pass "port 9190 looks free"
fi

echo
if [ $ok = 1 ]; then echo "Ready: run  make install"; exit 0
else echo "Fix the items marked ✗, then run  make doctor  again."; exit 1; fi
