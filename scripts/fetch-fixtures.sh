#!/bin/zsh
# Downloads and generates the test fixtures into Packages/RollKit/Tests/Fixtures (git-ignored).
# Idempotent: files that are already present and valid are kept.
set -euo pipefail
ROOT="${0:A:h:h}"
FIXTURES="$ROOT/Packages/RollKit/Tests/Fixtures"
mkdir -p "$FIXTURES"

# Panasonic LUMIX DC-S5M2X raw file from raw.pixls.us (CC0).
RW2_URL="https://raw.pixls.us/download/data/Panasonic/DC-S5M2X/P1055415.RW2"
RW2="$FIXTURES/P1055415.RW2"
RW2_SHA256="4a52f1706a69d5d37587bfba70f9e6bf554399ac2123f0be9b30a156b513d446"

verify_rw2() {
  [[ -s "$RW2" ]] && [[ "$(shasum -a 256 "$RW2" | cut -d' ' -f1)" == "$RW2_SHA256" ]]
}

if verify_rw2; then
  echo "ok   P1055415.RW2"
else
  echo "get  P1055415.RW2"
  rm -f "$RW2" "$RW2.partial"
  curl -fL --retry 3 --silent --show-error -o "$RW2.partial" "$RW2_URL"
  mv "$RW2.partial" "$RW2"
  if ! verify_rw2; then
    echo "error: P1055415.RW2 does not match the expected SHA-256" >&2
    rm -f "$RW2"
    exit 1
  fi
fi

# Portraits for the face tests, from Wikimedia Commons. Both are NASA photos and in the public
# domain (works of the US federal government):
#   https://commons.wikimedia.org/wiki/File:Ellen_Ochoa.jpg
#   https://commons.wikimedia.org/wiki/File:Neil_Armstrong_pose.jpg
fetch_checked() {
  local name="$1" url="$2" sha="$3"
  local file="$FIXTURES/$name"
  if [[ -s "$file" ]] && [[ "$(shasum -a 256 "$file" | cut -d' ' -f1)" == "$sha" ]]; then
    echo "ok   $name"
    return
  fi
  echo "get  $name"
  rm -f "$file" "$file.partial"
  curl -fL --retry 3 --silent --show-error -A "roll-fetch-fixtures/1.0" -o "$file.partial" "$url"
  if [[ "$(shasum -a 256 "$file.partial" | cut -d' ' -f1)" != "$sha" ]]; then
    echo "error: $name does not match the expected SHA-256" >&2
    rm -f "$file.partial"
    exit 1
  fi
  mv "$file.partial" "$file"
}

fetch_checked face-ochoa.jpg \
  "https://upload.wikimedia.org/wikipedia/commons/e/e8/Ellen_Ochoa.jpg" \
  fad48e8e3d1a7e38fa328c2059040fcde95b0cc4b9f6647f48a91274bf8e7928
fetch_checked face-armstrong.jpg \
  "https://upload.wikimedia.org/wikipedia/commons/0/0d/Neil_Armstrong_pose.jpg" \
  2acf38e1ed3f9502daedb95cecdd4f69f1626f62241e4ce42a2ba3979b93dee0

# Synthetic 3-second clips, made with AVAssetWriter.
TOOL_DIR="$(mktemp -d -t roll-fixtures)"
trap 'rm -rf "$TOOL_DIR"' EXIT
TOOL="$TOOL_DIR/make-video-fixtures"

make_clip() {
  local name="$1" codec="$2"
  local file="$FIXTURES/$name"
  if [[ -s "$file" ]]; then
    echo "ok   $name"
    return
  fi
  if [[ ! -x "$TOOL" ]]; then
    xcrun swiftc -O "$ROOT/scripts/make-video-fixtures.swift" -o "$TOOL"
  fi
  echo "make $name"
  "$TOOL" "$file.partial.${name##*.}" "$codec" 3
  mv "$file.partial.${name##*.}" "$file"
}

make_clip clip_hevc.mov hevc
make_clip clip_h264.mp4 h264

echo "Fixtures are in $FIXTURES"
