# Space on this Mac, storage and cameras, sharing

Date: 2026-12-24. Recovery has its own design, `recovery.md`.
Everything marked "call" was decided while writing this and can be changed.

## A. Space on this Mac

The original leaves the Mac when it is safe elsewhere; browsing and editing stay immediate.

1. **Setting.** "Keep all originals" (default, also for an existing library after the update) or "Keep originals up to N GB" (steps
   10, 25, 50, 100, 250, 500, and a typed number). It is `EngineConfig.originalsLimit` (bytes; absent = keep all). The old
   30-day rule (`evictionEnabled`, `keepLocalDays`, `localCacheBytes`) removes nothing, and `evictionEnabled` is always written
   as false: an older Album that opens this library would else remove originals by that rule, without asking the places.
   Before a limit is set, Album says how many originals and how many GB leave. It counts apart: those that leave now, those
   that leave after Album made their small copy, and those that are not in both places yet. When Album cannot make the small
   copies now (power, heat, free space), it says that too. When nothing can leave yet it says that first. It asks both places
   for that: one that is away, or that does not answer within a few seconds, is named. It counts again at
   the answer, and asks again when more would leave. Only the last choice counts: a new one ends all that an older one still
   waits for, and "Keep all originals" is always the last write. An error saves nothing, and the page says so.
2. **Order.** Least recently used first: used = imported, opened, edited, saved as JPG, or opened in the Finder folder. Favourites get no
   special treatment. `pinned` still holds a file.
3. **Never removed** unless all of this is true, read again right before each removal, one file at a time:
   - two backup places are configured (`BackupRule`), and at least one can be read at once (not Cold Archive);
   - the last recovery test succeeded, not more than 180 days ago, with the keys (also passphrase and paper key) and the
     places that are in use now;
   - this Mac is the active Mac, no recovery or Fill in is running, and uploads are not paused by the user;
   - both places answer **now**: `verify` is true for the original and the sidecar on both. No answer = no removal;
   - the local file still hashes to `contentHash` (a damaged local file is reported, never silently dropped);
   - the editing copy (photo) or the small video (video) exists, opens, and belongs to this content;
   - its card is clean (no card file of it is left un-cleaned) or the import is 7 days old. A card file whose original
     left later is cleaned only after both places confirmed the photo again;
   - it is not waiting for its file, not deleted, not held, has no open upload, and no share still needs it.
   The catalog is changed first, then the file is removed (a crash leaves an extra file, never a missing one). When macOS
   does not let a file go, the next try is one day later. The same when both places read a file back so slowly that the first
   answer is too old before the second one comes. While a place is away, it is asked before an original is read again, and the
   pause between two looks grows.
   "Delete now" and the 30 days of Recently Deleted have the same care for the file: only the file that was read and has the
   right content goes to the Trash. Another file at its path stays.
4. **Editing copy.** 2560 px on the long edge, scene-linear, log-encoded 10-bit HEIC, with the tone curve and white balance data the edit
   renderer needs (`EditingCopy`). Made for every photo after its import and, in the background, for the photos already in the library, also with "Keep all":
   it is encrypted and goes to both places as a third object, `YYYY/MM/<remoteID>.edit.age`. It never counts for "safe".
   Small copies are made only on power, when the Mac is not hot, with 20 GB of free disk space, and while no import runs; a
   running encode ends in order when one of these changes. The catalog says "interrupted" right before an encode begins, not
   while it waits for its turn: a copy that took the Mac down is tried once more, a day later and after all others, and then
   only when the user asks for it.
   The way out of a full disk: originals that have their small copy already leave first. The copy of a photo (about 1 MB)
   whose original leaves right after it needs only 10 GB of free space. No video is encoded for the limit below 20 GB.
5. **Small video.** 1080p HEVC, made only when a limit is set (call), never backed up (call): it can be made again from the original.
6. **What uses them.** Without the original on the Mac: the edit panel opens the editing copy at once and saves edits and thumbnails from it;
   zooming past its size, Save as JPG and AI edits download the original. A video plays its small copy; "Download original" gets the full one.
   With the original on the Mac nothing changes.
   A download ends when nobody waits for it any more, and at most two load at the same time.
7. **Coming back.** An original that is downloaded returns to its place in the library folder after its hash was checked, and counts as just used.
8. **Finder.** One folder for the user: "Album" in the Finder sidebar. Settings shows that one; the page no longer presents `Pictures/Roll Library` as a second
   place, only as a small "Where originals are kept" line. Nothing is moved.
9. **Recovery.** Fill in downloads editing copies and makes thumbnails first, then originals newest first until the limit (or all). This replaces the 20 GB
   rule for a library with a limit; the 20 GB floor of free disk space stays in every case. One exception: below it, Fill in may
   make a small copy when the larger original would come in its place. The reserve of 2 GB stays.
