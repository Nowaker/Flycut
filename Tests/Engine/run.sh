#!/bin/zsh
# Builds and runs the engine tests (credential detection, content ids, classes, purges, the related-entries
# dialog model) against the engine sources. Needs pwgen (brew install pwgen) for the random-string corpora,
# generated from fixed seeds so every run checks the same strings.
set -e
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-$HOME/Applications/Xcode-26.3.app/Contents/Developer}
command -v pwgen >/dev/null || { echo "pwgen is missing: brew install pwgen" >&2; exit 1; }
corpora=tmp/engine-tests/pwgen
mkdir -p $corpora
print flycut-engine-tests > $corpora/seed
for L in {10..64}; do
	[[ -s $corpora/$L.txt ]] || pwgen -sn -H "$corpora/seed#$L" $L 300 > $corpora/$L.txt
done
xcrun clang -DFLYCUT_ENGINE_TESTS -fno-objc-arc -Wall -Wno-deprecated-declarations -Wno-nullability-completeness -I. -IFlycutEngine \
	-framework Foundation -framework Security -lsqlite3 -o tmp/engine-tests/engine-tests \
	Tests/Engine/engine-tests.m FlycutEngine/FlycutCredentialDetector.m FlycutEngine/FlycutSyncCrypto.m \
	FlycutEngine/FlycutClipping.m FlycutEngine/FlycutCredentialClassifier.m FlycutEngine/FlycutRelatedChoices.m \
	FlycutEngine/FlycutFolderSync.m FlycutEngine/FlycutServerMirror.m FlycutEngine/FlycutHistoryDB.m FlycutEngine/FlycutStore.m FlycutEngine/FlycutBlobStore.m
tmp/engine-tests/engine-tests FlycutEngine $corpora Tests/Engine/fixtures sync-server/testdata "$@"
