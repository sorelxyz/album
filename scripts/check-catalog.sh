#!/bin/zsh
# Checks an update on a copy of your library data, before you install it. For a library that had earlier updates, which
# scripts/rehearse-update.sh refuses. It runs each new step of this version alone and compares every row of before, and it
# reads every saved edit back. It takes about a minute, uses no network, and prints counts only.
#
#   scripts/check-catalog.sh
#
# It reads the library data of the installed app with `.backup`, which only reads it, into a temporary folder that it deletes
# at the end. Another catalog: scripts/check-catalog.sh <catalog.sqlite>
#
# The last line is the result: "The check passed: …" or "The check FAILED".
set -euo pipefail

here="${0:A:h}"
source="${1:-$HOME/Library/Application Support/Roll/catalog.sqlite}"
work="" passed=""

finish() {
  [[ -z "$work" ]] || rm -rf "$work"
  [[ -n "$passed" ]] || print -r -- "The check FAILED"
}
trap finish EXIT
trap 'exit 130' INT TERM

if [[ ! -f "$source" ]]; then
  print -ru2 -- "error: there is no catalog at $source"
  exit 1
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/album-catalog-check.XXXXXX")"
sqlite3 -readonly "$source" ".backup '$work/catalog.sqlite'"
ROLL_CATALOG_COPY="$work/catalog.sqlite" "$here/test.sh" --jobs 4 --filter '^RollEngineTests\.CatalogCheckTests/' 2>&1 | tee "$work/output" \
  | grep -E "error:|Catalog check:|Executed" || true
grep -qE "Executed 3 tests, with 0 failures" "$work/output"
counts="$(sed -nE 's/^Catalog check: (.*)$/\1/p' "$work/output")"
[[ -n "$counts" ]]
passed=1
[[ "$counts" != 0\ new\ steps* ]] || print -r -- "This version changes nothing in the catalog."
print -r -- "The check passed: $counts."
