#!/bin/bash
# Builds build/Span.app and signs it.
# Signs with your first "Apple Development" identity if you have one: that keeps macOS from asking for
# permissions again after every rebuild. Otherwise it signs ad-hoc.
# Override with: SPAN_SIGN_IDENTITY="<name or SHA-1>" ./build.sh   ("-" signs ad-hoc)
set -euo pipefail
cd "$(dirname "$0")"

DEFAULT_IDENTITY="$(security find-identity -p codesigning -v 2>/dev/null | awk '/Apple Development/ { print $2; exit }')"
IDENTITY="${SPAN_SIGN_IDENTITY:-${DEFAULT_IDENTITY:--}}"
APP=build/Span.app

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
  -import-objc-header Sources/CGVirtualDisplay.h \
  -o "$APP/Contents/MacOS/Span" Sources/*.swift
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign "$IDENTITY" "$APP"
echo "Built $APP"
