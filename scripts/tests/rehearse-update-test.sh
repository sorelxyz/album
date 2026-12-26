#!/usr/bin/env bash
# Tests scripts/rehearse-update.sh: which run does it call passed? A stand-in for `swift` plays the runs, in a small checkout.
# Prints "OK" and exits 0 when every check passes.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

T=$(mktemp -d "${TMPDIR:-/tmp}/album-rehearse-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
T="$(cd "$T" && pwd -P)"

fail() { echo "FAIL: $*" >&2; [[ ! -f "$T/said" ]] || cat "$T/said" >&2; exit 1; }
commit() { git -C "$T/checkout" add -A; git -C "$T/checkout" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -qm "$1"; }

# The checkout has the two scripts, and the package folder that test.sh goes to.
mkdir -p "$T/checkout/scripts" "$T/checkout/Packages/RollKit" "$T/bin" "$T/tmp"
cp "$ROOT/scripts/rehearse-update.sh" "$ROOT/scripts/test.sh" "$T/checkout/scripts/"
echo "one" > "$T/checkout/Packages/RollKit/Package.swift"
git -C "$T/checkout" init -q
commit first

# `swift test list` prints $T/list. Another `swift test` prints $T/result, runs $T/during and ends with $T/code.
cat > "$T/bin/swift" <<'SWIFT'
#!/usr/bin/env bash
echo "$* | ${ROLL_REHEARSAL:-} | ${ROLL_REHEARSAL_WORK:-}" >> "$T/calls"
if [[ "$2" == list ]]; then cat "$T/list"; exit 0; fi
[[ -d "$ROLL_REHEARSAL_WORK" ]] && touch "$ROLL_REHEARSAL_WORK/clone"
cat "$T/result"
source "$T/during"
exit "$(cat "$T/code")"
SWIFT
chmod +x "$T/bin/swift"
export T

# What a good run has.
good() {
  rm -rf "$T/copy" "$T/calls"
  mkdir -p "$T/copy/library"
  touch "$T/copy/catalog.sqlite" "$T/copy/engine-state.json" "$T/copy/originals.sha256"
  git -C "$T/checkout" reset -q --hard; git -C "$T/checkout" clean -qfd
  cat > "$T/list" <<'LIST'
Building for debugging...
RollEngineTests.RehearsalCheckTests/testA
RollEngineTests.SmallUpgradeRehearsalTests/testA
RollEngineTests.UpgradeRehearsalTests/testA
RollEngineTests.UpgradeRehearsalTests/testB
RollEngineTests.UpgradeRehearsalTests/testC
LIST
  cat > "$T/result" <<'RESULT'
Test Suite 'UpgradeRehearsalTests' passed at 2026-12-26 10:00:00.000.
	 Executed 3 tests, with 0 failures (0 unexpected) in 2.0 (2.0) seconds
Rehearsal of the update to m6-space: 12 originals
  the app shows: 9 photos
RESULT
  : > "$T/during"
  echo 0 > "$T/code"
}

run() { PATH="$T/bin:$PATH" TMPDIR="$T/tmp" "$T/checkout/scripts/rehearse-update.sh" "$@" > "$T/said" 2>&1; }
passes() {
  run "$T/copy" || fail "$1: it did not pass"
  [[ "$(tail -1 "$T/said")" == "The rehearsal passed: $(git -C "$T/checkout" rev-parse HEAD), $2 scenes, 12 originals identical." ]] || fail "$1: the last line"
  [[ -z "$(ls -A "$T/tmp")" ]] || fail "$1: a folder is left"
}
# <what> <text that it must say> [arguments]
fails() {
  local what=$1 text=$2
  shift 2
  (( $# > 0 )) || set -- "$T/copy"
  if run "$@"; then fail "$what: it passed"; fi
  [[ "$(tail -1 "$T/said")" == "The rehearsal FAILED" ]] || fail "$what: the last line"
  grep -qF "$text" "$T/said" || fail "$what: it does not say why"
  if grep -q "rehearsal passed" "$T/said"; then fail "$what: it says passed too"; fi
  [[ -z "$(ls -A "$T/tmp")" ]] || fail "$what: a folder is left"
}
neverRan() { [[ ! -f "$T/calls" ]] || fail "$1: the tests ran"; }

good; passes "a good run" 3
[[ "$(head -1 "$T/said")" == "Commit: $(git -C "$T/checkout" rev-parse HEAD)" ]] || fail "the first line has no commit"
[[ "$(sed -n 1p "$T/calls")" == "test list --jobs 3 |  | " ]] || fail "the list of the scenes"
[[ "$(sed -n 2p "$T/calls")" == "test --jobs 3 --filter ^RollEngineTests\\.UpgradeRehearsalTests/ | $T/copy | $T/tmp/album-rehearsal."*"/clones" ]] || fail "the run"
good; sed -i '' '/testB/d; /testC/d' "$T/list"; sed -i '' 's/3 tests/1 test/' "$T/result"; passes "one scene" 1

# The folder and the checkout.
good; fails "no folder" "usage:" "$T/nothing"; neverRan "no folder"
good; fails "two folders" "usage:" "$T/copy" "$T/copy"; neverRan "two folders"
for name in library catalog.sqlite engine-state.json originals.sha256; do
  good; rm -r "$T/copy/$name"; fails "without $name" "usage:"; neverRan "without $name"
done
good; echo "two" > "$T/checkout/Packages/RollKit/Package.swift"; fails "a changed file" "has changes"; neverRan "a changed file"
good; touch "$T/checkout/Packages/RollKit/New.swift"; fails "a new file" "has changes"; neverRan "a new file"
good; git -C "$T/checkout" config status.showUntrackedFiles no; touch "$T/checkout/Packages/RollKit/New.swift"
fails "a new file that git hides" "has changes"; git -C "$T/checkout" config --unset status.showUntrackedFiles

# The run.
good; sed -i '' '/\.UpgradeRehearsalTests/d' "$T/list"; fails "no scene" "no scene"
good; sed -i '' 's/3 tests/0 tests/' "$T/result"; fails "no test ran" "not all of the 3 scenes"
good; sed -i '' 's/3 tests/2 tests/' "$T/result"; fails "a scene did not run" "not all of the 3 scenes"
good; sed -i '' 's/3 tests/13 tests/' "$T/result"; fails "more tests than scenes" "not all of the 3 scenes"
good; sed -i '' 's/with 0 failures/with 1 failure/' "$T/result"; fails "a failure" "not all of the 3 scenes"
good; sed -i '' 's/with 0 failures/with 3 tests skipped and 0 failures/' "$T/result"; fails "all skipped" "not all of the 3 scenes"
good; echo "Test Case 'testA' skipped (0.1 seconds)." >> "$T/result"; fails "a skipped scene" "was skipped"
good; echo 1 > "$T/code"; fails "swift ends with an error" "Commit: "
good; sed -i '' '/originals/d' "$T/result"; fails "no count of the originals" "how many originals"
good; sed -i '' 's/12 originals/0 originals/' "$T/result"; fails "no originals" "how many originals"
good; echo 'echo two > Package.swift' > "$T/during"; fails "a change during the run" "changed while"
good; echo 'touch "$T/runs"; sleep 2' > "$T/during"
PATH="$T/bin:$PATH" TMPDIR="$T/tmp" "$T/checkout/scripts/rehearse-update.sh" "$T/copy" > "$T/said" 2>&1 & script=$!
until [[ -f "$T/runs" ]]; do sleep 0.1; done
kill -TERM $script
if wait $script; then fail "it is stopped: it passed"; fi
[[ "$(tail -1 "$T/said")" == "The rehearsal FAILED" ]] || fail "it is stopped: the last line"
[[ -z "$(ls -A "$T/tmp")" ]] || fail "it is stopped: a folder is left"
good; declare -f commit > "$T/during"; echo 'echo two > Package.swift; commit second' >> "$T/during"; fails "a commit during the run" "changed while"

echo "OK"
