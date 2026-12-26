# The motion, the search bar, the edit panel, the settings and the first run

Date: 2026-12-26. This page says how these parts look and move. It adds to [look.md](look.md); where the two differ, this one wins.
Everything here works in light and dark, with the keyboard, with VoiceOver and with Reduce Motion.

## 1. Motion

`App/Design/Motion.swift` has every timing. No other file writes a duration or a curve for something that this page names.

| Token | Value | For |
|---|---|---|
| `touch` | 0.12 s ease out | hover, press, ticks |
| `appear` / `vanish` | 0.18 s / 0.12 s ease out | something comes or goes where it stands |
| `move` | spring 0.32 s, bounce 0 | a thing goes to another place |
| `open` | spring 0.42 s, bounce 0.08 | a thing grows into a bigger one |
| `toss` | spring 0.36 s, bounce 0.15 | a small thing flies or pops |
| `slow` | 0.8 s ease in and out | a state that ends |

With Reduce Motion nothing moves or grows: `appear` and `vanish` take the place of everything. A motion can be turned around at any
moment, from where it is. A motion never delays an answer: the next click or key works at once.

## 2. The top bar and the search

- The pill is 36 pt high and 320 pt wide, and its middle is on the line of the traffic lights.
- **It opens by growing** into a panel of up to 920 × 600 pt. First it gets wide, then tall (0.1 s later), as one shape. The rows do not
  move or stretch while it grows: they are uncovered. It closes the same way back, faster.
- **The list before anything is typed:** Favourites, People, In the photo, Albums, Places, Dates. "In the photo" has up to six of the
  most common subjects, each with the count and an icon. A subject without an icon of its own has the general one. The same groups
  show with a typed text, and Type, Lenses and Cameras after them.
- **The bar is the filter.** While the library shows a search, the whole pill is `ink` with `onInk` text. It has no search icon, only a
  sentence in the middle, 14.5 pt. The small words are grey, the names are bold: "Photos of **Nora**", "**Favourites** of **Nora** in
  **Constanța**", "Photos with **a dog**", "Photos from **May 2026**". At the right end stands an × (24 pt circle, 15 % of the text
  colour). A click on × shows everything again; a click on the sentence opens the search with the words in the field. A sentence that
  does not fit ends with "…", and the tooltip has all of it.
- A person or an album that somebody picks in the search stays in the library as a filter. The pages People and Albums open their own
  pages.
- **The filter flies.** On a pick the panel closes back into the pill, and the name moves from its row to its place in the sentence.

## 3. The edit panel and the photo

- **Sections.** 24 pt below a headline, 48 pt after a section. A headline stays at the top of the list while its section scrolls, and
  the next one pushes it out.
- **Numbers.** A click on the number of a slider makes it a field with the number selected. Return, Tab or a click elsewhere takes the
  value, clamped to the range; Escape leaves it as it was. Up and Down change it by one step, with Shift by ten. A comma works like a
  point. The digits roll when a value changes in one step (typed, reset, Auto, a preset), not while a slider is dragged. One entry is
  one step of Undo.
