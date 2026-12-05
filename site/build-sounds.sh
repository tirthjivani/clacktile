#!/bin/sh
# Regenerates every sound the website uses from the repo itself:
#   site/assets/sounds/manifest.json         presets, key classes, file lists
#   site/assets/sounds/<id>/<class>-<dir>-N.mp3  mono samples for the typing demo
#   site/assets/sounds/previews/<id>.mp3     short typing clips for the play buttons
#
# The synthesised presets are rendered by `clacktile-bench --export-web` with
# the app's own synth (SwitchSynth, 48 kHz); the Typewriter comes from
# Resources/Sounds/typewriter through the app's own pack decoder. Re-run this
# whenever a preset is retuned.
#
#   site/build-sounds.sh
#   CLACKTILE_BUILD_PATH=/tmp/build site/build-sounds.sh   # separate SwiftPM scratch dir
#   FFMPEG=/path/to/ffmpeg site/build-sounds.sh
set -eu

REPO=$(cd "$(dirname "$0")/.." && pwd)
SCRATCH=${CLACKTILE_BUILD_PATH:-$REPO/.build}
FFMPEG=${FFMPEG:-$(command -v ffmpeg || echo /opt/homebrew/bin/ffmpeg)}
OUT=$REPO/site/assets/sounds
SAMPLE_BITRATE=96k     # mono samples (tiny: 0.1-0.5 s each)
PREVIEW_BITRATE=96k    # stereo typing clips (keeps the stereo placement audible)

[ -x "$FFMPEG" ] || { echo "ffmpeg not found (brew install ffmpeg, or set FFMPEG=)" >&2; exit 1; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/clacktile-web.XXXXXX")
trap 'rm -rf "$TMP"' EXIT INT TERM

echo "==> building clacktile-bench"
swift build -c release --product clacktile-bench --package-path "$REPO" --scratch-path "$SCRATCH"
BIN=$(swift build -c release --product clacktile-bench --package-path "$REPO" --scratch-path "$SCRATCH" --show-bin-path)/clacktile-bench

echo "==> rendering WAVs"
"$BIN" --export-web "$TMP/wav"

echo "==> encoding MP3s"
rm -rf "$OUT"
mkdir -p "$OUT"
cd "$TMP/wav"
for wav in */*.wav; do
    dir=$(dirname "$wav")
    mkdir -p "$OUT/$dir"
    mp3="$OUT/${wav%.wav}.mp3"
    if [ "$dir" = previews ]; then
        "$FFMPEG" -hide_banner -loglevel error -y -i "$wav" -c:a libmp3lame -b:a "$PREVIEW_BITRATE" "$mp3"
    else
        "$FFMPEG" -hide_banner -loglevel error -y -i "$wav" -ac 1 -c:a libmp3lame -b:a "$SAMPLE_BITRATE" "$mp3"
    fi
done
sed 's/\.wav"/.mp3"/g' manifest.json > "$OUT/manifest.json"

files=$(find "$OUT" -name '*.mp3' | wc -l | tr -d ' ')
size=$(du -sk "$OUT" | cut -f1)
echo "==> $files MP3s, ${size} KB in $OUT"
