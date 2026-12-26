#!/usr/bin/env bash
# Restores Roll backups without the Roll app. Needs only the age CLI and jq
# (plus shasum or sha256sum, which macOS and Linux include).
#
# Usage: scripts/restore.sh <downloaded-folder> <identity-file> <out-folder>
#
#   <downloaded-folder>  a copy of a destination: it holds YYYY/MM/<id>.age and YYYY/MM/<id>.json.age
#   <identity-file>      a file with an AGE-SECRET-KEY-1… line: the paper recovery key, or the daily
#                        key. keys/daily-identity-<hash>.age (passphrase protected) also works: age
#                        asks for the passphrase once. The word "passphrase" uses the
#                        keys/daily-identity*.age files in <downloaded-folder>: a changed passphrase
#                        makes one more (-2, -3, …), and the newest is tried first.
#                        The paper key opens every file itself: keys/recovery-daily-*.age is only for
#                        the app and is never read here, so a false one changes nothing.
#   <out-folder>         where the files go, as <out-folder>/YYYY/MM/<originalName>
#
# For every sidecar it decrypts the original, names it from the sidecar, sets its modification
# time to the capture date and checks its SHA-256 against the sidecar. An original without a
# sidecar is decrypted too and kept as <out-folder>/YYYY/MM/<id> (its name and checksum were in
# the missing sidecar); each one is listed as NO SIDECAR. It prints "OK <n> files" (with the number
# restored without a sidecar), or lists every problem and exits 1. A file whose SHA-256 is wrong is
# kept as <name>.CORRUPT, never under its real name. Running it again skips files that are already
# restored.
set -uo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $(basename "$0") <downloaded-folder> <identity-file> <out-folder>" >&2
  exit 2
fi
IN=$1
IDENTITY=$2
OUT=$3
# Set when the download holds more than one passphrase copy of the daily key.
SEVERAL_KEYS=

for tool in age jq; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool is not installed (macOS: brew install $tool)." >&2
    exit 2
  fi
done
if command -v shasum >/dev/null 2>&1; then
  sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
elif command -v sha256sum >/dev/null 2>&1; then
  sha256() { sha256sum "$1" | cut -d' ' -f1; }
else
  echo "error: neither shasum nor sha256sum is installed." >&2
  exit 2