- **Masks.** The chosen mask has a small round bin at its corner. ⌫ deletes it too.
- **The box for AI edits** below a photo is 420 × 44 pt and says "Edit with AI...".
- **See the original:** a round button beside that box, when the photo has an edit. The original shows while it is held down. Holding
  the photo itself or the key `\` does the same.
- **Opening the edit panel:** the panel comes in from the right, and the photo makes room in the same motion (`move`).
- **Opening a photo:** it grows out of its tile and goes back into it (`open`), and the page fades over the grid. When the tile is not
  on the screen (another month after stepping on), the page only fades.
- **Deleting a photo:** there is no question. The photo gets smaller and fades, the next one comes in from its side, and the message has
  Undo. Undo brings it back the same way.

## 4. The library

- **Favourite:** the heart pops once (`toss`). In Favourites, a photo that is not one any more leaves, and the others glide.
- **Selection:** the bar with the actions comes in from below and floats at the bottom in the middle. The top bar stays.
- **Delete:** up to 100 photos go to Recently deleted without a question, and the message has Undo. For more, Album asks first.
- **Not safe yet:** a photo that is not in every backup place has a small dot at its corner, white with a dark edge of 1 pt so it shows
  on any photo. There are no dots while no backup place is set up.
- **Empty library:** the logo (six open books in a ring), 280 pt, alone in the middle. It opens a little and turns by one book every
  three seconds. Below it: "Your first photos go here" and "Put in a card, or drop photos on this window." With Reduce Motion it
  stands still.

## 5. The sidebar, the circle and the messages

- **Changing the page:** the marker behind the icon slides to the new icon (`move`), and the page fades in (`appear`).
- **The closed sidebar** shows the word of an icon beside it when the pointer is on it, after 0.3 s, and at once when one is out already.
- **The backup circle:** a ring that fills while a backup runs. When everything becomes safe it turns black with a white tick for two
  seconds, then it is a pale disc (`fill2`) with a grey tick. It stays like that until something is not safe. When everything is safe
  already at the start of the app, it is pale at once.
- **Messages with Undo:** they stay for seven seconds. A ring around the Undo arrow, at the end of the capsule, runs out as the time
  does. The pointer on the message stops it.

## 6. Settings

One page that says if all is well, and rows that open.

- The headline is "Settings". Below it is one sentence about the state: "Everything is backed up in two places.", or the one thing that
  needs the person, mostly with its button.
- Rows, each with its name at the left and its state at the right: Backup places, Keys, Sharing, Space on this Mac, AI edits, Finder,
  On this Mac. A state that needs the person is `ink` with a warning sign, the others are grey. The version is the last line.
- A click opens the row as a page of its own with a back arrow; its name grows into the headline. Escape goes back.
- **Connecting a backup place** starts with three cards: **A drive** ("A disk that you plug into this Mac."), **Cloud storage**
  ("Space that you rent by the month."), **My own server** ("A NAS, or any computer with SFTP."). Then come only the fields of that
  choice, with a short how-to beside them, a test, and "Connected". Cloud storage asks "Who keeps your bucket?" first. The storage class
  and the delete lock are under **More choices**.
- A place that is saved is one line with its state. **Change** opens its form.

## 7. The first run

One window and one skeleton: a headline, one line of text, the picture or the form, and the footer (Back, the dots, **Set up later**,
**Continue**). Return is Continue, Escape is Back. It opens when keys or a backup place are missing.

1. **Five pages about the app,** with the app itself in a plain frame (rounded, a soft grey edge, three dots at the top left), drawn
   with free sample photos: Library, Import, Search, Edit, Backup. Each plays one short scene. **I already have a library** is on the
   first page.
2. **The frame goes away** when the setup starts: it gets a little bigger and fades. From here on the headline stands right above the
   content, in the middle of the window.
3. **Where does the first copy go?** The three cards of section 6, then the form of the chosen one. The first run connects one place; the
   second one is in the settings. A place that has a library already leads to its recovery.
4. **This is your passphrase.** Six random words in six tiles with numbers, three in a row. A click on a tile rolls in another word, and
   ⌘C copies all six. The link **use your own** shows one field, at least 12 characters, with how many are missing, and a link back to
   the random one.
5. **And a spare key, for paper.** The paper key in groups of six. **Print it** is a link in the text. The black button **It’s on paper**
   hides the last six characters and asks for them in place; then it is **Open Album**. This page has no **Set up later**.
6. The empty library of section 4.

**I already have a library** has the same skeleton with three dots: where the backup is (the three cards), one field for the passphrase
or the paper key, and what was found. [recovery.md](recovery.md) has its questions and warnings.

**The words.** They come from the EFF's long list (7,776 words, CC BY 3.0 US), less the few with a hyphen: six words are about 77 bits.
They are drawn with the system's secure random source, joined with one space, in small letters. Album does not write the passphrase to
a file, a log or a setting. Somebody who types the six words with capitals or two spaces gets in too: the exact text is tried first, then
the plain form.
