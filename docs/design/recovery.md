# Recovery: get the whole library back on a new Mac

Date: 2026-12-24. Adds to `engine.md` and `trash-faces-finder.md`; where they differ, this one wins.

This is the first of four pieces: **recovery**, space on this Mac, storage and camera choice, sharing. The other three
are in `space-storage-sharing.md`.

## Why

Album backs up every original, and once a day a copy of the catalog (collections, people, edits). But the app cannot
load that catalog copy again. If the Mac is lost, `scripts/restore.sh` returns the originals, and the collections,
people and edits stay in a file that no part of the app can read back.

This comes first because the next piece removes originals from the Mac after their backup. From then on the clouds
are the only full copy, so the way back must exist and be proven before.

## Goals

- On a new Mac: connect one cloud copy, type the passphrase **or** the paper key, and the library comes back with its
  photos, collections, people, edits, favourites and Recently Deleted.
- The owner can prove that recovery works on the real backup without any risk to the library.
- The passphrase can be changed. The paper key can be checked.
- Only the step "connect" knows what kind of storage a place is.

## Non-goals

- No two Macs at the same time. One Mac is active for each library.
- No accounts and no server of Album.
- No new encryption keys for an existing backup (key rotation).
- No merge of two libraries that both have keys. (Photos imported before any keys existed are added: see Load, step 7.)
- No recovery directly from OVH Cold Archive photos (hours of waiting). The app says so and asks for the other cloud copy; `docs/RESTORE.md` covers it.
- No protection against an app build from before this design on a second Mac. No such build was released.
- The OpenRouter key, the cloud passwords and window settings are not in the backup and do not come back.

## Anti-goals (failure even if it "works")

- Any change, move or removal of an original, a finished backup or a key of the library that is in use.
- A recovery that looks complete but silently misses photos.
- An empty or half-loaded library that is saved as the newest catalog copy.
- A failed or interrupted recovery that leaves a mixed library.

## Approaches

1. **The daily catalog copy only.** Simple. Loses every photo that was added after the last copy from the library view.
2. **The details files (`*.json.age`) only.** Finds every photo. But a details file is written once, when the photo is
   staged, and never again: it has no edits, no people, and only the collections of that moment.
3. **Both (chosen).** The catalog copy first, then the
   details files add the photos that it does not know.

Considered for later: small encrypted change files after each edit, in place of one daily copy. They would lose
minutes instead of a day, and two Macs would need them. Not now, because one Mac at a time uses a library.

What can be lost with 3: edits, names and collection changes since the last catalog copy that reached a cloud (about a day of work,
more when uploads were paused or offline), and photos that never reached any cloud. The app names both.

## What the code does before this change (2026-12-24)

- `catalog/roll-<stamp>-<xxxx>.sqlite.age`: a full `VACUUM INTO` copy, after each import, and else at most once in 24
  hours and only after a change. It waits in the upload queue behind all earlier files. Old copies are never removed.
- `restoreKeys` restores the keys only, and needs the passphrase **and** the paper key. After it, `scheduleReconcile(
  snapshotIfNone: true)` uploads a catalog copy even when the catalog is empty. So a backup can already hold a newer,
  empty copy from a second Mac: **"newest" alone is not a safe choice.**
- The catalog holds absolute paths of the old Mac (`asset.localPath`, `uploadJob.localFile`), upload states of that
  moment, and photos that perhaps never reached a cloud.
- Thumbnails and face crops are not in the backup. They are made from the originals.
- A photo that was encrypted a second time has another name in the cloud than its `remoteID`. The content hash is what identifies a photo.
- Remote objects are never overwritten. The saved key of a place with a delete lock cannot delete.
- `KeyGuard.holdsForeignKeys` treats every `keys/daily-identity-*` name except the current one as another backup's.

## Design

### 1. New objects in the backup

All are additions. No existing object changes. Each goes to every cloud copy through the normal upload queue.

