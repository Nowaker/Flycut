#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
mkdir -p tmp
scratch=$(mktemp -d "$PWD/tmp/vision-worker.XXXXXX")
trap 'rm -f "$scratch"/{worker,text.png,blank.png,expected,stdout,stderr}; rmdir "$scratch"' EXIT

xcrun --sdk macosx clang -fobjc-arc -mmacosx-version-min=10.15 -Wall -Wextra -Werror \
    -framework Foundation -framework Vision -framework ImageIO -framework CoreGraphics \
    TextRecognition/FlycutVisionWorker.m -o "$scratch/worker"
xattr -d com.apple.quarantine "$scratch/worker" 2>/dev/null || true

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

magick -size 1200x250 xc:white -fill black -font /System/Library/Fonts/Helvetica.ttc \
    -pointsize 95 -gravity center -annotate 0 'Clipboard test' "$scratch/text.png"
magick -size 1200x250 xc:white "$scratch/blank.png"
printf 'Clipboard test\n' > "$scratch/expected"

"$scratch/worker" < "$scratch/text.png" > "$scratch/stdout" 2> "$scratch/stderr" \
    || fail 'default OCR rejected the synthetic PNG'
cmp -s "$scratch/expected" "$scratch/stdout" || fail 'default OCR did not return the expected UTF-8 line'
[[ ! -s "$scratch/stderr" ]] || fail 'default OCR wrote a diagnostic on success'

for level in accurate fast; do
    "$scratch/worker" --level "$level" --languages en-US < "$scratch/blank.png" \
        > "$scratch/stdout" 2> "$scratch/stderr" || fail "$level OCR rejected a blank PNG"
    [[ ! -s "$scratch/stdout" && ! -s "$scratch/stderr" ]] || fail "$level OCR wrote output for a blank PNG"
    if "$scratch/worker" --level "$level" --languages pl-PL < "$scratch/blank.png" \
        > "$scratch/stdout" 2> "$scratch/stderr"; then
        printf '%s: en-US and pl-PL supported\n' "$level"
    elif [[ $(<"$scratch/stderr") == 'no supported languages' && ! -s "$scratch/stdout" ]]; then
        printf '%s: en-US supported, pl-PL unsupported\n' "$level"
    else
        fail "$level OCR returned an unexpected error probing pl-PL"
    fi
done

if printf 'not an image' | "$scratch/worker" > "$scratch/stdout" 2> "$scratch/stderr"; then
    fail 'malformed input succeeded'
fi
[[ ! -s "$scratch/stdout" && $(<"$scratch/stderr") == 'invalid image' ]] \
    || fail 'malformed input did not produce only the fixed diagnostic'

printf 'PASS: synthetic PNG OCR, blank PNG and malformed input\n'
