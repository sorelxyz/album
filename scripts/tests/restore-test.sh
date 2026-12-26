#!/usr/bin/env bash
# Tests scripts/restore.sh against a small fake download made with the age CLI.
# Prints "OK" and exits 0 when every check passes.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RESTORE="$ROOT/scripts/restore.sh"

for tool in age age-keygen jq; do
  command -v "$tool" >/dev/null || { echo "error: $tool is not installed." >&2; exit 2; }
done

T=$(mktemp -d "${TMPDIR:-/tmp}/roll-restore-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
mtime_utc() { TZ=UTC stat -f '%Sm' -t '%Y-%m-%dT%H:%M:%SZ' "$1"; }

# Keys: like the app, every object is encrypted to a daily and a recovery recipient.
age-keygen -o "$T/daily.txt" 2>/dev/null
age-keygen -o "$T/recovery.txt" 2>/dev/null
DAILY=$(age-keygen -y "$T/daily.txt")
RECOVERY=$(age-keygen -y "$T/recovery.txt")
encrypt() { age -r "$DAILY" -r "$RECOVERY" -o "$2" "$1"; }

# Writes a sidecar like Sidecar.encoded() in RollEngine (sorted keys, ISO 8601 dates).
sidecar_json() { # <originalName> <contentHash> <captureDate> <kind>
  jq -cn --arg name "$1" --arg hash "$2" --arg date "$3" --arg kind "$4" '{
    byteSize: 0, camera: {model: "DC-S5M2X", serial: "XS1234"}, captureDate: $date,
    collections: ["Trip"], contentHash: $hash, kind: $kind, lens: null, originalName: $name,
    schema: 1, settings: {aperture: 2.8, iso: 400}, subjects: ["dog"], timeZoneOffsetSeconds: 3600
  }'
}

# Adds one asset to a download folder: <root>/YYYY/MM/<id>.age and <id>.json.age.
add_asset() { # <download-root> <YYYY/MM> <id> <plain-file> <originalName> <captureDate> [contentHash]
  local root=$1 folder=$2 id=$3 plain=$4 name=$5 date=$6 hash=${7:-}
  [[ -n "$hash" ]] || hash=$(sha "$plain")
  mkdir -p "$root/$folder"
  encrypt "$plain" "$root/$folder/$id.age"
  sidecar_json "$name" "$hash" "$date" photo > "$T/sidecar.json"
  encrypt "$T/sidecar.json" "$root/$folder/$id.json.age"
}

head -c 200000 /dev/urandom > "$T/a.rw2"
head -c 150000 /dev/urandom > "$T/b.rw2"
head -c 9000 /dev/urandom > "$T/c.mov"
head -c 4000 /dev/urandom > "$T/catalog.sqlite"

# A download of an SFTP destination: everything under the destination's root folder.
DL="$T/download/roll"
add_asset "$DL" 2026/12 0123456789abcdefghjkmnpqrs "$T/a.rw2" P1000001.RW2 2026-12-20T10:11:12Z
# Same name in the same month (a card numbered again): restored as "P1000001 (2).RW2".
add_asset "$DL" 2026/12 zyxwvtsrqpnmkjhgfedcba9876 "$T/b.rw2" P1000001.RW2 2026-12-21T08:00:00Z
add_asset "$DL" 2025/01 aaaaaaaaaaaaaaaaaaaaaaaaaa "$T/c.mov" P1000003.MOV 2025-01-05T23:59:59Z
# An editing copy (a small picture for viewing and editing) is not an original: restore.sh must skip it, also when its
# original has no sidecar.
encrypt "$T/catalog.sqlite" "$DL/2026/12/0123456789abcdefghjkmnpqrs.edit.age"
encrypt "$T/catalog.sqlite" "$DL/2026/12/eeeeeeeeeeeeeeeeeeeeeeeeee.edit.age"
# Catalog snapshots, library information and wrapped keys are not originals: restore.sh must skip them.
mkdir -p "$DL/catalog" "$DL/keys" "$DL/library"
echo '{"information":"{}","code":"00"}' > "$T/library.json"
encrypt "$T/library.json" "$DL/library/000001-abcd.json.age"
age -r "$RECOVERY" -o "$DL/keys/recovery-daily-0a1b2c3d.age" "$T/daily.txt"
encrypt "$T/catalog.sqlite" "$DL/catalog/roll-20261220-101112-abcd.sqlite.age"
cp "$DL/2026/12/0123456789abcdefghjkmnpqrs.json.age" "$DL/keys/not-a-sidecar.json.age"

