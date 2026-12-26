#!/bin/zsh
# Makes a fake LUMIX camera card for testing imports: an exFAT disk image with the volume
# name LUMIX and DCIM/100_PANA/ holding P1000001.RW2, P1000002.MP4 and P1000003.MOV
# (copies of the test fixtures, so every file has different content).
#
# Usage: scripts/make-test-card.sh <size-MB>      e.g. scripts/make-test-card.sh 200
# Prints the mount point. Running it again detaches the old test card and makes a fresh one.
# Eject it with scripts/eject-test-card.sh.
set -euo pipefail
ROOT="${0:A:h:h}"
source "$ROOT/scripts/lib/test-card.sh"

if [[ $# -ne 1 || ! "$1" =~ '^[0-9]+$' ]]; then
  echo "usage: ${0:t} <size-MB>   (for example: ${0:t} 200)" >&2
  exit 2
fi
SIZE_MB=$1

FIXTURES="$ROOT/Packages/RollKit/Tests/Fixtures"
typeset -A FILES=(
  P1000001.RW2 P1055415.RW2
  P1000002.MP4 clip_h264.mp4
  P1000003.MOV clip_hevc.mov
)
NEEDED_BYTES=0
for source in ${(v)FILES}; do
  if [[ ! -s "$FIXTURES/$source" ]]; then
    echo "error: $FIXTURES/$source is missing. Run scripts/fetch-fixtures.sh first." >&2
    exit 1
  fi
  NEEDED_BYTES=$(( NEEDED_BYTES + $(stat -f %z "$FIXTURES/$source") ))
done
# Room for the files plus 16 MB for the file system.
MIN_MB=$(( NEEDED_BYTES / 1048576 + 16 ))
if (( SIZE_MB < MIN_MB )); then
  echo "error: the card needs at least $MIN_MB MB for the fixtures." >&2
  exit 2
fi

# 1. Detach an earlier test card. Never touch a LUMIX volume that is not a test image.
detach_test_cards
if [[ -e /Volumes/LUMIX ]]; then
  echo "error: /Volumes/LUMIX is mounted and is not a Roll test card. Eject it first." >&2
  exit 1
fi

# 2. Make a fresh exFAT image.
IMAGE_DIR="$ROOT/.build/test-card"
IMAGE="$IMAGE_DIR/$TEST_CARD_IMAGE_NAME"
mkdir -p "$IMAGE_DIR"
rm -f "$IMAGE"
hdiutil create -quiet -fs ExFAT -volname LUMIX -size "${SIZE_MB}m" "$IMAGE"

# 3. Attach it (visible in Finder, like a real card) and find the mount point.
MOUNT_POINT=$(hdiutil attach -plist "$IMAGE" | plutil -convert json -o - - \
  | jq -r '[.["system-entities"][]?["mount-point"] // empty] | first // empty')
if [[ -z "$MOUNT_POINT" ]]; then
  echo "error: the image attached but no volume was mounted." >&2
  detach_test_cards
  exit 1
fi

# 4. Fill it like a LUMIX body does. -X: no extended attributes, so no ._ files on exFAT.
mkdir -p "$MOUNT_POINT/DCIM/100_PANA"
touch "$MOUNT_POINT/.metadata_never_index"
for name in ${(ko)FILES}; do
  cp -X "$FIXTURES/${FILES[$name]}" "$MOUNT_POINT/DCIM/100_PANA/$name"
done
# macOS still stores its own attributes (such as com.apple.provenance) as ._ files on exFAT.
# A camera writes none, so remove them.
find "$MOUNT_POINT" -name '._*' -type f -delete
sync

echo "$MOUNT_POINT"
