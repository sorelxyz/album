#!/bin/zsh
# The complete run: all parts of Album one after the other, on folders, keys, places and a card that are made for it.
#
#   new     a disk-image camera card (scripts/make-test-card.sh) → import → both backup places → test recovery with the
#           passphrase and with the paper key → recover on another Mac → the old Mac is not active any more → a limit, and
#           originals leave → one comes back → a link on a bucket on this Mac, opened in a browser, then stopped →
#           scripts/restore.sh alone, with the passphrase and with the paper key
#   album2  the same from a library of Album 2 (Tests/OldCatalogs) and its update, without the card and the link
#
# Usage: ROLL_E2E=1 scripts/e2e.sh [new | album2]        Without a name both run at the same time.
#
# It prints one line for each step, and at the end OK or "FAILED: <step>". Ctrl-C ends the runs after their step.
# The whole output of a run is in Packages/RollKit/.build/e2e/.
#
# Needs the fixtures (scripts/fetch-fixtures.sh), age and jq (brew install age jq), and node with the browser of the web tests
# (npm install && npx playwright install chromium, in Packages/RollKit/Tests/RollShareTests/web-tests).
set -euo pipefail
ROOT="${0:A:h:h}"
source "$ROOT/scripts/lib/test-card.sh"

if [[ "${ROLL_E2E:-}" != "1" ]]; then
  echo "error: set ROLL_E2E=1 to run the end-to-end test (it mounts a disk image)." >&2
  exit 2
fi
typeset -A TESTS=(new testANewLibrary album2 testALibraryOfAlbum2)
case "${1:-both}" in
  both) RUNS=(new album2) ;;
  new|album2) RUNS=("$1") ;;
  *) echo "usage: ROLL_E2E=1 scripts/${0:t} [new | album2]" >&2; exit 2 ;;
esac

PACKAGE="$ROOT/Packages/RollKit"
for tool in age jq hdiutil expect node; do
  if ! command -v "$tool" >/dev/null; then
    echo "error: $tool is missing (brew install age jq node)." >&2
    exit 1
  fi
done
if [[ ! -s "$PACKAGE/Tests/Fixtures/P1055415.RW2" || ! -s "$PACKAGE/Tests/Fixtures/face-ochoa.jpg" ]]; then
  echo "error: the fixtures are missing. Run scripts/fetch-fixtures.sh first." >&2
  exit 1
fi
if [[ " ${RUNS[*]} " == *" new "* && ! -d "$PACKAGE/Tests/RollShareTests/web-tests/node_modules" ]]; then
  echo "error: the web tests are not installed. Run npm install && npx playwright install chromium in" >&2
  echo "       Packages/RollKit/Tests/RollShareTests/web-tests." >&2
  exit 1
fi

cd "$PACKAGE"
LOGS="$PACKAGE/.build/e2e"
mkdir -p "$LOGS"
echo "Building the tests…"
if ! swift build --build-tests --jobs 3 >"$LOGS/build.log" 2>&1; then
  tail -n 40 "$LOGS/build.log" >&2
  echo "FAILED: the build (Packages/RollKit/.build/e2e/build.log)"
  exit 1
fi
# Since Xcode 27 each test target has a bundle of its own; before that, one bundle had all of them.
BUNDLE="$(swift build --show-bin-path)/RollEngineTests.xctest"
[[ -d "$BUNDLE" ]] || BUNDLE="${BUNDLE:h}/RollKitPackageTests.xctest"

# Every folder of the runs is in here.
WORK="$(mktemp -d "${${TMPDIR:-/tmp}%/}/album-e2e.XXXXXX")"
clean_up() {
  # Usually no run is left here. One that is ends after its step: it must not lose its folder in the middle of an encode.
  touch "$WORK/stop"
  wait || true
  detach_test_cards "$ROOT/.build/test-card/$TEST_CARD_IMAGE_NAME" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap clean_up EXIT
# A run looks for this file between two steps. It then removes its keys and detaches its card itself.
trap 'touch "$WORK/stop"; echo "Stopping after this step…"' INT TERM

# Runs one of the two in a process of its own and shows the lines of its steps.
start() {
  local log="$LOGS/$1.log"
  mkdir -p "$WORK/$1"
  ROLL_E2E_FOLDER="$WORK" TMPDIR="$WORK/$1/" xcrun xctest -XCTest "RollEngineTests.E2ETests/${TESTS[$1]}" "$BUNDLE" 2>&1 \
    | tee "$log" | awk -F '\t' '
      $1 == "E2E" && $3 != "begin" && $3 != "done" { printf "%-15s  %-6s  %7s  %s\n", $2, $3, $4, $5; fflush() }'
  return ${pipestatus[1]}
}

SECONDS=0
typeset -A PIDS
for run in $RUNS; do
  start $run &
  pid=$!
  PIDS[$run]=$pid
done

FAILED=()
for run in $RUNS; do
  code=0
  # A signal ends `wait` early; the run itself goes on to the end of its step.
  while true; do
    wait ${PIDS[$run]} && code=0 || code=$?
    kill -0 ${PIDS[$run]} 2>/dev/null || break
  done
  log="$LOGS/$run.log"
  # A run is good when it says so itself: one that was skipped or that crashed ends without its last line.
  if (( code == 0 )) && grep -q $'^E2E\t[^\t]*\tdone\t' "$log"; then continue; fi
  step="$(awk -F '\t' '$1 == "E2E" && $3 == "begin" { name = $2 ", " $5 } END { print name }' "$log")"
  FAILED+=("${step:-$run, before its first step}")
  echo
  # Not "caught error": the line of the step has that error, and XCTest can name another one that Album ignored.
  grep -E "error: -\[|: error: |Fatal error|Skipped|skipped:" "$log" | grep -v "failed: caught error" | cut -c 1-600 \
    | head -n 12 || true
  echo "The whole output: ${log#$ROOT/}"
done

echo
if (( ${#FAILED} )); then
  for step in $FAILED; do echo "FAILED: $step"; done
  exit 1
fi
echo "OK (${#RUNS} of ${#RUNS} runs, $SECONDS s)"
