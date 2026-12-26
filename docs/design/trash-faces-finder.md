# Pause, delete, RAW editing, faces and the Finder folder

Date: 2026-12-22. Extends `engine.md`; where they differ, this file wins.

## Why

The first real backup showed three gaps: no way to stop uploads while choosing what to keep, no
way to delete, and a delete lock that was too long for a library that people clean up. This
document also adds faces, the Finder folder, the lost-key guard, the background helper and photo
editing.

## Decisions

- The Object Lock retention is the default of the bucket: COMPLIANCE, **7 days**. Roll sets no
  per-object retention. A change of the default counts only for new objects: files that were
  uploaded before it keep their older, longer lock.
- **Pause uploads**: a button on the backup screen; paused stays paused across restarts until
  "Resume". Copies to the Mac continue while paused.
- **Delete:**
  1. Select files, press ⌫ (or Delete in the photo view), confirm.
  2. Files go to **Recently Deleted** for **30 days**: hidden from Library, People, Collections and
     search; their pending uploads stop; "Restore" brings them back.
  3. After 30 days, or "Delete now": Roll moves the Mac original to the macOS Trash and deletes the
     copy on the SFTP server (snapshots that the server makes can keep it longer).
  4. OVH: Roll stores **no OVH delete key**. When files are past their lock, Recently Deleted shows
     "N files ready to remove from OVH". The user pastes a delete-capable access key and secret;
     Roll deletes every version of those objects and forgets the key.
  5. A file that never reached a cloud is only removed from the Mac.
  6. A deleted file is never imported again from a card (a tombstone row stays).
  - This replaces the rule "no code path calls a remote delete API" with: **remote deletes happen
    only for assets the user deleted, only after Recently Deleted, and OVH deletes only with a
    key the user pastes for that one action.**
- **RAW editing is now in scope** (reverses "No RAW editing in the app"). Photos only, non-destructive,
  originals never change. Lightroom Classic stays supported.
  - Engine: Apple Core Image RAW (`CIRAWFilter`), which decodes `Panasonic LUMIX DC-S5M2X` RW2
    natively (checked on macOS 26: decoder versions 7 and 8, lens correction and noise reduction
    supported). Chosen over LibRaw (weaker results, no Apple pipeline) and RawTherapee/darktable
    (GPL, C/C++ glue).
  - Photo view opens with a right panel with two tabs, **Edit** (default for photos) and
    **Details** (the content of the info drawer). Videos show Details only.
  - Edit sections, each with an **eye** toggle (show the photo with or without that section) and a
    section reset: Light (exposure, contrast, highlights, shadows, whites, blacks), Color
    (temperature, tint, vibrance, saturation), Detail (sharpness, noise reduction), Optics (lens
    correction). A **Before/After** toggle (`\` key, as in Lightroom) and **Revert to original**.
  - Library thumbnails show the edited look. Edits live in the catalog, so catalog snapshots back
    them up to both clouds.
- **Faces** (as `engine.md` planned): Apple Vision detection and landmarks; AuraFace-v1
  (`fal/AuraFace-v1`, Apache-2.0, `glintr100.onnx`, 512-D) embeddings through ONNX Runtime;
  date-aware matching so the changing face of a child stays one person; People tab: view, name, rename,
  merge (giving two people the same name merges them), hide. The model downloads on first use
  from the official repo, checked against a pinned SHA-256.
- **Lost-key guard**: Roll never makes a second key set for a backup that already has one. If a
  saved destination already holds `keys/daily-identity-*.age`, key setup offers **Restore keys**
  (passphrase + paper recovery key) instead of new keys. A destination that holds a key file for
  other keys than the current ones gets no uploads and shows why.
- **Helper**: the team-signed build runs the engine in `RollHelper` (SMAppService launch agent) so
  backups continue with the window closed.
- **Finder folder**: a read-only File Provider domain "Roll" in Finder's sidebar with
  `YYYY/MM/<originalName>` originals (not edits, not deleted files). It talks to the helper over
  XPC; eviction stays off.

## Left to the implementation

Slider ranges and render mapping, face thresholds (start: cosine ≥ 0.45 to a person's faces within
±180 days, min face 80 px, show a person at 3+ faces), panel layout within the Soft glass look.
