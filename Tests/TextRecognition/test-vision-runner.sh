#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
mkdir -p tmp
scratch=$(mktemp -d "$PWD/tmp/vision-runner.XXXXXX")
trap 'rm -f "$scratch"/{test,pid}; rmdir "$scratch"' EXIT

xcrun --sdk macosx clang -fno-objc-arc -mmacosx-version-min=10.13 -Wall -Wextra -Werror \
    -framework Foundation -framework CoreFoundation \
    TextRecognition/FlycutVisionRunner.m Tests/TextRecognition/FlycutVisionRunnerTest.m -o "$scratch/test"
xattr -d com.apple.quarantine "$scratch/test" 2>/dev/null || true
"$scratch/test" "$scratch/pid"
