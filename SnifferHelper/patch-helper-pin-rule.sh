#!/bin/sh
# xcodegen postGenCommand: XcodeGen cannot set "Input Files" on a build rule. Add them to the
# "Pin helper requirement" rule so it reruns whenever the built helper (or the generator) changes.
set -eu
project="Sniffer.xcodeproj/project.pbxproj"
/usr/bin/grep -q 'helperpin' "$project" || exit 0
/usr/bin/grep -q 'generate-helper-requirement.sh",' "$project" && exit 0
/usr/bin/perl -0pi -e 's|(filePatterns = "\*\.helperpin";\n)|$1\t\t\tinputFiles = (\n\t\t\t\t"\$(SRCROOT)/SnifferHelper/generate-helper-requirement.sh",\n\t\t\t\t"\$(BUILT_PRODUCTS_DIR)/com.gloomikon.sniffer.helper.requirement",\n\t\t\t);\n|' "$project"