echo "1. Restore with the recovery key"
"$RESTORE" "$T/download" "$T/recovery.txt" "$T/out1" > "$T/log1" || { cat "$T/log1"; fail "restore exited $?"; }
tail -n 1 "$T/log1" | grep -qx "OK 3 files" || { cat "$T/log1"; fail "expected 'OK 3 files'"; }
[[ "$(sha "$T/out1/2026/12/P1000001.RW2")" == "$(sha "$T/a.rw2")" ]] || fail "P1000001.RW2 content"
[[ "$(sha "$T/out1/2026/12/P1000001 (2).RW2")" == "$(sha "$T/b.rw2")" ]] || fail "P1000001 (2).RW2 content"
[[ "$(sha "$T/out1/2025/01/P1000003.MOV")" == "$(sha "$T/c.mov")" ]] || fail "P1000003.MOV content"
[[ "$(mtime_utc "$T/out1/2025/01/P1000003.MOV")" == "2025-01-05T23:59:59Z" ]] || fail "capture date as mtime"
[[ "$(find "$T/out1" -type f | wc -l | tr -d ' ')" == 3 ]] || { find "$T/out1"; fail "expected exactly 3 files"; }

echo "2. Run again into the same folder: nothing is duplicated"
"$RESTORE" "$T/download" "$T/recovery.txt" "$T/out1" > "$T/log2" || { cat "$T/log2"; fail "second run failed"; }
tail -n 1 "$T/log2" | grep -qx "OK 3 files" || { cat "$T/log2"; fail "second run: expected 'OK 3 files'"; }
[[ "$(find "$T/out1" -type f | wc -l | tr -d ' ')" == 3 ]] || { find "$T/out1"; fail "second run made extra files"; }

echo "3. Restore with the daily key"
"$RESTORE" "$T/download" "$T/daily.txt" "$T/out2" > "$T/log3" || { cat "$T/log3"; fail "daily key restore failed"; }
tail -n 1 "$T/log3" | grep -qx "OK 3 files" || fail "daily key: expected 'OK 3 files'"

echo "3b. False copies of the daily key for the paper key change nothing: the script does not read them"
mv "$DL/keys/recovery-daily-0a1b2c3d.age" "$T/recovery-daily.age"
age-keygen -o "$T/false.txt" 2>/dev/null
age -r "$RECOVERY" -o "$DL/keys/recovery-daily-0a1b2c3d.age" "$T/false.txt"
head -c 300 /dev/urandom > "$DL/keys/recovery-daily-0a1b2c3d-2.age"
"$RESTORE" "$T/download" "$T/recovery.txt" "$T/out3b" > "$T/log3b" || { cat "$T/log3b"; fail "restore with false copies failed"; }
tail -n 1 "$T/log3b" | grep -qx "OK 3 files" || { cat "$T/log3b"; fail "false copies: expected 'OK 3 files'"; }
rm "$DL/keys/recovery-daily-0a1b2c3d-2.age"
mv "$T/recovery-daily.age" "$DL/keys/recovery-daily-0a1b2c3d.age"

echo "4. A wrong key is reported"
age-keygen -o "$T/stranger.txt" 2>/dev/null
if "$RESTORE" "$T/download" "$T/stranger.txt" "$T/out3" > "$T/log4" 2>&1; then fail "a wrong key must fail"; fi
grep -q "UNREADABLE" "$T/log4" || { cat "$T/log4"; fail "expected UNREADABLE"; }

echo "5. A changed file and a missing file are reported"
BAD="$T/bad"
add_asset "$BAD" 2026/12 bbbbbbbbbbbbbbbbbbbbbbbbbb "$T/a.rw2" P1000001.RW2 2026-12-20T10:11:12Z \
  "0000000000000000000000000000000000000000000000000000000000000000"
add_asset "$BAD" 2026/12 cccccccccccccccccccccccccc "$T/b.rw2" P1000002.RW2 2026-12-20T10:11:13Z
rm "$BAD/2026/12/cccccccccccccccccccccccccc.age"
if "$RESTORE" "$BAD" "$T/recovery.txt" "$T/out4" > "$T/log5" 2>&1; then fail "a mismatch must exit 1"; fi
grep -q "MISMATCH 2026/12/P1000001.RW2.CORRUPT" "$T/log5" || { cat "$T/log5"; fail "expected MISMATCH with .CORRUPT"; }
grep -q "MISSING 2026/12/cccccccccccccccccccccccccc.age" "$T/log5" || { cat "$T/log5"; fail "expected MISSING"; }
[[ -f "$T/out4/2026/12/P1000001.RW2.CORRUPT" ]] || { find "$T/out4"; fail "the damaged file must be named .CORRUPT"; }
[[ ! -e "$T/out4/2026/12/P1000001.RW2" ]] || fail "the damaged file must not have the real name"
[[ "$(find "$T/out4" -type f | wc -l | tr -d ' ')" == 1 ]] || { find "$T/out4"; fail "expected only the .CORRUPT file"; }
# A second run keeps the real name free and marks the new damaged copy too.
if "$RESTORE" "$BAD" "$T/recovery.txt" "$T/out4" > "$T/log5b" 2>&1; then fail "a mismatch must exit 1 again"; fi
grep -q "MISMATCH 2026/12/P1000001.RW2 (2).CORRUPT" "$T/log5b" || { cat "$T/log5b"; fail "second run: expected a second .CORRUPT"; }
[[ ! -e "$T/out4/2026/12/P1000001.RW2" && ! -e "$T/out4/2026/12/P1000001 (2).RW2" ]] || fail "second run gave a damaged file a real name"

