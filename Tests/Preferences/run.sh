#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-$HOME/Applications/Xcode-26.3.app/Contents/Developer}
mkdir -p tmp
build=$(mktemp -d "$PWD/tmp/preferences-toolbar.XXXXXXXX")
trap 'rm -f "$build/toolbar-layout"; rmdir "$build"' EXIT
xcrun clang -fno-objc-arc -mmacosx-version-min=10.13 -Wno-deprecated-declarations \
    -framework Cocoa Tests/Preferences/toolbar-layout.m UKPrefsPanel/UKPrefsPanel.m -o "$build/toolbar-layout"
xattr -dr com.apple.quarantine "$build/toolbar-layout"
"$build/toolbar-layout"
