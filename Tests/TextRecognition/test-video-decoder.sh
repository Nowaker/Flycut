#!/bin/bash
set -euo pipefail
ffmpeg=${1:?Pass the vetted FFmpeg executable as an absolute path}
[[ $ffmpeg == /* && -x $ffmpeg ]]
root=$(cd "$(dirname "$0")/../.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/flycut-video-test.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
for extension in mov mp4; do
    "$ffmpeg" -v error -nostdin -f lavfi -i 'color=black:s=128x96:r=10:d=3.4' \
        -f lavfi -i 'color=white:s=128x96:r=10:d=4.5' -filter_complex '[0:v][1:v]concat=n=2:v=1:a=0' \
        -c:v libx264 -qp 0 "fixture.$extension"
    /usr/bin/perl -0777 -ne 'exit !(index($_,"mdat") >= 0 && index($_,"moov") > index($_,"mdat"))' "fixture.$extension"
done
printf 'synthetic invalid video' > malformed.mov
cp fixture.mov external.mov
/usr/bin/perl "$root/Tests/TextRecognition/make-external-track.pl" external.mov "$scratch/external.mov" > reference.mov
"$ffmpeg" -v error -nostdin -xerror -i external.mov -frames:v 1 -f rawvideo -pix_fmt rgb24 expected.rgb
"$ffmpeg" -v error -nostdin -xerror -enable_drefs 1 -use_absolute_path 1 -i reference.mov \
    -frames:v 1 -f rawvideo -pix_fmt rgb24 enabled.rgb
[[ -s expected.rgb ]]
cmp expected.rgb enabled.rgb
if "$ffmpeg" -v error -nostdin -xerror -enable_drefs 0 -use_absolute_path 1 -i reference.mov \
    -frames:v 1 -f rawvideo -pix_fmt rgb24 disabled.rgb 2> disabled.stderr; then
    printf 'disabled data references unexpectedly decoded\n' >&2; exit 1
fi
[[ ! -s disabled.rgb ]]
printf 'Synthetic external track: enabled output matches source; disabled output is empty\n'
clang -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework ImageIO -framework CoreGraphics \
    -I "$root/TextRecognition" "$root/TextRecognition/FlycutVideoDecoder.m" \
    "$root/Tests/TextRecognition/FlycutVideoDecoderTest.m" -o test-video-decoder
mkdir decoder-cwd
cd decoder-cwd
../test-video-decoder "$ffmpeg" ../fixture.mov ../fixture.mp4 ../malformed.mov ../reference.mov
[[ -z $(/bin/ls -A) ]]
printf 'Mac video decoder synthetic checks passed\n'
