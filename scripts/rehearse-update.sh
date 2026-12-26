#!/bin/zsh
# Rehearses the update of a library on a copy of it: does this version of Album harm what is there? It starts the engine of
# this checkout on the copy, with two backup places that are only played, and compares every row, every original and every
# object. It stops the update and the first start in the middle, lets a place fail, and lets a year pass. It never writes into
# the folder that you give, it uses no network and no key of yours, and it prints counts only: no names, no places, no photos.
# On a library with some hundred photos it takes 15 to 20 minutes.
#
#   scripts/rehearse-update.sh <folder>
#
# The last line is the result: "The rehearsal passed: <commit>, <n> scenes, <n> originals identical." or "The rehearsal
# FAILED". Install the update only after the first one, and only from that commit. A checkout with changes is refused,
# because no commit says what was tried then.
#
# How to make the folder from your own library. These steps only read the library. Open the Backup page of Album and wait
# until it says "All N backed up". Keep Album open (step 2 cannot read the library data without it), and import and change
# nothing until step 3 is done. The library and the folder must be on the startup disk (APFS): then the copy of the
# originals is instant and takes no space.
#
#   1. The originals. The first path is the library folder that Album shows in Settings.
#        mkdir -m 700 ~/Rehearsal
#        cp -Rc ~/Pictures/"Roll Library" ~/Rehearsal/library
#   2. The library data. Never copy this file with `cp` or the Finder: the last changes are in a second file, the log
#      (`catalog.sqlite-wal`). `.backup` puts both in one file. A folder that has a log with changes in it is refused.
#        sqlite3 -readonly ~/Library/"Application Support"/Roll/catalog.sqlite ".backup '$HOME/Rehearsal/catalog.sqlite'"
#      Also the file in which Album notes its last copy of the library data:
#        cp ~/Library/"Application Support"/Roll/engine-state.json ~/Rehearsal/
#   3. A checksum of each original in the copy.
#        cd ~/Rehearsal/library && find . -type f ! -name '.*' -exec shasum -a 256 {} + > ../originals.sha256
#      A file in library/ without a line in this list is refused: nobody would see it when it changes.
#
# Make it before you install the update: a library that has had it is refused. Install the update only when the Backup
# page says "All N backed up" too, because the rehearsal knows nothing of uploads that are not finished. The folder has your
# photos and their data in it, so keep it to yourself, and delete it when you are done.
set -euo pipefail

here="${0:A:h}"
checkout="${here:h}"
commit="" work="" passed=""

# However it ends: nothing of the clones stays, and the last line says the result.
finish() {
  [[ -z "$work" ]] || rm -rf "$work"
  [[ -z "$passed" ]] || return 0
  [[ -z "$commit" ]] || print -r -- "Commit: $commit"
  print -r -- "The rehearsal FAILED"
}
trap finish EXIT
trap 'exit 130' INT TERM

refuse() {
  print -ru2 -- "error: $1"
  exit 1
}

if (( $# != 1 )) || [[ ! -d "$1/library" || ! -f "$1/catalog.sqlite" || ! -f "$1/engine-state.json" || ! -f "$1/originals.sha256" ]]; then
  echo "usage: scripts/rehearse-update.sh <folder with library/, catalog.sqlite, engine-state.json and originals.sha256>" >&2
  echo "The top of this script says how to make the folder." >&2
  exit 1
fi

commit="$(git -C "$checkout" rev-parse HEAD)"
changes="$(git -C "$checkout" status --porcelain --untracked-files=all)"
[[ -z "$changes" ]] || refuse "this checkout has changes that are in no commit. Commit them or take them out first."
print -r -- "Commit: $commit"

# The scenes that this version has. All of them must run, so a run that finds none of them does not pass.
filter='^RollEngineTests\.UpgradeRehearsalTests/'
list="$("$here/test.sh" list --jobs 3)"
scenes="$(print -r -- "$list" | grep -c "$filter" || true)"
(( scenes > 0 )) || refuse "this checkout has no scene of the rehearsal."

work="$(mktemp -d "${TMPDIR:-/tmp}/album-rehearsal.XXXXXX")"
mkdir "$work/clones"
ROLL_REHEARSAL="${1:A}" ROLL_REHEARSAL_WORK="$work/clones" \
  "$here/test.sh" --jobs 3 --filter "$filter" 2>&1 | tee "$work/output"

grep -qE "Executed $scenes tests?, with 0 failures" "$work/output" || refuse "not all of the $scenes scenes ran without a failure."
if grep -qi "skipped" "$work/output"; then refuse "a scene was skipped."; fi
originals="$(sed -nE 's/.*Rehearsal of the update to [^:]+: ([0-9]+) originals$/\1/p' "$work/output")"
[[ "$originals" == <1-> ]] || refuse "the rehearsal does not say how many originals it compared."
now="$(git -C "$checkout" rev-parse HEAD)"
changes="$(git -C "$checkout" status --porcelain --untracked-files=all)"
[[ "$now" == "$commit" && -z "$changes" ]] || refuse "the checkout changed while the rehearsal ran."

passed=1
print -r -- "The rehearsal passed: $commit, $scenes scenes, $originals originals identical."
