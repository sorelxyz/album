# AI edits, export, favourites and faster uploads

Date: 2026-12-24. This document adds to `look.md`; where the two differ, this one wins. The principles there still hold: elegant, minimal,
black and white, no borders, shadows, gradients or glass on controls, bare icons, few short human words, light and dark,
keyboard, VoiceOver, 720 × 540 and up, Reduce Motion.

An update of an existing library must not lose, move or change an original, an edit, a person, an album or a finished backup.

## 1. Data

- One new migration at the end, `m5-favourites-ai`. Never edit `v1`, `m2-edits`, `m2-delete`, `m2-faces`.
- `asset` gets `isFavourite` (bool, default false), `aiSourceID` (the photo an AI edit was made from, always the first
  original, never another AI edit; set to null when that row goes), `aiPrompt` (text, null for all other assets) and `aiHeld`
  (bool, default false: the backup of this AI edit has not started yet).
- The app opens the catalog read-only and the helper migrates it. After an update the app can open the catalog before
  the new helper has migrated it. The app must then wait and try again without an error message, and never crash or show an
  empty library as the truth.
- `RollEngineAPI`, the XPC client and server, `PreviewEngine` and the test stubs get:
  - `setFavourite(assetIDs: [Int64], isFavourite: Bool)`
  - `addAIEdit(sourceID: Int64, imageFile: URL, prompt: String) -> Int64`: copies the file into the library with
    `VerifiedCopier` and makes an asset of it. Source is resolved to the first original.
  - `releaseAIEdits(ids: [Int64])`: the backup of these starts.

### AI edits as assets

- An AI edit is a photo of its own: file `<name of the original> AI <n>.jpg` in the original's month folder, the
  original's capture date, time zone, camera and people, its own thumbnails, `aiSourceID` and `aiPrompt`.
- It stands directly after its original in every grid, in the order it was made.
- It is held (`aiHeld`): it has no upload jobs until `releaseAIEdits`. The engine releases every held AI edit at its start, so a
  crash never leaves one without a backup. One that went to Recently Deleted while held gets no jobs; its restore releases it.
- The face scan leaves AI edits alone (they would count people twice); the people of the original are copied to it.
- `Sidecar` carries `aiSource` (remote id of the original), `aiPrompt` and `isFavourite` as optional fields.

## 2. Upload to cloud copy 1 (SFTP)

Measured before: 2.5 MB/s, against 7.5 MB/s for cloud copy 2 on the same line. Causes: 16 × 32,000 bytes in flight, a new
login for each upload and each check, one file at a time.

- Connections stay open and are used again by the next upload, check and command. They close after about a minute without
  use, and on an error the next call opens a new one. Host key pinning stays exactly as it is.
- Much more data in flight on one handle (start from 8 MiB and measure). `SFTPResumeState.resumeOffset` depends on the
  window; a `.partial` and resume state written by the build before this one must still resume or start again safely.
- Three files at a time for SFTP. At most 6 SSH connections to a server (a Hetzner Storage Box allows 10). S3 keeps its own parallelism.
- Both SHA-256 checks stay: the `.partial` before its rename, and `verify` after.
- Pause, Low Data Mode, delete, engine stop, the watchdog and a changed destination act on every file in flight. No job runs
  twice at once. The backup page and the circle show the sum of all files in flight, and their speed.

## 3. AI edits

### Service

