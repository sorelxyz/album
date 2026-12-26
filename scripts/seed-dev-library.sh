#!/bin/zsh
# Fills a development library for the app: a catalog with about 80 assets over three months
# (subjects, collections, people, upload jobs) and thumbnails made from the test fixtures.
#
#   scripts/seed-dev-library.sh [output-folder]     # default /tmp/roll-dev
#
# Then run the app against it:
#   ROLL_DEV_CATALOG=/tmp/roll-dev/catalog.sqlite ROLL_DEV_THUMBS=/tmp/roll-dev/thumbs \
#     .build/xcode/Build/Products/Debug/Album.app/Contents/MacOS/Album
#
# The fixtures come from Packages/RollKit/Tests/Fixtures (scripts/fetch-fixtures.sh makes them);
# set ROLL_FIXTURES to use another folder.
set -euo pipefail
ROOT="${0:A:h:h}"
OUT="${1:-/tmp/roll-dev}"
FIXTURES="${ROLL_FIXTURES:-$ROOT/Packages/RollKit/Tests/Fixtures}"
FILES=(P1055415.RW2 clip_hevc.mov clip_h264.mp4)

for file in $FILES; do
  if [[ ! -s "$FIXTURES/$file" ]]; then
    if [[ -n "${ROLL_FIXTURES:-}" ]]; then
      echo "error: $FIXTURES/$file is missing" >&2
      exit 1
    fi
    "$ROOT/scripts/fetch-fixtures.sh"
    break
  fi
done

mkdir -p "$OUT/fixtures"
for file in $FILES; do
  cp -f "$FIXTURES/$file" "$OUT/fixtures/$file"
done

swift run --package-path "$ROOT/scripts/SeedDevLibrary" SeedDevLibrary "$OUT" "$OUT/fixtures"

echo
echo "Run the app with:"
echo "  ROLL_DEV_CATALOG=$OUT/catalog.sqlite ROLL_DEV_THUMBS=$OUT/thumbs $ROOT/.build/xcode/Build/Products/Debug/Album.app/Contents/MacOS/Album"