| Object | Content | Why |
|---|---|---|
| `library/<6-digit number>-<4 base32>.json.age` | The library information (below), encrypted to both recipients | Says which library this is and which Mac is active |
| `keys/recovery-daily-<hash>.age` | The daily key, encrypted to the paper key | The paper key alone is then enough |
| `keys/daily-identity-<hash>-<n>.age`, n ≥ 2 | The daily key with a changed passphrase | A changed passphrase never overwrites |

Library information: format number (1), the lowest format an app must know to use the library, library ID (UUID),
both public keys (`age1…`), the active Mac (random ID and computer name), time, app version. A new state is a new
object with the next number; the highest valid number counts. It also has a message authentication code made with a key
derived from the daily key, so that somebody with access to the cloud, but without the keys, cannot put another
recovery key or another active Mac in it. An object that fails this check is ignored and reported.

The names never start with `keys/daily-identity-` unless they are a passphrase copy, so that an older app build does not
stop. (An older build on a second Mac does stop when the passphrase was changed. That is acceptable.)

An existing library gets the first two objects after the update, once, in the background, from the keys it has.
- Only a Mac with photos in its catalog writes the first library information, and only after a listing of `library/` worked and was empty. It lists again
  after the upload. When two Macs wrote the same number, the smaller random part wins on both, and the other Mac takes over its library ID.
- `keys/`, `library/` and `catalog/` objects always use the normal storage class, also when the photos go to Cold Archive.
- The catalog gets a small table with the library ID, the Mac ID and the Mac's name (one new migration at the end), so each catalog copy says which Mac
  made it. A catalog copy goes to the front of the upload queue.
- The Mac ID is tied to the hardware. A catalog that Migration Assistant or Time Machine moved to another Mac is seen as such: the app asks for the passphrase
  or the paper key, then offers "Use this Mac" (section 3), with the originals that came along.

### 2. Steps of a recovery

```
  Connect  ──►  Unlock  ──►  Find  ──►  Confirm  ──►  Load  ──►  Fill in
  (storage)     (key)       (which     (the user    (all or     (pictures and
                             copy)      decides)     nothing)    originals)
```

**Connect** gives the engine a list of places it can read. It knows nothing of keys. One cloud copy is enough; the other
is added then or later in Settings.

**Unlock** takes one field that accepts the passphrase or the paper key (`AGE-SECRET-KEY-1…`).
- Passphrase: opens a `keys/daily-identity-<hash>*.age` (all of them are tried); the public recovery key comes from the
  library information.
- Paper key: opens `keys/recovery-daily-<hash>.age`. The paper key is held for this call only, as today.
- A backup without the new objects (never updated) asks for both, as today.
- The check against a real file header (`findProofHeader`) stays in every case.

**Find** lists `catalog/`, opens the newest copy, and checks it (`PRAGMA integrity_check`, a known schema). A damaged one is
skipped for the next older one, and the app says so. A copy with no photos is skipped when the backup has details files. A
copy from a newer app version stops with "Update Album first". A copy made by a Mac that was no longer the active one is offered under "earlier copies", never
as the first choice.

**Confirm** shows what will come back before anything is written, and offers earlier copies:

```
  Your library is here

  500 photos and videos     4 collections     20 edits     6 people
  From today, 10:30, "Old MacBook"

  2 more photos were added after this copy. They come back too.

  [ Bring it back ]                                  Choose an earlier copy
```

If an earlier copy has more than twice as many photos as the newest, the page says so in one sentence. With an earlier copy it also says: "Photos that you
deleted for good after this day can come back." If the old Mac still works, the page says: "Open Album on your old Mac first and choose Back up now", which
makes a last catalog copy (a new button on the backup page).

