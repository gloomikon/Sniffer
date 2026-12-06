#!/bin/sh
# Post-build phase of the SnifferHelper target. Xcode's own signing runs after every phase of a target and
# dependent targets may start before it, so the helper is signed here (ad-hoc, hardened runtime) and its
# designated requirement (one cdhash per architecture slice) is written next to it for the app's build rule.
# Usage: sign-helper.sh <built helper> <requirement output>
set -eu
helper="$1"
output="$2"

/usr/bin/codesign --force --sign - --options runtime --identifier com.gloomikon.sniffer.helper "$helper"
designated=$(/usr/bin/codesign -d -r- "$helper" 2>/dev/null | /usr/bin/sed -n 's/^\(# \)\{0,1\}designated => //p')
if ! printf '%s' "$designated" | /usr/bin/grep -Eq '^cdhash H"[0-9a-f]{40}"( or cdhash H"[0-9a-f]{40}")*$'; then
    echo "error: the helper's designated requirement is not a cdhash pin: '$designated'" >&2
    exit 1
fi
printf '%s\n' "$designated" > "$output"
