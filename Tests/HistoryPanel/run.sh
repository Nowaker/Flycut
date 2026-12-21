#!/bin/zsh
set -eu
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-$HOME/Applications/Xcode-26.3.app/Contents/Developer}
mkdir -p tmp
build=$(mktemp -d tmp/history-panel.XXXXXXXX)
trap 'rm -f "$build/history-panel-font" "$build/history-panel-settings"; rmdir "$build"' EXIT
for test in history-panel-font history-panel-settings; do
	xcrun clang -fno-objc-arc -mmacosx-version-min=10.13 -Wall -Wno-deprecated-declarations \
		-Wno-nullability-completeness -IUI -IFlycutEngine -I. \
		-framework Cocoa -framework Security -lsqlite3 -o "$build/$test" \
		"Tests/HistoryPanel/$test.m" UI/HistoryPanel.m FlycutEngine/FlycutClipping.m \
		FlycutEngine/FlycutCredentialClassifier.m FlycutEngine/FlycutCredentialDetector.m \
		FlycutEngine/FlycutSyncCrypto.m FlycutEngine/FlycutHistoryDB.m FlycutEngine/FlycutBlobStore.m
	xattr -dr com.apple.quarantine "$build/$test"
	"$build/$test"
done