**Load** prepares the catalog in a temporary file, then puts it in place in one step. It either happens completely or
not at all; after a crash the first run starts again, with the storage settings kept. In the temporary file:
1. Run the normal migrations.
2. Clear what belongs to the old Mac: local paths, "is on this Mac" marks, open upload states, held AI edits.
3. List both clouds (the ones connected). For every photo, record in which cloud its two objects are.
4. Add every photo that has a details file and is not in the catalog, with its collections, subjects, favourite mark and
   AI source from that file. Never add one whose content the catalog has, also as deleted (the existing rule: a deleted file is
   never imported again).
5. A photo in the catalog that is in **no** cloud stays in the library, with its edits, collections and people, as "waiting for its file". The app lists these
   by name and date: "never uploaded" when the catalog copy never saw it verified, else "missing in both clouds", which is an error that the backup page
   keeps showing. When the same content arrives later (from its card, a dropped file, or the old Mac's last uploads) it completes the photo. For that, the
   import no longer counts a waiting photo as already imported. Purged photos are not in this list: their rows stay as they are, so they never come back from a card.
6. A photo that is in one cloud only stays. After Fill in it is uploaded to the other cloud.
7. Photos that were imported on this Mac before it had any keys ("Set up later") are not lost: after Load they are added to the recovered library, with their
   edits and collections. Their files are not moved.
8. Recently Deleted starts its 30 days again, so nothing is purged because an old copy came back.

A cloud copy that is connected later is listed first, and photos that it already has are matched and verified. Only what is really missing is encrypted and uploaded. No
second copy of the library goes to a place that has one.

A photo that is missing in the clouds is never a reason to delete anything there.

No catalog copy is uploaded until Load has finished, and never one of an empty catalog. (This also fixes the case today.)

**Fill in** runs in the background, newest photos first, and goes on after a restart:
- Download each original, check it against `contentHash`, make its thumbnails with its edit, and keep it in the library
  folder. Until then the grid shows a quiet grey tile with the date in place; a click on it moves it to the front of the queue.
- The checksums of the encrypted file are taken from the download where the catalog does not have them, and both clouds are then checked
  with the normal `verify`. A photo counts as safe only after that check, so no card is cleaned on a guess.
- Faces keep their people from the catalog copy. Only photos that came from details files are scanned.
- The disk is never filled: Fill in stops keeping originals when less than 20 GB is free. It then makes the thumbnails and
  lets the original go, but only one that is verified in both clouds. "Space on this Mac" will replace this rule.
- The backup page shows it: "Bringing back 120 of 500. You can use Album now."

### 3. One active Mac

- Load ends with new library information that names this Mac as the active one. From then on the other Mac is not active.
- A Mac reads the library information at the start, every hour, and before it uploads a catalog copy or deletes anything in a
  cloud. No answer from the cloud means no change of state.
- The Mac that is not active: finishes the uploads of photos that it already has (they only add objects, so no photo is stranded), and stops
  catalog copies, deletes in the clouds, imports and edits. Looking, searching and saving as JPG still work. It says: "This library is now used on
  "New MacBook". This Mac shows it, but does not change it." with the button "Use this Mac again".
- The active Mac looks once a day for details files that it does not know, and adds them as in step 4. So photos that the
  old Mac finished later still arrive.
- "Use this Mac again" is available when the uploads of this Mac are finished. It runs Find to Fill in with the keys that this Mac has, first saves the
  present catalog in a local file, and uses the originals that are already on this Mac after a check of their content. It downloads only what is missing.

- A purge waits until a catalog copy that already knows about it is verified in one cloud, and only then deletes in the clouds. So the newest copy never brings
  back a photo that was deleted for good.

### 4. Test recovery

Settings gets "Test recovery". It asks for the passphrase or the paper key, runs Connect, Unlock, Find and Load into a temporary folder
**without** becoming the active Mac and without writing to any cloud, downloads three random originals from each cloud, checks them, and
deletes the temporary folder. The result: "Recovery works. 500 of 500 photos found in both clouds. Tested with your paper
key." or exactly what is wrong. The page shows the date of the last test.

This is how the owner proves the way back on the real library, and later the gate for "Space on this Mac": originals can leave
the Mac only after a successful test.

### 5. Keys in Settings

```
  Keys
  Your files are encrypted before they leave this Mac.

  Passphrase        Set on 3 March                    [ Change ]
  Paper key         Last checked: never               [ Check ]
  Recovery          Last tested: never                [ Test recovery ]
```

- **Change passphrase:** macOS asks for Touch ID or the login password of the Mac, then the new passphrase twice. The old one is not
  needed: the daily key is in the keychain, so this also helps after a forgotten passphrase. Photos are not encrypted again.
  The old passphrase copy is removed from cloud copy 1. In a place with a delete lock it stays until the lock ends and
  the user removes it with the delete key, together with other files that wait there. The page says plainly: "The old passphrase
  still opens the copy in OVH until you remove it."
- **Check paper key:** type it; the app compares it with the public key and forgets it.
- Both work with no network, except the upload of the new passphrase copy.

### 6. First run

The first page asks one question:

```
  Welcome to Album

  [ Start a new library ]
  [ I already have a library ]
```

"Start a new library" is the flow of today. If the chosen storage already holds a backup, it leads to Unlock, as the lost-key guard
does now. "I already have a library" is the flow above.

### 7. Restore without the app

`scripts/restore.sh` and `docs/RESTORE.md` keep working with every backup, old and new. The word `passphrase` works when there is more than one
`keys/daily-identity-*` file of the same key: the script tries them newest first with one question. `docs/RESTORE.md` describes the new objects.

## Safety of an existing library

The rule: the library must survive.

- The update changes no original, no existing object in a cloud, and no key.
- Before any migration, and before "Use this Mac again", the engine writes a full copy of the catalog next to it
  (`catalog-before-<version>.sqlite`) and keeps the last three. If that copy fails, the migration does not run.
- Development and automatic tests use test libraries with local-folder clouds only.

## Independent of the storage: what must hold

- The engine never needs a server of Album for Unlock, Find, Load or Fill in. A storage company stores objects that it
  cannot read.
- "Connect" returns readable places and nothing else. No other step may ask which kind of storage it is.
- The login of a storage company is never a key. It can be reset; the passphrase and the paper key cannot.

## Proof that it works

- A round trip with two local-folder clouds: a library with photos, a video, edits, collections, named and hidden people, favourites, an AI edit,
  Recently Deleted and purged items; throw the app folder away; recover with the passphrase, and again with the paper key only. The tables are the same,
  except for paths and upload states.
- Photos added after the last catalog copy; photos never uploaded; one cloud unreachable; one object missing in one cloud; a damaged, an empty and a
  too-new catalog copy; a forged library information object.
- The process is killed at each step of Load and during Fill in; the next start is either before or after, never between.
- A purge just before the loss of the Mac; Recently Deleted older than 30 days; a waiting photo that comes back from its card with its edits; photos imported
  before the keys; the second cloud connected a day later (no duplicate objects); a catalog moved to other hardware; two Macs writing the first library information.
- Two engines on one backup: the takeover, the old one finishing its uploads, and "Use this Mac again".
- An old backup without the new objects; an old app build that reads a new backup.
- `scripts/tests/restore-test.sh` with a changed passphrase.
- By hand: "Test recovery" on a real library with both keys, one after the other.

## Choices that can be changed

These were made while writing this: Test recovery, and its success as the condition for removing originals later; the 20 GB rule; the
old Mac finishes its uploads and then only shows the library; Recently Deleted starts again; waiting photos stay visible; "Back up now"; Cold Archive is left to the
restore document; the active Mac looks for new details files once a day.

## Left to the implementation

The engine API and XPC calls, how the catalog is put in place while the app reads it, the authentication code, how the listing is split into requests, retry and speed,
the exact words (short and human, as in the Album design), and the look within the present Settings and first run.
