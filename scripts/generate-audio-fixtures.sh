#!/bin/sh
# Regenerates the synthetic audio fixtures used by the unit tests. Pure sine tones made by
# ffmpeg's lavfi source — no recorded or copyrighted material. Output is committed (<50 KB).
set -eu
cd "$(dirname "$0")/../NeptoneTests/Fixtures"
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "sine=frequency=440:sample_rate=22050:duration=12" \
  -ac 1 -c:a aac -b:a 24k -movflags +faststart tone-a.m4a
ffmpeg -hide_banner -loglevel error -y -f lavfi -i "sine=frequency=660:sample_rate=22050:duration=2" \
  -ac 1 -c:a aac -b:a 24k -movflags +faststart tone-b.m4a
ls -l tone-a.m4a tone-b.m4a