- Google's image model through OpenRouter, always. Default model `google/gemini-nano-banana-3`, one constant.
- `POST https://openrouter.ai/api/v1/images` with `model`, `prompt`, `input_references` (data URLs), `resolution`
  (`1K`, `2K`, `4K`), `aspect_ratio` (the model's list), `response_format: "b64_json"`, `n: 1`, and
  `provider: { "data_collection": "deny" }`. The answer is `data[0].b64_json`. Errors can also come with status 200 in `error`.
- `GET https://openrouter.ai/api/v1/key` checks a key without making a picture.
- No app title, referrer or other detail about the user is sent. No metadata of the photo is sent.
- A paid call is never repeated on its own, except once after 429 or 503 with a short `Retry-After`.
- The key is in the login keychain only: never in a file, a log, an error text, or a message to the helper.

### Exactness

The first goal is that the photo stays the photo.

- With a painted part: only a crop around it is sent (with room around it, in a ratio the model knows). The answer is resized,
  aligned to the original, matched in colour at the border, and blended inside the painted part with a soft edge. **Every pixel
  outside the painted part and its soft edge is the original's.**
- Without a painted part: the whole photo is sent. The answer is aligned and compared with the original. Where nothing
  changed, the pixels of the original stay. Where the whole photo changed (evening, fog), the answer is used, with the fine
  detail of the original where both agree. The result has the size of the original.
- The start picture is the photo as shown, with its edits and its crop, at full size. The result is saved as JPEG, quality 0.98, sRGB
  or Display P3 like the start picture.

### The black screen

- Way in: with Edit open, a quiet box is under the photo: "What should change?" with a round send icon. A click on it, or the
  key A on an open photo, turns the AI on. Videos have no AI.
- The change is one smooth movement (about 0.35 s, ease in and out; a plain fade with Reduce Motion): the window turns
  black, the panel leaves to the right, the photo grows to its place, and **the box stays where it is**: it moves and
  widens from its place under the photo to the bottom centre, and never jumps or blinks. The way out is the same movement back.
- Layout: a top bar of the usual height, then the photo, then the row of pictures, then the box at the bottom centre
  (at most 640 pt wide). The box has the same place for horizontal and vertical photos. The photo never goes under the bar, the row or the
  box: a vertical photo stops above the box.
- One close icon (bare, no words) in the top bar, at the place of the photo page's last icon at the right. Esc does the same.
  The three window dots stay at the left. There is no Cancel, Done or Save.
- The box: placeholder "What should change? Paint to choose a part", with a painted part "What should change here?" and "Clear",
  after an answer "What else?". Return or the send icon sends. While it works, the send icon is a stop icon, the photo has a quiet
  moving light, and the text stays readable. After an error the text is still in the box and one line above it says what happened.
- Painting: directly on the photo, with a round brush cursor. What is not painted gets dark. ⌥ takes away. Two fingers up or down, or
  `[` and `]`, change the size. ⌘Z takes back the last stroke.
- The row: "Original" with its word under it, then each AI edit of this original, oldest first. The shown one is bright, the others are
  dim. A click shows one, the pointer over one shows it for that time. With the pointer on "Original" (or while `\` is held) the photo has
  the tag "Original". At its end a repeat icon makes the last answer again. The next message starts from the picture that is shown.
- **Every AI edit is saved at once**, without a question. Each AI picture in the row has a small trash icon at its top right; the original
  has none. It moves the edit to Recently Deleted, with Undo. The original is never touched.
- On the way out: the photo page shows the picture that was shown last, and the backup of the new edits starts (`releaseAIEdits`).
- Without a key: the box says "The AI needs your OpenRouter key" with the button "Open Settings".

### In the library and on the photo page

- An AI edit has a small white four-point star at its bottom left in the grid.
- On the photo page (Edit closed), a photo with AI edits, and an AI edit, show the row under the photo: the original with "Original" under
  it, then its AI edits with the star. A click goes there.
- The details of an AI edit say what was asked.

### Settings

- A part "AI": "Google's image model makes the AI edits, through OpenRouter. OpenRouter charges you for each edit."
  A secure field "OpenRouter key", then "Save"; when a key is there: dots with its last four characters and "Remove".
  The key is checked when it is saved. Below it: "The key works. It is only in the keychain of this Mac." or what is wrong. "Get a key" opens
  the page on openrouter.ai.
- No message about Google anywhere else.

Not in this round: masks for the sliders.

## 4. Edit panel

- The parts of the list are always open. Crop is first and cannot be folded.
- Crop: a row of shapes (Original, Free, 1:1, 4:5, 3:2, 16:9, 5:7) with the words under them, then turn left, turn right, flip, flip,
  and at the right the lines icon and "Auto"; then the sliders Straighten, "Up and down", "Left and right".
- The thirds lines show only while something moves. A pale grid icon at the top right of the Crop part keeps them on or off.
- "Up and down" and "Left and right" (−100…100) correct converging lines like Lightroom's vertical and horizontal
  perspective, in the recipe (old recipes read as 0) and in every render: preview, thumbnails, importer, export. The
  middle of the photo stays in the middle, and there are never empty corners.
- "Auto" finds the lines in the photo and sets the three sliders; when it finds nothing it says so in a short message.
- The lines icon lets the user draw two (up to four) lines on the photo along edges that should be straight; the sliders are then set.
- "Hold for before" is gone. Press the photo and hold it: the original shows with the tag "Original". `\` does the same.
- "Reset" shows at the bottom only after a change. No question before it; the message has Undo.

## 5. Save as JPG

- An icon (box with an arrow up) in the photo page's bar and in the selection bar; ⌘E. It opens the panel at the right.
- Headline sentence: "Save this photo as a **medium** JPG in **Downloads**, without the location." (for several: "Save 12 photos as …").
- Rows: Full size, Large (3840), Medium (2048, first choice), Small (1080) with their pixels and the size of the file, Custom (long edge in
  pixels). A toggle "Keep the location in the file", off. The folder is a word to click. The choices are remembered.
- "Copy" puts the picture on the clipboard, "Save" writes it. Never overwrite a file: add a number. The message has "Show in Finder".
- With the edits, crop and tilt, sRGB, quality 0.9. Without the location the file also has no serial numbers.

## 6. Favourites

- A heart in the photo page's bar, on a photo in the grid under the pointer, and in the selection bar; key F. Filled when it is one.
- In the library a favourite is two rows high in the justified grid and has a small white heart at its bottom right. A favourite
  without room beside it (a narrow window, a panorama) stays one row high. The rows stay gapless and the order of the photos stays
  readable.
- Search knows "Favourites".

## 7. Select several photos

- A drag that starts anywhere on the grid page, also on a photo, draws a selection box: a flat translucent grey fill. Photos it touches are
  selected; the page scrolls at its edges. ⇧ and ⌘ add to the selection.
- A photo that is already selected drags onto an album as before. A press of about 0.25 s on any photo, then a drag, picks that one up.
- The selection bar: "5 selected", Add to album, heart, save as JPG, delete, Done.

## 8. People

- Few people: the wall as it is. Many people (more than about 12): justified rows that get lower from the top to the bottom, until a
  smallest height of about 110 pt; then the page grows downwards with rows of that height. Faces never get smaller towards the right side.
- The pointer on a face shows a closed eye at its top right: "Ignore". The person goes away at once, with Undo, and does not come back for
  naming. Below the page: "3 ignored", which opens them to bring them back. It works on faces with and without a name.

## 9. Importer: the end of the piles

- After the last photo the middle of the page is one large sentence, about 56 pt: "Import **12 photos**, leave **4** on the card." The pale
  words are pale, the numbers are ink and open that pile. Below: "Import" and "Go again".
- "Go again" starts from the first photo; each photo then shows its earlier choice. Both piles have "Go again" under their count to look
  at only that pile. ← from the end shows the last photo.
- Going past the last photo never starts again by itself. With nothing to import the sentence says "Leave all **16** on the card."

## 10. Backup page

- All of it is centred: "109 of 312 backed up" (about 44 pt), "Done by 4:47 PM", one bar with three tones (ink: in both clouds, grey: in one cloud, pale: only
  on this Mac) with the three counts under it, then a wall of small photos, then Pause.
- A photo in the wall is grey and pale until it is in both clouds, then it has its colours. The newest work is visible without scrolling. The wall is
  fast with 20,000 photos.
- Problems, the card that can be cleaned, and Recently Deleted keep a place on the page, in the same calm style.

## 11. Full screen

- On the photo page, the black screen and in the importer: three grey dots at the top left. Under the pointer they get the
  colours and signs of the window buttons and do what those do.
- A double-click on the photo shows it alone on black over the full screen. A double-click, Esc or the green button goes back. ← and →
  work there. The trackpad pinch still zooms.
