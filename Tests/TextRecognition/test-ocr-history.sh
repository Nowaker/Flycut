#!/bin/bash
set -euo pipefail
ffmpeg=${1:?Pass the qualified FFmpeg executable as an absolute path}
[[ $ffmpeg == /* && -x $ffmpeg ]]

cd "$(dirname "$0")/../.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-$HOME/Applications/Xcode-26.3.app/Contents/Developer}
mkdir -p tmp
scratch=$(mktemp -d "$PWD/tmp/ocr-history.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
mkdir -m 700 "$scratch/image-history" "$scratch/relayed-history" "$scratch/captioned-history" "$scratch/blank-history" "$scratch/browser-history" "$scratch/earlier-history" "$scratch/mov-history" "$scratch/mp4-history"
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
render_frame() {
    magick -size 1200x250 xc:white -fill black -font /System/Library/Fonts/Helvetica.ttc \
        -pointsize 95 -gravity center -annotate 0 "$1" "$2"
}
render_frame 'Clipboard test' "$scratch/frame-0.png"
render_frame 'Second frame' "$scratch/frame-1.png"
"$ffmpeg" -v error -nostdin -framerate 1/3 -i "$scratch/frame-%d.png" \
    -c:v libx264 -qp 0 -pix_fmt yuv444p "$scratch/text.mov"
"$ffmpeg" -v error -nostdin -i "$scratch/text.mov" -c copy "$scratch/text.mp4"

fixture="$app/Contents/MacOS/FlycutOCRHistoryQA"
"$fixture" "$scratch/image-history" < "$scratch/frame-0.png"
"$fixture" "$scratch/relayed-history" relayed < "$scratch/frame-0.png"
"$fixture" "$scratch/captioned-history" captioned < "$scratch/frame-0.png"
magick -size 1200x250 xc:white "$scratch/blank.png"
"$fixture" "$scratch/blank-history" blank < "$scratch/blank.png"
"$fixture" "$scratch/browser-history" browser < "$scratch/frame-0.png"
wide_text='warning the server refused the connection after a timeout while copying the folder and some objects may not be present in the backup because the network cable was unplugged and the example finished without errors again'
magick -background '#1e1e1e' -fill '#d4d4d4' -font /System/Library/Fonts/Helvetica.ttc -pointsize 26 \
    "label:$wide_text" -bordercolor '#1e1e1e' -border 8x0 "$scratch/wide.png"
"$fixture" "$scratch/earlier-history" earlier "$wide_text" < "$scratch/wide.png"
"$fixture" "$scratch/mov-history" "$ffmpeg" com.apple.quicktime-movie < "$scratch/text.mov"
"$fixture" "$scratch/mp4-history" "$ffmpeg" public.mpeg-4 < "$scratch/text.mp4"
