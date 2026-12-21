#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
scratch=$(mktemp -d "$PWD/tmp/ocr-classification.XXXXXX")
trap 'rm -f "$scratch/classify"; rmdir "$scratch"' EXIT

xcrun clang -fno-objc-arc -mmacosx-version-min=10.13 -I FlycutEngine -framework Foundation \
    TextRecognition/FlycutOCRClassification.m FlycutEngine/FlycutCredentialDetector.m \
    FlycutEngine/FlycutClipping.m FlycutEngine/FlycutBlobStore.m -o "$scratch/classify"
xattr -dr com.apple.quarantine "$scratch/classify"
rules="$PWD/FlycutEngine/credential-rules.json"
words="$PWD/FlycutEngine/credential-words.txt"
[[ $(printf '%s\n' 'Pick up the parcel' | "$scratch/classify" "$rules" "$words") == plain ]]
[[ $(printf '%s\n' 'Image transcription:' 'Tr0ub4dor&3xyz' | "$scratch/classify" "$rules" "$words") == credential ]]
if printf '\377' | "$scratch/classify" "$rules" "$words"; then exit 1; fi
if "$scratch/classify" "$rules" "$scratch/missing" </dev/null; then exit 1; fi
printf 'PASS: classification detects standalone credential lines and fails closed on invalid input\n'