echo "6. An original without a sidecar is restored under its id and reported"
ORPHAN="$T/orphan"
add_asset "$ORPHAN" 2026/12 0123456789abcdefghjkmnpqrs "$T/a.rw2" P1000001.RW2 2026-12-20T10:11:12Z
add_asset "$ORPHAN" 2026/12 dddddddddddddddddddddddddd "$T/b.rw2" P1000002.RW2 2026-12-20T10:11:13Z
rm "$ORPHAN/2026/12/dddddddddddddddddddddddddd.json.age"
"$RESTORE" "$ORPHAN" "$T/recovery.txt" "$T/out6" > "$T/log7" 2> "$T/log7.err" \
  || { cat "$T/log7" "$T/log7.err"; fail "an orphan original must not fail the restore"; }
tail -n 1 "$T/log7" | grep -qx "OK 2 files (1 without a sidecar: named by id, checksum not checked)" \
  || { cat "$T/log7"; fail "expected the orphan in the summary"; }
grep -q "NO SIDECAR 2026/12/dddddddddddddddddddddddddd.age" "$T/log7.err" || { cat "$T/log7.err"; fail "expected NO SIDECAR"; }
[[ "$(sha "$T/out6/2026/12/dddddddddddddddddddddddddd")" == "$(sha "$T/b.rw2")" ]] || fail "orphan content"
[[ "$(sha "$T/out6/2026/12/P1000001.RW2")" == "$(sha "$T/a.rw2")" ]] || fail "P1000001.RW2 next to the orphan"
# Again: nothing is duplicated.
"$RESTORE" "$ORPHAN" "$T/recovery.txt" "$T/out6" > "$T/log7b" 2>/dev/null || fail "second orphan run failed"
[[ "$(find "$T/out6" -type f | wc -l | tr -d ' ')" == 2 ]] || { find "$T/out6"; fail "second orphan run made extra files"; }

echo "6b. The small files that macOS writes on an exFAT drive (._<name>) are no photos"
DRIVE="$T/drive"
cp -R "$T/download/roll" "$DRIVE"
while IFS= read -r -d '' file; do
  printf '\0\005\026\007\0\002\0\0Mac OS X' > "$(dirname "$file")/._$(basename "$file")"
done < <(find "$DRIVE" -type f -name '*.age' -print0)
# One without a partner: not an original without a sidecar either.
printf '\0\005\026\007\0\002\0\0Mac OS X' > "$DRIVE/2026/12/._ffffffffffffffffffffffffff.age"
"$RESTORE" "$DRIVE" "$T/recovery.txt" "$T/out6b" > "$T/log6x" 2>&1 || { cat "$T/log6x"; fail "a drive with ._ files must restore"; }
tail -n 1 "$T/log6x" | grep -qx "OK 3 files" || { cat "$T/log6x"; fail "._ files: expected 'OK 3 files'"; }
[[ "$(find "$T/out6b" -type f | wc -l | tr -d ' ')" == 3 ]] || { find "$T/out6b"; fail "._ files: expected exactly 3 files"; }

echo "7. The passphrase-protected daily key (keys/daily-identity-<hash>.age)"
if command -v expect >/dev/null; then
  PASS="correct horse battery staple"
  expect >/dev/null <<EOF || fail "could not make the wrapped key"
    set timeout 60
    spawn age -p -o "$T/download/roll/keys/daily-identity-0a1b2c3d.age" "$T/daily.txt"
    expect "passphrase"; send "$PASS\r"
    expect "passphrase"; send "$PASS\r"
    expect eof
    catch wait result
    exit [lindex \$result 3]
EOF
  expect > "$T/log6" <<EOF || { cat "$T/log6"; fail "restore with the wrapped key failed"; }
    set timeout 60
    spawn "$RESTORE" "$T/download" "$T/download/roll/keys/daily-identity-0a1b2c3d.age" "$T/out5"
    expect "passphrase"; send "$PASS\r"
    expect eof
    catch wait result
    exit [lindex \$result 3]
