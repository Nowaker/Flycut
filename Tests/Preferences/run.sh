#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-$HOME/Applications/Xcode-26.3.app/Contents/Developer}
mkdir -p tmp
build=$(mktemp -d "$PWD/tmp/preferences-toolbar.XXXXXXXX")
trap 'rm -rf -- "$build"' EXIT
xcrun clang -fno-objc-arc -mmacosx-version-min=10.13 -Wno-deprecated-declarations \
    -framework Cocoa Tests/Preferences/toolbar-layout.m UKPrefsPanel/UKPrefsPanel.m -o "$build/toolbar-layout"
xattr -dr com.apple.quarantine "$build/toolbar-layout"
"$build/toolbar-layout"

# The real nib, loaded offscreen: the switches AppController adds to the History pane must not cover its controls.
xcrun ibtool --compile "$build/MainMenu.nib" English.lproj/MainMenu.nib
xcrun clang -fno-objc-arc -mmacosx-version-min=10.13 -Wno-deprecated-declarations \
    -framework Cocoa Tests/Preferences/history-pane.m UKPrefsPanel/UKPrefsPanel.m -o "$build/history-pane"
xattr -dr com.apple.quarantine "$build/history-pane"
"$build/history-pane" "$build/MainMenu.nib" "$@"
