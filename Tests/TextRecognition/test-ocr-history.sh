#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-$HOME/Applications/Xcode-26.3.app/Contents/Developer}
mkdir -p tmp
scratch=$(mktemp -d "$PWD/tmp/ocr-history.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
mkdir -m 700 "$scratch/history"
identity="net.flycut.ocr-history-qa.$(uuidgen)"

build_settings=(-configuration Debug -sdk macosx -disableAutomaticPackageResolution
    SYMROOT="$scratch/build" OBJROOT="$scratch/obj" CODE_SIGNING_ALLOWED=NO ARCHS="$(uname -m)")
xcodebuild -project MJCloudKitUserDefaultsSync/MJCloudKitUserDefaultsSync.xcodeproj \
    -target MJCloudKitUserDefaultsSync "${build_settings[@]}" build
xcodebuild -project Flycut.xcodeproj -target FlycutHelper "${build_settings[@]}" build
xcodebuild -project Flycut.xcodeproj -target Flycut "${build_settings[@]}" \
    FLYCUT_OCR_HISTORY_QA=1 FLYCUT_CLOUDKIT=NO \
    PRODUCT_BUNDLE_IDENTIFIER="$identity" FLYCUT_PRODUCT_NAME=FlycutOCRHistoryQA build

app="$scratch/build/Debug/FlycutOCRHistoryQA.app"
xattr -dr com.apple.quarantine "$app"
magick -size 1200x250 xc:white -fill black -font /System/Library/Fonts/Helvetica.ttc \
    -pointsize 95 -gravity center -annotate 0 'Clipboard test' "$scratch/text.png"
"$app/Contents/MacOS/FlycutOCRHistoryQA" "$scratch/history" < "$scratch/text.png"
