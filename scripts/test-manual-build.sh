#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app=${1:-build/CodexIsland.app}
plist="$app/Contents/Info.plist"
binary="$app/Contents/MacOS/CodexIsland"
codesign --verify --deep --strict "$app"
arches=$(lipo -archs "$binary")
[[ "$arches" == "x86_64 arm64" || "$arches" == "arm64 x86_64" ]]
[[ $(plutil -extract CFBundleIdentifier raw "$plist") == dev.codexisland.CodexIsland ]]
[[ $(plutil -extract CFBundleVersion raw "$plist") == "$(cat VERSION)" ]]
[[ $(plutil -extract CFBundleShortVersionString raw "$plist") == "$(cat VERSION)" ]]
[[ $(plutil -extract SUEnableAutomaticChecks raw "$plist") == false ]]
if plutil -extract SUFeedURL raw "$plist" >/dev/null 2>&1; then
  echo "Unexpected update feed" >&2
  exit 1
fi
dependencies=$(otool -arch all -L "$binary")
[[ "$dependencies" != *Sparkle* && ! -e "$app/Contents/Frameworks/Sparkle.framework" ]]
echo "PASS signed universal manual-update build $(cat VERSION)"
