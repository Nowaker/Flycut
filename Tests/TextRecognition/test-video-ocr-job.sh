#!/bin/bash
set -euo pipefail
ffmpeg=${1:?Pass the vetted FFmpeg executable as an absolute path}
[[ $ffmpeg == /* && -x $ffmpeg ]]
root=$(cd "$(dirname "$0")/../.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/flycut-video-job-test.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
src="$root/TextRecognition"
flags=(-mmacosx-version-min=10.15 -Wall -Wextra -Werror)
clang "${flags[@]}" -fobjc-arc -framework Foundation -framework Vision -framework ImageIO -framework CoreGraphics \
    "$src/FlycutVisionWorker.m" -o worker
clang "${flags[@]}" -fobjc-arc -c "$src/FlycutVideoDecoder.m" "$src/FlycutVideoOCRJob.m"
clang "${flags[@]}" -fno-objc-arc -framework Foundation -I "$src" "$src/FlycutVisionRunner.m" \
    "$root/Tests/TextRecognition/FlycutVideoOCRJobTest.m" FlycutVideoDecoder.o FlycutVideoOCRJob.o -o test-job
magick -size 1200x250 xc:white -fill black -font /System/Library/Fonts/Helvetica.ttc \
    -pointsize 95 -gravity center -annotate 0 'Clipboard test' a.png
magick a.png -fill black -draw 'rectangle 1,1 4,4' b.png
magick -size 1200x250 xc:white -fill black -font /System/Library/Fonts/Helvetica.ttc \
    -pointsize 95 -gravity center -annotate 0 'Clipboard tests' c.png
cp a.png 00.png; cp a.png 01.png; cp b.png 02.png; cp b.png 03.png
cp c.png 04.png; cp c.png 05.png; cp a.png 06.png; cp a.png 07.png
"$ffmpeg" -v error -nostdin -framerate 1 -i '%02d.png' -c:v libx264 -qp 0 -pix_fmt yuv444p fixture.mov
./test-job "$ffmpeg" "$scratch/worker" fixture.mov merge
./test-job "$ffmpeg" "$scratch/worker" fixture.mov deny
mkfifo vision-started
./test-job "$ffmpeg" "$scratch/test-job" fixture.mov cancel
printf 'Active Vision cancellation: second worker reaped, no partial text\n'
./test-job "$ffmpeg" "$scratch/missing-worker" fixture.mov fail
printf 'Mac video OCR job synthetic checks passed\n'
