# Masks, presets, groups, and an empty card

**Date:** 2026-12-25.
**Builds on:** `look.md` (look), `raw-tones.md` (light tone, "Enhanced").

## Why

Album should be enough to edit without Lightroom. The essentials are missing: a change to one part of a photo, presets
(also one's own Lightroom files), one colour alone, a histogram, undo, one edit on many photos, bursts that do not fill the
library, a place name, and a way to empty a card after an import.

**Goals:** the essentials of Lightroom for a hobby photographer, on a screen that stays calm. **Not in this work:** LUT files,
masks by colour, brightness or depth, masks inside Lightroom presets, other segmentation models.

## Rules for all of it

- The original file never changes. An edit from before renders exactly as before.
- Words: sentence case, plain, short, no jargon, no exclamation marks. Look: bare solid icons, flat controls, no borders,
  shadows or gradients on controls, square photos.
- Everything works on macOS 26.0. What needs macOS 27 waits for a second build with Xcode 27 (section 2).
- The importer's editor has presets, mixer, histogram and Auto. Masks and the white balance picker are only in the library's
  photo view: the importer renders in the engine, over XPC.

## 1. The recipe, version 3

`EditRecipe` gets a colour mixer, one applied preset and masks. A version 1 edit keeps its older tone sliders; adding a
mask, a preset or a mixer value does not change that. New fields are left out of the JSON when they are empty, so the
stored text of an edit without them does not change shape. With one of them the text says version 3, and an older tone has a
key of its own (`olderTone`): an Album that has no masks then refuses to share the photo, and does not leave its mask out.

**Render order.** Decode with white balance and exposure → light tone → *mask light* → detail → vibrance and saturation →
mixer → *mask colour and detail* → look (dehaze, clarity, black and white, curves, toning) → crop → vignette and grain.
Mask light works on the scene light inside the RAW decoder (as `LightTone` does), so a dark sky gets its clouds back and not
grey. The photo without new content takes exactly the path of before.

## 2. Masks

A row at the top of the Edit part: **All**, one small square for each mask, and a plus. A square shows the photo, faded
outside of the mask. Under it: "All", "Mask 1", "Mask 2".

- **Plus** shows four icons under the row: Click, Brush, Linear, Radial. Click is on at first. A name comes as a tooltip.
  They stay while a mask is selected, to add to it.
- **Click:** the thing under the pointer lights up (the rest gets darker). A click makes a mask of it; a click on a thing that
  has a mask selects that one. `⇧` click adds to the selected mask, `⌥` click takes away.
- **Brush:** the first stroke makes the mask, the next ones add, `⌥` takes away. "Size" slider; `[` and `]`.
- **Linear:** drag a line: full at its start, gone at its end. **Radial:** drag from the middle: full inside, gone at the edge,
  with a "Soft edge" slider. Both have handles afterwards.
- **A selected mask** has only Light (exposure, contrast, highlights, shadows, whites, blacks), Colour (temperature, tint,
  vibrance, saturation; all from -100 to 100) and Detail (sharpness, noise). Then "Everything else" (a switch: the mask is
  what is outside), "Reset" and "Delete mask". "All" brings back the tools of the whole photo.
- The pointer on a square shows the area on the photo: the rest gets darker. The same for a moment after each change of it.
- Several masks can overlap; each one adds its change. A mask stays on its place in the photo when the photo is cropped or
  turned. Esc leaves the tool, then the mask. Delete deletes the selected mask, never the photo then.
- A mask is stored with the edit: pictures as small grey PNGs (long edge 1536), strokes and gradients as numbers. At most 20.

**Without macOS 27.** Click finds what stands out (`VNGenerateForegroundInstanceMaskRequest`: people, animals, large
objects). A click beside them says once per photo: "With macOS 27, you can click on anything." On macOS 27, in an app without
its finder: "Click finds people, animals and large objects." Nothing stands out: the Click icon is pale and Brush is on at
first. A stored mask renders on every system.

**With macOS 27 (build 2).** The same protocol (`ThingFinder`) gets a finder on `GenerateIterativeSegmentationRequest`,
compiled only with the macOS 27 SDK and used only there. Until Apple's model is downloaded, Click works as above.

## 3. Presets

Two words at the top of the panel: **Edit** and **Presets**.

- A list of pictures, two in a row: this photo with each preset. Groups: "Yours", each imported group, "Album" (None, Soft,
  Film, Warm, Cool, Rich, Black and white, Hard black and white). The pointer on one shows it on the photo; a click uses it;
  a click on the used one, or "None", takes it away. Trying five presets never adds them up.
- A preset is a layer under the user's own sliders: its values are added to them, so the sliders stay the user's own. With a
  preset on, "Amount" (0 to 100) is at the bottom. The edit keeps a copy of the preset, so a deleted one changes no photo.
- At the bottom: **Save as preset** (a name field; it takes everything but crop, masks and lens) and **Import** (files or
  folders; or drop them on the list). Own and imported ones have a trash icon under the pointer; the message has Undo.
- **Lightroom files** (`.xmp`, `.lrtemplate`): light, incremental temperature and tint, vibrance, saturation, texture and
  clarity, dehaze, sharpness, noise, mixer, black and white mix, curves (all, red, green, blue), toning (shadows, midtones,
  highlights, all), vignette, grain. What Album leaves out is said in one line under the list: an Adobe profile, a mask,
  point colour, camera calibration. An Adobe profile file is refused with its reason. Adobe's own files are never in the repo.
- Presets live in the catalog, so the backup has them.

## 4. The Edit part

- **Histogram** at the top of Light, also a tool: dragging in its five zones (blacks, shadows, exposure, highlights, whites)
  moves that slider; a double-click sets it back. Two marks say when a part is lost in black or white. For the whole photo only.
- **Auto** beside Light and beside Colour; pressed again, it takes its values away.
- **White balance picker** beside Colour: a click on something grey or white in the photo.
- **Mixer** after Colour: eight dots (red, orange, yellow, green, aqua, blue, purple, magenta), three sliders (hue,
  saturation, light) for the chosen one, a small dot under a changed one. Its picker chooses the colour under the pointer.
- **Undo:** `⌘Z` and `⇧⌘Z` for each step (one drag of a slider is one step), while the photo is open.
- **Copy an edit:** `⌘C` takes the edit of the photo, `⌘V` puts it on the open photo or on all chosen ones, also from the
  library. Crop and masks are not copied and stay as they are where they are pasted. `⌘Z` takes a paste back.

## 5. Groups of similar photos

- In the Library page (no search, no album, no favourites) photos that belong together are one tile with a number at the top
  right. A click on the number opens the group in its place; a click on it again closes it.
- Together: the same camera, at most 10 seconds after the photo before, and alike (Vision feature print, distance at most 0.4).
  A test with real photos gave about a quarter fewer tiles, and only small groups. Videos and AI edits are never in one.
- On top: the photo the user chose; else the newest favourite; else the sharpest.
- In the menu of a photo: "Put on top", "Take out of the group"; with several chosen: "Group". What the user did by hand is
  never undone by the engine.
- A closed group is its top photo: delete, albums, share and save touch only that one. Album never deletes from a group itself.
- In the photo view, a row under the photo has the pictures of its group. A photo with AI edits keeps its AI row instead.
- The engine finds the groups in the background after an import and once for the library that is there.

## 6. Location

A row with a pin in the Details panel: the place, or "Add a location". A click turns it into a text field; Return saves, Esc
goes back, an empty text takes it away. It works for photos and videos. The search finds it. It stays in Album: no exported
file and no shared link has it.

## 7. Delete everything from the card

The sheet "Delete the backed-up files from the card?" (after an import, and from "Clean card") gets a third choice, in words:
**"Delete all 126 from the card"**. It shows only when it would delete more than the main button.

- When the card has photos that are not in Album, the sheet asks once more: "14 photos are only on this card" / "They are not
  in Album. After this, nobody can bring them back." with "Back" and "Delete all 126". With none, it deletes at once.
- A photo that is in Album but whose backup is not checked yet is never deleted, also not here: it stays, and the sheet says so.
- The app sends the number that the user saw. The engine counts again on the card and refuses when more files are not in Album.
- "Not in Album" is a fact about the content: a file whose content is in Album counts as in Album, whatever the card or the
  camera says. A file that nobody can read stays. When the card changes, the question closes.
- It never runs during an import. Files that Album does not know stay on the card, as today.

## Proof that it works

Unit tests for each rule above; pictures compared in numbers (a mask changes nothing outside of it; an edit of before renders
byte for byte as before); an update of an existing library; the app checked by eye in light and dark; then all tests.
