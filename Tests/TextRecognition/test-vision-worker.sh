#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
mkdir -p tmp
scratch=$(mktemp -d "$PWD/tmp/vision-worker.XXXXXX")
trap 'rm -f "$scratch"/{worker,text.png,blank.png,wide.png,narrow.png,shown,read,expected,stdout,stderr}; rmdir "$scratch"' EXIT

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

# Vision alone drops most of images this long: a one-line terminal message, a narrow list. Every word has to be there,
# but for a few it may misread, and the line has to stay one line.
wide_text='server be https://example.org/a/b?id=17 lazy not gęś fetching some https://example.org/a/b?id=17 gęś /tmp/demo/build-42 2026-12-28 finished kot present sprawdzić https://example.org/a/b?id=17 timeout user@host 2026-12-28'
magick -background '#1e1e1e' -fill '#d4d4d4' -font /System/Library/Fonts/Helvetica.ttc -pointsize 26 \
    "label:$wide_text" -bordercolor '#1e1e1e' -border 8x0 "$scratch/wide.png"
narrow_text=$(for row in {1..140}; do printf 'wiersz %d\n' "$((row + 100))"; done)
magick -background white -fill '#111111' -font /System/Library/Fonts/Helvetica.ttc -pointsize 24 \
    "label:$narrow_text" -bordercolor white -border 6x6 "$scratch/narrow.png"
missing_words() { # shown text, image
    printf '%s\n' "$1" | tr -s ' ' '\n' | sort > "$scratch/shown"
    "$scratch/worker" --level accurate --languages pl-PL,en-US < "$2" > "$scratch/stdout" || fail 'a long image was rejected'
    tr -s ' ' '\n' < "$scratch/stdout" | sort > "$scratch/read"
    comm -23 "$scratch/shown" "$scratch/read" | wc -l
}
missing=$(missing_words "$wide_text" "$scratch/wide.png")
(( missing <= 7 )) || fail "a very wide image lost $((missing)) of its 23 words"
[[ $(wc -l < "$scratch/stdout") -eq 1 && $(<"$scratch/stdout") == server* && $(<"$scratch/stdout") == *2026-12-28 ]] || fail 'a very wide line did not come back as one line'
missing=$(missing_words "$narrow_text" "$scratch/narrow.png")
(( missing <= 14 )) || fail "a very narrow image lost $((missing)) of its 280 words"

if printf 'not an image' | "$scratch/worker" > "$scratch/stdout" 2> "$scratch/stderr"; then
    fail 'malformed input succeeded'
fi
[[ ! -s "$scratch/stdout" && $(<"$scratch/stderr") == 'invalid image' ]] \
    || fail 'malformed input did not produce only the fixed diagnostic'

printf 'PASS: synthetic PNG OCR, blank PNG, very long images and malformed input\n'