EOF
  grep -q "OK 3 files" "$T/log6" || { cat "$T/log6"; fail "wrapped key: expected 'OK 3 files'"; }
  # The word "passphrase" finds keys/daily-identity*.age in the download.
  expect > "$T/log6b" <<EOF || { cat "$T/log6b"; fail "restore with the found wrapped key failed"; }
    set timeout 60
    spawn "$RESTORE" "$T/download" passphrase "$T/out5b"
    expect "passphrase"; send "$PASS\r"
    expect eof
    catch wait result
    exit [lindex \$result 3]
EOF
  grep -q "keys/daily-identity-0a1b2c3d.age" "$T/log6b" || { cat "$T/log6b"; fail "expected the found key name"; }
  grep -q "OK 3 files" "$T/log6b" || { cat "$T/log6b"; fail "found key: expected 'OK 3 files'"; }

  echo "8. A changed passphrase: one file more for each change, one question, the newest first"
  wrap() { # <passphrase> <file>
    expect >/dev/null <<EOF || fail "could not make $2"
      set timeout 60
      spawn age -p -o "$2" "$T/daily.txt"
      expect "passphrase"; send "$1\r"
      expect "passphrase"; send "$1\r"
      expect eof
      catch wait result
      exit [lindex \$result 3]
EOF
  }
  restore_with() { # <passphrase> <out-folder> <log> [script]
    expect > "$3" <<EOF
      set timeout 60
      spawn "${4:-$RESTORE}" "$T/download" passphrase "$2"
      expect "nter*passphrase"; send "$1\r"
      expect {
        "nter*passphrase" { puts "ASKED TWICE"; exit 9 }
        eof
      }
      catch wait result
      exit [lindex \$result 3]
EOF
  }
  wrap "a second passphrase" "$DL/keys/daily-identity-0a1b2c3d-2.age"
  # Two digits: 10 is newer than 2.
  wrap "the tenth passphrase" "$DL/keys/daily-identity-0a1b2c3d-10.age"
  restore_with "the tenth passphrase" "$T/out8" "$T/log8" || { cat "$T/log8"; fail "restore with the newest passphrase failed"; }
  grep -q "Using the wrapped daily key roll/keys/daily-identity-0a1b2c3d-10.age" "$T/log8" || { cat "$T/log8"; fail "expected the newest file"; }
  grep -q "OK 3 files" "$T/log8" || { cat "$T/log8"; fail "changed passphrase: expected 'OK 3 files'"; }
  if grep -q "tenth passphrase" "$T/log8"; then fail "the passphrase was printed"; fi
  # A busy computer, and a passphrase that is pasted at once: the terminal shows nothing from the question on.
  sed "s/^ *printf 'Enter your passphrase: '.*/&; sleep 1/" "$RESTORE" > "$T/slow.sh"
  chmod +x "$T/slow.sh"
  if cmp -s "$RESTORE" "$T/slow.sh" && command -v age-plugin-batchpass >/dev/null; then fail "the question was not found"; fi
  restore_with "the tenth passphrase" "$T/out8s" "$T/log8s" "$T/slow.sh" || { cat "$T/log8s"; fail "restore on a busy computer failed"; }
  if grep -q "tenth passphrase" "$T/log8s"; then fail "the passphrase was printed on a busy computer"; fi
  # An older passphrase still opens a download that has its file.
  restore_with "$PASS" "$T/out8b" "$T/log8b" || { cat "$T/log8b"; fail "restore with the first passphrase failed"; }
  grep -q "Using the wrapped daily key roll/keys/daily-identity-0a1b2c3d.age" "$T/log8b" || { cat "$T/log8b"; fail "expected the first file"; }
  if restore_with "no passphrase of mine" "$T/out8c" "$T/log8c"; then fail "a wrong passphrase must fail"; fi
  grep -q "opens none of the 3 files" "$T/log8c" || { cat "$T/log8c"; fail "expected the reason"; }
  [[ ! -e "$T/out8c" ]] || fail "a wrong passphrase must write nothing"
  # The keys of another backup are not mixed in.
  cp "$DL/keys/daily-identity-0a1b2c3d.age" "$DL/keys/daily-identity-ffffffff.age"
  if "$RESTORE" "$T/download" passphrase "$T/out8d" > "$T/log8d" 2>&1 < /dev/null; then fail "two backups must stop"; fi
  grep -q "more than one backup" "$T/log8d" || { cat "$T/log8d"; fail "expected 'more than one backup'"; }
else
  echo "   skipped: expect is not installed"
fi

echo "OK"