10. **Words in Settings.** The used space, the limit, how many originals are only in the backup, and, when nothing can be removed, the reason in one sentence
    ("Test the recovery first").

## B. Storage and cameras

1. Two places, `hot` and `cold` in the catalog (the ids never change). **Each** can be SFTP, S3 or an external drive.
2. **One place only:** backups run; nothing is "safe", no card is cleaned, no original leaves. The app says calmly "One backup place. Add a second one to clean
   cards." It is no error, and the first run can finish with one place.
3. **External drive:** a folder on a volume, with the volume's UUID saved. Missing volume = "Connect <name>", quiet and waiting, never an error, never a
   folder made on another disk. Verified by reading the file back from the disk (no cache). Never the start-up volume, never the volume with the library (call).
4. **S3 anywhere:** endpoint, region, bucket, key, storage class. When the server returns no CRC-64/NVME for an object, the app reads the
   object back and compares it. A **different** checksum is always a failure, never "not supported".
5. **SFTP anywhere:** when the server has no `sha256sum` over SSH, the app reads the file back and compares it.
6. **Delete lock:** an S3 place can have one. The connection test reads it from the bucket when it can. With a lock, permanent deletes work as today (pasted key, 7
   days or the bucket's own time). Without one, permanent deletes use the normal key. A saved `cold` S3 place without the new field counts as locked.
7. The saved settings of an existing library decode and behave exactly as before.
8. **Cameras:** any camera card with a `DCIM` folder, plus Sony videos in `PRIVATE/M4ROOT/CLIP`. RAW types: every extension that macOS decodes (CR2, CR3, NEF, ARW,
   RAF, ORF, RW2, DNG, PEF, SRW and so on). `allowedCameraModels` empty = any camera; the old default `["DC-S5M2X"]` reads as empty. A volume that is a backup place is never a card.
9. A camera without a serial number must never make the app skip a new photo as "already imported": such a match counts only with the content hash.

## C. Sharing a collection

1. **Where:** a separate S3 bucket without a delete lock ("Sharing storage" in Settings), its own key. It never holds backups, and the app refuses a bucket that is a backup place.
   The backup buckets are never public.
2. **Link:** `<public address>/s/<share id>/index.html#<link key>`. The part after `#` never leaves the browser. Share id: 128 random bits. Link key: 256 random bits.
3. **What is stored:** the page (static, no other server, no tracking), and encrypted files with random names. Titles, names, dates and counts are inside the encrypted list.
   Each object is public-read; the bucket itself is not listable. When a provider has no object ACLs, a "Public address" field takes its address.
4. **Encryption** (WebCrypto only, no library): `ikm = linkKey`, or with a password `linkKey || PBKDF2-HMAC-SHA256(password as NFC UTF-8, salt, 600 000, 32)`;
   `shareKey = HKDF-SHA256(ikm, salt, "album-share-v1")`; per file `HKDF-SHA256(shareKey, fileID, "album-share-file-v1")`; AES-256-GCM in 1 MiB chunks, 12-byte nonce = 11-byte big-endian
   counter + 1 byte that is 1 for the last chunk, so a cut, reordered or swapped file fails.
   A file id is random and new for every new content (also when a file is encoded again), and the list carries 16 new random bytes in its id, so no key and nonce are ever used twice.
   The storage company also serves the page, so the app never claims that it could not see a shared photo.
5. **What people get:** a grid of previews (2048 px), one photo at a time with arrow keys and swipe, "Download JPG" (full size, with the edits, **no location**), "Download RAW" when it is on.
   Password page when there is one. Works in current Safari, Chrome, Firefox and Edge, on a phone too. Videos play as 1080p H.264, up to 300 MB each; a longer one is left out and the app names it before sharing (call).
6. **RAW** is on by default, with a switch per link and the sentence "RAW files contain the camera's serial number, and the location if the camera saved it."
7. **A link is a snapshot.** The app shows "3 changes since you shared" and "Update link": same link, new list, only new or changed files are uploaded, removed ones are deleted. The new list is written last.
8. **Stop sharing** deletes every object of the link, lists again to prove it, and says so. When the storage does not answer it says "still public" and tries again until it is done.
9. A photo that goes to Recently Deleted leaves all links at once (call).
10. **Password:** the app suggests a strong one and can show it once; it saves only the derived key. A person with the link can try passwords without a limit, so short ones are refused (under 8 characters).
11. The catalog keeps shares, their keys and their objects (so a recovery can also update or stop them). Only the active Mac changes them.
12. Uploads run in the engine, after backups, with the same pause and network rules.
13. **Settings → Sharing:** the storage form, and "Test sharing": puts a small public page, reads it without a key over HTTPS, checks its type, deletes it, checks that it is gone, and says exactly what is wrong.
