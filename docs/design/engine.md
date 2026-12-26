# The engine: import, encryption and backup

Date: 2026-12-20. "Roll" was the working name of Album. The packages, the helper and the folders still have it.
The later documents change parts of this one. Where they differ, the later one wins.

## Intent

A macOS app that makes it effortless and safe to back up photos and videos from a camera card,
and to browse them later. The first supported camera is the Panasonic LUMIX S5IIX. A busy day
can be 10 to 20 GB, so a library can grow to tens of terabytes in some years. The data is
irreplaceable: losing it is the failure that matters. The first version is minimal.

## Goals

- Insert the SD card → the app recognises the camera card and shows only new files.
- Review in a grid or one by one (filmstrip), keep or skip, add to collections.
- Back up automatically: copy to the Mac and verify, encrypt, upload to two independent
  clouds, verify both. Survive network drops, sleep, a dead battery, crashes and reboots.
- Offer to delete files from the card only after both cloud copies are verified.
- Library: a justified-rows timeline with pinch zoom, one search field (⌘K) with
  suggestions (people, collections, subjects, places, dates, lenses, cameras), a photo view
  with an info drawer, collections, and people.
- Fast, cheap, secure.

## Non-goals

- No RAW editing in the app. Editing happens in Lightroom Classic.
- No NAS. No mobile or Windows app (for now). No App Store.
- No sharing, no multi-user.

## Anti-goals (failure even if it "works")

- Any path where a single bug, credential leak or provider action deletes both copies.
- A card cleaned before both copies are verified.
- Backups that silently stop.
- Data that only this app can read.

## Decisions

- Native Mac app; Mac only for now. Developer ID + notarization, outside the App Store.
- Two cloud copies at two companies. The **hot** copy is on an SFTP server, first a Hetzner Storage
  Box (one box ends at 20 TB). The **cold** copy is in an S3 bucket with Object Lock for each
  object, first OVHcloud Cold Archive.
- Encryption with **age** v1: every file is encrypted to two X25519 recipients — a daily key
  (Keychain, with a passphrase-wrapped copy in both clouds) and a paper recovery key. The
  background helper holds only public keys. Remote object names are opaque
  (`YYYY/MM/<id>.age`); an encrypted manifest maps ids to names and metadata.
- **Lightroom Classic** works beside the app: import with "Add"; XMP auto-write.
- **Collections** instead of folders or tags. Storage is organised by year/month automatically.
- App-detected labels are called **Subjects** and shown with icons.
- A **People** tab: view, name and rename people.
- Look and feel: **Soft glass**, black and white only (no colour accents). Photos and videos
  have square corners; all other UI is rounded (8 px controls, 14 px panels). No page
  titles: a centred, fully round search field with a ⌘K hint. A floating icon rail with no
  background: main tabs centred vertically; backup health ring and a settings gear at the
  bottom. Import filmstrip uses on-photo keep/skip/details controls.

## Approaches considered (platform)

1. **Native Swift (chosen):** AppKit for the photo grid, SwiftUI for panels; full access to
   ImageIO, AVFoundation, Vision, Core ML, File Provider, launch agents. Mac only.
2. Tauri (Rust + web UI): cross-platform, but loses Core Image/Vision and makes media and
   Finder integration harder. Rejected: no need for other platforms now.
3. Electron: heavier than Tauri with no gain. Rejected.

## Architecture

```
Roll.app (AppKit shell + SwiftUI views)
  └─ talks over XPC to ─┐
RollHelper (launch agent via SMAppService; runs at login; sole DB writer)
  ├─ Ingest: card detection → scan new files → copy + SHA-256 + F_FULLFSYNC → read-back verify
  ├─ Index: ImageIO metadata, embedded-preview thumbnails, Vision subjects
  ├─ Crypt: age encrypt to staging (once per file)
  ├─ Sync: upload queue → Hetzner (SFTP) + OVH (S3 multipart) → server-side verify
  └─ Catalog: SQLite (GRDB, WAL, synchronous=FULL), daily encrypted snapshot to both clouds
```

In development the app can host the engine in-process (no helper), so the app runs without
signing. Local Swift packages hold all logic so it is testable with `swift test`:

- `RollCore` — models, catalog database, migrations, queries, job state machine.
- `RollCrypto` — age v1 (X25519 recipients, STREAM ChaCha20-Poly1305), keys, manifest.
- `RollIngest` — card detection and identification, scanning, verified copy, metadata,
  thumbnails, Vision subjects.
- `RollSync` — destination protocol, SFTP (Citadel), S3 (Soto), local-folder destination
  for tests, upload queue with resume and verification.
- `RollEngine` — orchestration of ingest → encrypt → upload → verify → card-clean gate,
  catalog snapshots, power/network policy; used by the helper and by in-process mode.

## Safety rules (from research)

- The helper never holds remote delete rights. S3 credentials: put/get only; Object Lock in
  compliance mode with a rolling retention. Storage Box: one sub-account for upload; the main
  account and API token never live on the Mac.
- A file is eligible for card deletion only when the local copy, Hetzner (`sha256sum` of the
  ciphertext over SSH) and OVH (`HeadObject` full-object CRC64NVME) are all verified. Only a
  user action deletes card files, after re-checking that the card file is unchanged.
- Copies: temp file → F_FULLFSYNC → read back with F_NOCACHE and compare hash → rename →
  directory fsync → commit state.
- Each file is encrypted once; the ciphertext stays in staging until both clouds verify it.
- "Missing locally" never means "delete remotely".
- Every step is idempotent and resumable; the helper may be killed at any point.
- Lid-close sleep cannot be prevented: every step must survive interruption.

## Milestone 1 (the first version)

Safe import and backup, plus browsing:
card detection, review (grid + filmstrip), collections, verified copy, metadata,
thumbnails, Vision subjects, age encryption, uploads with resume to Hetzner and OVH with
server-side verification, card-clean gate, catalog snapshots, library grid with zoom, search,
photo view with drawer, collections view, people tab shell (no face recognition yet),
settings and first-run setup (keys, paper key, destinations), health indicator.

## Later milestones

- Faces: Apple Vision detection + AuraFace (Apache-2.0) embeddings, date-aware matching for
  children, clustering, naming (People tab becomes live).
- Finder folder: File Provider replicated extension with on-demand download and eviction.
- Lightroom Classic: read XMP ratings/labels, sidecar backup, watched export folder.
- Integrity: scheduled scrubs, weekly canary restore, external dead-man's-switch alerts.
- Places: LUMIX Sync GPS, time-matching with iPhone photos, MapKit search.
- Free-text search with SigLIP2 embeddings. Sparkle updates. Notarized release pipeline.

## Left to the implementation

Exact schema, module boundaries inside packages, part sizes and concurrency limits (start:
64 MiB parts, 4 S3 parts in parallel, 2–4 SFTP connections), thumbnail sizes (256/512/1024
px + 2560 px preview), and visual details within this look.
