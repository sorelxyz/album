# The look

Date: 2026-12-23. The app that was built as "Roll" gets the name **Album** and a new design. Code names, bundle ids and data
folders stay `Roll` (keychain, helper and macOS permissions depend on them). `ai-edits-and-export.md` and
`first-run-and-motion.md` change parts of this document.

## Principles

- Elegant and minimal. Black and white. The photos are the only colour.
- **No borders, no shadows, no gradients, no glass.** Flat fills only. The one hairline is beside the edit and details panel
  and between rows of a plain list.
- Controls are fully round (capsules and circles). Photos have square corners.
- Icons stand alone: no box, ring or circle around them until the pointer is on them.
- Big headlines. Few, short, human words. No jargon, no long explanations on a page.
- Everything works in light and dark, with the keyboard, with VoiceOver labels, and from 720 × 540 up.
- Reduce Motion turns the animations off.

## Tokens and parts (App/Design)

| Part | Where |
| --- | --- |
| Colours, sizes, spacing | `Theme` (`background`, `fill`, `fill2`, `ink`, `muted`, `line`, `onInk`, `inverse…`) |
| Line icons | `Glyph`, `GlyphIcon`, `ForwardIcon`. SF Symbols only where no glyph exists (pause, sound) |
| Buttons | `.buttonStyle(.roll(.primary / .secondary / .plain, small:, onPanel:))`, `IconButton`, `SegmentedPill`, `KeyBox` |
| Headline | `PageHeadline(title:, detail:)`: 30 pt bold, tracking −0.035 em, muted detail on the baseline |
| Panel | `.rollPanel()`: flat `fill`, 18 pt corners. Fields: `.rollField(onPanel:)` |
| Message with Undo | `environment.toasts.show(_, undo:)` |
| Add to album | `environment.albumPrompt = AlbumPrompt(assetIDs:)`, `environment.addToAlbum(_, name:)`, `environment.albums` |
| Top bar | `environment.shell.pageActions` (right), `environment.shell.selectionBar` (takes the whole bar) |
| Dragged photos | `environment.draggedAssets` and `AssetDrag.pasteboardType`; the sidebar opens and takes the drop |

`App/Design/Legacy.swift` keeps old names alive. A screen that moves to the new design stops using them.

Body text is 13.5 pt. Small text is 12.5 pt.

## Window

- A 64 pt top bar: traffic lights, the search field in the middle, the page's actions at the right.
- The sidebar is 90 pt closed (26 pt icons in 50 pt soft squares, centred on the height) and 232 pt open (20 pt icons,
  words, counts, the albums). The open button is at the bottom. The active row is a soft square of `fill`.
- Pages start below the top bar, `Theme.pageLeading` from the sidebar, with their headline. They draw no top bar of their own.
- The photo view and the importer cover the whole window, without the sidebar and without the traffic lights. A back button
  is at the top left, where the traffic lights were.

## Circle

A bare circle in the sidebar. On hover, right of it: "98 of 312 backed up", "Done by 9:20 PM", and Pause or Go on. During an
import: "12 of 98 copied". Done: "All 6,204 backed up". A click opens the backup page.

## Library

- The headline is live: the month and year of the photos at the top of the view, and their place. It changes on scroll.
  There are no day titles between the photos, and no switch for days, months and years.
- One justified grid of all photos, 4 pt gaps, default row height 190. Pinch zooms.
- The time line is at the right edge: the years always, the months on hover; the current month is ink. A click jumps.
- A check at the top left of a photo on hover selects it. With a selection the top bar shows "3 selected", "Add to album",
  delete and "Done". ⌘-click, ⇧-click and ⌘A work. Escape clears.
- Photos drag onto the albums in the sidebar.
- The search result, a person and an album use the same grid with their own headline: name, then count and dates.

## People

- One wall. The size of a face follows the number of photos. The name is on the picture, bottom left, white. Larger faces also
  show the count.
- Below it, one row of faces without a name, "Add a name" under each. A name that exists joins the two.

## Albums

- An open book for each album: the cover photo on the left page, a title page on the right (name, count, dates). Moving the
  pointer over a book turns its pages. The page of an album is a headline and the grid.
- "Collections" is not a word of the app any more: albums.

## Search

- The pill in the top bar opens into one black panel at the top of the window (white in dark). The pill itself grows and
  becomes the top part of the panel: there is no big word "Search".
- Left: the list with group titles (People, Albums, Places, Dates). Right: the photos of the highlighted row, to the edge.
- ⌘K opens it. Arrows move, Return opens, Escape closes.

## Importer

- Top bar: back, "LUMIX card" and "98 new"; "One by one / All"; edit, details, "Import 64".
- One by one: two piles in the bottom corners, Skip at the left and Keep at the right, with a count and a key: **S** skips,
  **K** keeps, **⌘Z** takes back. ← → and a two-finger swipe only look around. A photo can be thrown with the mouse.
- All: every photo of the card. A click leaves a photo on the card (it turns pale).
- Import goes to the library at once. The circle counts. A message says "64 photos are in. You can take the card out."

## Photo

- Bare icons: back, then name and "12 of 6,204"; edit, details, delete at the right. Previous and next show at the edges on
  hover. The background is the window's.
- The panel goes from the top to the bottom of the window. The bar with the edit, details and delete icons ends at its
  left, never above it. The same holds for a photo on a card.
- Edit: one long list in a 304 pt panel with air between the parts. "Hold for before" and "Revert" at the bottom.
- Details: a sentence as the headline. Who, where and when are ink, the rest is pale: "**Nora** in **Bucharest**, on a **Sunday**
  morning in **December**." The words search. Below it, rows with an icon each: date and time, camera, lens, people, albums,
  file, cloud.

## Taken out

- The Mac folder tab. The Finder folder has a link in the settings.
- The Lightroom Classic button and its code.
- The zoom control, the health popover and the glass.