fi
[[ -d "$IN" ]] || { echo "error: $IN is not a folder." >&2; exit 2; }
if [[ "$IDENTITY" == "passphrase" && ! -e "$IDENTITY" ]]; then
  # The wrapped daily key: keys/daily-identity-<first 8 hex of sha256(daily recipient)>.age, and the
  # same name with -2, -3, … before the ending for each changed passphrase. The highest is the newest.
  keys=()
  while IFS=$'\t' read -r _ key; do keys+=("$key"); done < <(
    find "$IN" -type f -path '*/keys/daily-identity*.age' | while IFS= read -r key; do
      number=1
      if [[ "$(basename "$key")" =~ ^daily-identity-[^-]+-([0-9]+)\.age$ ]]; then number=${BASH_REMATCH[1]}; fi
      printf '%s\t%s\n' "$number" "$key"
    done | sort -t "$(printf '\t')" -k1,1nr -k2,2)
  if [[ ${#keys[@]} -eq 0 ]]; then
    echo "error: no keys/daily-identity*.age under $IN. Give the paper recovery key instead." >&2
    exit 2
  fi
  # The copies of one key differ only in that number. Anything else is another backup's.
  stems=$(printf '%s\n' "${keys[@]##*/}" | sed -E 's/^(daily-identity-[^-]+)-[0-9]+\.age$/\1.age/' | sort -u)
  if [[ "$stems" == *$'\n'* ]]; then
    echo "error: the keys of more than one backup are under $IN. Give one of them as <identity-file>:" >&2
    printf '  %s\n' "${keys[@]}" >&2
    exit 2
  fi
  IDENTITY=${keys[0]}
  if [[ ${#keys[@]} -gt 1 ]]; then
    SEVERAL_KEYS=1
  else
    echo "Using the wrapped daily key ${IDENTITY#"$IN"/}." >&2
  fi
fi
[[ -f "$IDENTITY" ]] || { echo "error: $IDENTITY is not a file." >&2; exit 2; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/roll-restore.XXXXXX")
# The settings of the terminal while it does not show what is typed; empty: it was not changed.
TERMINAL=
show_typing() { [[ -z "$TERMINAL" ]] || stty "$TERMINAL" || true; TERMINAL=; }
trap 'show_typing; rm -rf "$WORK"' EXIT
chmod 700 "$WORK"

# Opens the newest of several wrapped daily keys that the passphrase fits, with one question. age
# asks for every file on its own, so the question is asked here when age's helper for this is
# installed (age-plugin-batchpass, age 1.3 and later). The passphrase goes to it through a pipe: it is
# in no argument, no environment and no file.
open_newest_key() {
  local key passphrase
  if command -v age-plugin-batchpass >/dev/null 2>&1; then
    # Before the question: `read -s` ends the echo after it, and a passphrase that is pasted at once would show.
    if TERMINAL=$(stty -g 2>/dev/null); then stty -echo; else TERMINAL=; fi
    printf 'Enter your passphrase: ' >&2
    IFS= read -rs passphrase || [[ -n "$passphrase" ]] || return 1
    show_typing
    echo >&2
    for key in "${keys[@]}"; do
      if AGE_PASSPHRASE_FD=3 age -d -j batchpass -o "$WORK/identity.txt" "$key" \
        3< <(printf '%s' "$passphrase") 2>/dev/null; then
        echo "Using the wrapped daily key ${key#"$IN"/}." >&2
        return 0
      fi
      rm -f "$WORK/identity.txt"
    done
    return 1
  fi
  echo "The passphrase was changed, and this age asks for every file. The newest comes first." >&2
  for key in "${keys[@]}"; do
    echo "Trying ${key#"$IN"/}." >&2
    if age -d -o "$WORK/identity.txt" "$key"; then return 0; fi
    rm -f "$WORK/identity.txt"
  done
  return 1
}

if [[ -n "$SEVERAL_KEYS" ]]; then
  if ! open_newest_key; then
    echo "error: the passphrase opens none of the ${#keys[@]} files keys/daily-identity*.age." >&2
    exit 1
  fi
  IDENTITY="$WORK/identity.txt"
fi

# A passphrase-protected identity (keys/daily-identity-<hash>.age) is decrypted once, here, so age
# asks for the passphrase only one time.
if [[ "$(head -c 21 "$IDENTITY")" == "age-encryption.org/v1" ]]; then
  echo "The identity file is protected by a passphrase. age will ask for it." >&2
  if ! age -d -o "$WORK/identity.txt" "$IDENTITY"; then
    echo "error: could not decrypt $IDENTITY." >&2
    exit 1
  fi
  IDENTITY="$WORK/identity.txt"
fi

# Prints <name> when <dir>/<name> is free, else "<stem> (2).<ext>", "<stem> (3).<ext>", …
free_name() {
  local dir=$1 name=$2 stem ext n=2 candidate
  if [[ "$name" == *.* && "$name" != .* ]]; then
    stem=${name%.*}
    ext=.${name##*.}
  else
    stem=$name
    ext=
  fi
  candidate=$name
  while [[ -e "$dir/$candidate" ]]; do
    candidate="$stem ($n)$ext"
    n=$((n + 1))
  done
  printf '%s\n' "$candidate"
}

# Prints the path of a file in <dir> named <name> or "<stem> (n).<ext>" whose SHA-256 is <hash>.
already_restored() {
  local dir=$1 name=$2 hash=$3 stem ext candidate
  if [[ "$name" == *.* && "$name" != .* ]]; then
    stem=${name%.*}
    ext=.${name##*.}
  else
    stem=$name
    ext=
  fi
  for candidate in "$dir/$name" "$dir/$stem ("*")$ext"; do
    if [[ -f "$candidate" && "$(sha256 "$candidate")" == "$hash" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

restored=0
orphans=0
problems=()
notes=()

# Sidecars only: catalog/ snapshots, library/ and keys/ are not in YYYY/MM folders. macOS writes a small file ._<name>
# next to each file on an exFAT drive: that is no backup of anything.
while IFS= read -r -d '' sidecar; do
  month_dir=$(dirname "$sidecar")
  month=$(basename "$month_dir")
  year=$(basename "$(dirname "$month_dir")")
  [[ "$year" =~ ^[0-9]{4}$ && "$month" =~ ^[0-9]{2}$ ]] || continue
  id=$(basename "$sidecar" .json.age)
  original="$month_dir/$id.age"

  if ! json=$(age -d -i "$IDENTITY" "$sidecar" 2>"$WORK/age.err"); then
    problems+=("UNREADABLE $year/$month/$id.json.age: $(head -n 1 "$WORK/age.err")")
    continue
  fi
  if ! name=$(jq -er '.originalName' <<<"$json") ||
     ! hash=$(jq -er '.contentHash' <<<"$json"); then
    problems+=("BAD SIDECAR $year/$month/$id.json.age: no originalName or contentHash")
    continue
  fi
  capture=$(jq -r '.captureDate // empty' <<<"$json")
  # A name is one path component. Keep restores inside the out folder.
  name=${name//\//_}
  if [[ -z "$name" || "$name" == "." || "$name" == ".." ]]; then
    name="$id"
  fi
  hash=$(tr 'A-F' 'a-f' <<<"$hash")

  if [[ ! -f "$original" ]]; then
    problems+=("MISSING $year/$month/$id.age (for $name)")
    continue
  fi

  dest_dir="$OUT/$year/$month"
  mkdir -p "$dest_dir"
  if done_path=$(already_restored "$dest_dir" "$name" "$hash"); then
    echo "kept     ${done_path#"$OUT"/}"
    restored=$((restored + 1))
    continue
  fi

  partial="$dest_dir/.$id.partial"
  rm -f "$partial"
  if ! age -d -i "$IDENTITY" -o "$partial" "$original" 2>"$WORK/age.err"; then
    rm -f "$partial"
    problems+=("UNREADABLE $year/$month/$id.age (for $name): $(head -n 1 "$WORK/age.err")")
    continue
  fi
  actual=$(sha256 "$partial")
  if [[ "$actual" != "$hash" ]]; then
    # Never give a damaged file the real name: it would look like a good copy.
    corrupt_name=$(free_name "$dest_dir" "$name.CORRUPT")
    mv -n "$partial" "$dest_dir/$corrupt_name"
    rm -f "$partial"
    problems+=("MISMATCH $year/$month/$corrupt_name: expected $hash, got $actual")
    continue
  fi
  target_name=$(free_name "$dest_dir" "$name")
  # -n: never replace a file; if one appeared since free_name looked, the move fails below.
  mv -n "$partial" "$dest_dir/$target_name"
  if [[ -e "$partial" ]]; then
    rm -f "$partial"
    problems+=("NOT WRITTEN $year/$month/$target_name: the name was taken during the restore")
    continue
  fi
  if [[ -n "$capture" ]]; then
    touch -d "$capture" "$dest_dir/$target_name" 2>/dev/null || true
  fi
  echo "restored $year/$month/$target_name"
  restored=$((restored + 1))
done < <(find "$IN" -type f -name '*.json.age' ! -name '._*' -print0 | sort -z)

# Originals without a sidecar: the bytes are real, but the name and checksum were in the sidecar.
# They are decrypted, kept as YYYY/MM/<id>, and listed.
while IFS= read -r -d '' original; do
  month_dir=$(dirname "$original")
  month=$(basename "$month_dir")
  year=$(basename "$(dirname "$month_dir")")
  [[ "$year" =~ ^[0-9]{4}$ && "$month" =~ ^[0-9]{2}$ ]] || continue
  # Editing copies are small pictures that Album makes again from the originals.
  [[ "$original" == *.json.age || "$original" == *.edit.age ]] && continue
  id=$(basename "$original" .age)
  [[ -f "$month_dir/$id.json.age" ]] && continue

  dest_dir="$OUT/$year/$month"
  mkdir -p "$dest_dir"
  partial="$dest_dir/.$id.partial"
  rm -f "$partial"
  if ! age -d -i "$IDENTITY" -o "$partial" "$original" 2>"$WORK/age.err"; then
    rm -f "$partial"
    problems+=("UNREADABLE $year/$month/$id.age (no sidecar): $(head -n 1 "$WORK/age.err")")
    continue
  fi
  actual=$(sha256 "$partial")
  if done_path=$(already_restored "$dest_dir" "$id" "$actual"); then
    rm -f "$partial"
    echo "kept     ${done_path#"$OUT"/}"
  else
    target_name=$(free_name "$dest_dir" "$id")
    mv -n "$partial" "$dest_dir/$target_name"
    if [[ -e "$partial" ]]; then
      rm -f "$partial"
      problems+=("NOT WRITTEN $year/$month/$target_name: the name was taken during the restore")
      continue
    fi
    echo "restored $year/$month/$target_name (no sidecar)"
    done_path="$dest_dir/$target_name"
  fi
  notes+=("NO SIDECAR $year/$month/$id.age: restored as ${done_path#"$OUT"/}; its name and checksum are unknown")
  restored=$((restored + 1))
  orphans=$((orphans + 1))
done < <(find "$IN" -type f -name '*.age' ! -name '._*' -print0 | sort -z)

if [[ ${#notes[@]} -gt 0 ]]; then
  printf '%s\n' "${notes[@]}" >&2
fi
if [[ ${#problems[@]} -gt 0 ]]; then
  echo "Restored $restored files. ${#problems[@]} problems:" >&2
  printf '  %s\n' "${problems[@]}" >&2
  exit 1
fi
if [[ $restored -eq 0 ]]; then
  echo "error: no YYYY/MM/<id>.json.age sidecars or <id>.age originals found under $IN." >&2
  exit 1
fi
if [[ $orphans -gt 0 ]]; then
  echo "OK $restored files ($orphans without a sidecar: named by id, checksum not checked)"
else
  echo "OK $restored files"
fi
