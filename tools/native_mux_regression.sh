#!/bin/bash
set -euo pipefail

SMOKE=${1:?usage: native_mux_regression.sh /path/to/native-mux-smoke}
for tool in ffmpeg ffprobe; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 69; }
done

TMP=$(mktemp -d "${TMPDIR:-/tmp}/m3u8grab-mux.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# H.264 High with B-frames + stereo AAC-LC, with regular keyframes for splitting.
ffmpeg -nostdin -y -hide_banner -loglevel error \
  -f lavfi -i 'testsrc2=size=320x180:rate=30:duration=2.4' \
  -f lavfi -i 'sine=frequency=1000:sample_rate=44100:duration=2.4' \
  -c:v libx264 -profile:v high -bf 2 -g 15 -keyint_min 15 -sc_threshold 0 \
  -pix_fmt yuv420p -c:a aac -profile:a aac_low -ac 2 -t 2.4 \
  -f mpegts "$TMP/joint.ts"

"$SMOKE" "$TMP/joint.mp4" "$TMP/joint.ts"

ffmpeg -nostdin -y -hide_banner -loglevel error -i "$TMP/joint.ts" -map 0:v:0 -c copy -f mpegts "$TMP/video.ts"
ffmpeg -nostdin -y -hide_banner -loglevel error -i "$TMP/joint.ts" -map 0:a:0 -c copy -f mpegts "$TMP/audio.ts"
"$SMOKE" "$TMP/video.mp4" "$TMP/video.ts"
"$SMOKE" "$TMP/audio.mp4" "$TMP/audio.ts"

ffmpeg -nostdin -y -hide_banner -loglevel error -i "$TMP/joint.ts" -c copy \
  -f segment -segment_time 0.8 -segment_format mpegts "$TMP/part-%02d.ts"
"$SMOKE" "$TMP/parts.mp4" "$TMP"/part-*.ts

for output in joint parts video audio; do
  test -s "$TMP/$output.mp4"
  ffmpeg -v error -xerror -i "$TMP/$output.mp4" -map 0 -f null -
done

test "$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$TMP/joint.mp4")" = h264
test "$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$TMP/joint.mp4")" = aac

ffmpeg -nostdin -y -hide_banner -loglevel error -i "$TMP/joint.ts" -map 0:v:0 -f framemd5 "$TMP/source.framemd5"
awk -F, 'NF >= 6 { gsub(/[[:space:]]/, "", $6); print $6 }' "$TMP/source.framemd5" > "$TMP/source.hashes"
for output in joint parts; do
  ffmpeg -nostdin -y -hide_banner -loglevel error -i "$TMP/$output.mp4" -map 0:v:0 -f framemd5 "$TMP/$output.framemd5"
  awk -F, 'NF >= 6 { gsub(/[[:space:]]/, "", $6); print $6 }' "$TMP/$output.framemd5" > "$TMP/$output.hashes"
  test -s "$TMP/source.hashes"
  diff -u "$TMP/source.hashes" "$TMP/$output.hashes"
done

VIDEO_FRAMES=$(ffprobe -v error -select_streams v:0 -count_frames -show_entries stream=nb_read_frames -of default=nw=1:nk=1 "$TMP/joint.mp4")
AUDIO_FRAMES=$(ffprobe -v error -select_streams a:0 -count_frames -show_entries stream=nb_read_frames -of default=nw=1:nk=1 "$TMP/joint.mp4")
test "$VIDEO_FRAMES" -eq 72
test "$AUDIO_FRAMES" -gt 0
echo "PASS: native H264/AAC mux, split TS, video/audio-only, strict decode, $VIDEO_FRAMES identical video frames, $AUDIO_FRAMES audio frames"
