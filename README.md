<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/logo-dark.svg">
    <img src="docs/screenshots/logo-light.svg" alt="" width="120">
  </picture>
</p>

<h1 align="center">Album</h1>

<p align="center">A photo library for your Mac. The copies are encrypted, and you decide where they go.</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/library-dark.webp">
  <img src="docs/screenshots/library-light.webp" alt="The library: rows of photos by day, a narrow sidebar, and the search at the top">
</picture>

Most photo apps want one of two things: a subscription, or your photos on their servers. Album wants neither.

You put in a camera card and pick the photos you like. Album files them on your Mac, encrypts a copy of each one, and sends
it to two places you choose. That can be a drive in a drawer, a storage bucket for a few euros a month, or the server in your
closet. Nobody can open those copies without your key. We can't either.

Then you get on with the nice part: looking at them, finding them, and making them look good.

## What it does

### Finds things

Type a name, a place, a month, or just "dog". The faces and the subjects are recognised on your Mac, nothing is uploaded for
it. Whatever you pick stands in the bar as a plain sentence, and the × takes it away again.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/search-dark.webp">
  <img src="docs/screenshots/search-light.webp" alt="The open search with people, things in the photos, albums and places, and a preview at the right">
</picture>

### Edits RAW

Light, colour, crop, lens, detail, and presets, including the ones you have from Lightroom. For a mask, click on the thing
you mean, paint it, or draw a gradient. Every number can be typed. The original file is never touched.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/edit-dark.webp">
  <img src="docs/screenshots/edit-light.webp" alt="A photo with the edit panel open beside it">
</picture>

### Empties the card, but only when it's safe

Go through a card one photo at a time: left to skip, right to keep. When you're done, Album offers to clean the card. It
only does that after both copies exist and were checked against the original.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/import-dark.webp">
  <img src="docs/screenshots/import-light.webp" alt="The review of a card: one large photo between the skipped and the kept pile">
</picture>

### And a few more

- **Space.** Set a limit, and originals you haven't opened in a long time stay only in the backup. You still see and edit
  everything; the original comes back when you need it.
- **Links.** Share an album with a link that opens in any browser. It's encrypted too, and it can have a password.
- **A new Mac.** One backup and one of your two keys bring the whole library back.
- **No Album at all.** The backup is made of ordinary [age](https://age-encryption.org) files. If this project disappears
  tomorrow, a short [shell script](docs/RESTORE.md) gets every photo back with its name.

## Before you trust it with your photos

Album is young. It's version 0.1, so please keep a second copy of anything you'd miss until you have seen a recovery work
with your own eyes. Settings has a button for that: **Test recovery**.

Two keys open your backup: a passphrase and a key on paper. Either one is enough. If you lose both *and* your Mac, the photos
are gone. That's the price of nobody else being able to look at them.

One part does send a photo to somebody else: the AI edits. They go to an image model through [OpenRouter](https://openrouter.ai),
with your own key. Don't add a key, and that part stays off.

## Get it running

There's no download yet, you build it yourself. You need macOS 26 or newer, a Mac with Apple silicon, Xcode 26.3 or newer, and
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

**To try it,** without an Apple account and in a folder of its own:

```sh
git clone https://github.com/sorelxyz/album.git && cd album
scripts/build-app.sh --debug
ROLL_APP_SUPPORT=~/album-try .build/xcode/Build/Products/Debug/Album.app/Contents/MacOS/Album
```

Choose **Set up later**, drop some photos on the window, and play. They're copied, yours stay where they are. When you've seen
enough, delete the folder `album-try`. (Don't do this on a Mac where Album is already installed: the two would get in each
other's way.)

**To really use it,** sign it with your own Apple developer team, then install:

```sh
echo 'DEVELOPMENT_TEAM = ABCDE12345' > Config/Team.xcconfig   # your team ID
scripts/build-app.sh --install
```

Open Album and it takes you through the rest. [The guide](docs/GUIDE.md) explains keys, files, space and a second Mac.

## For the curious

It's Swift all the way down: AppKit where it has to be fast, SwiftUI for the rest, SQLite for the catalog, and a small
background helper that does the uploads when the window is closed. The code calls itself **Roll**. That was the first name,
and it's still in the packages, the bundle ids and the folders on disk.

| Path | What |
|---|---|
| `Packages/RollKit` | the logic: `RollCore` (catalog), `RollCrypto` (age, keychain), `RollIngest` (cards, copies, pictures), `RollSync` (SFTP, S3, drives), `RollShare` (the format and the web page of a link), `RollAI` (AI edits), `RollEngine` (all of it together, and the `RollEngineAPI` contract) |
| `App`, `AppTests` | the app (AppKit and SwiftUI) and its tests |
| `Helper` | `RollHelper`, the launch agent that runs the engine, and its launchd plist |
| `FinderExtension` | the "Album" folder in the Finder |
| `project.yml` | the XcodeGen spec. `Roll.xcodeproj` is made from it and is not in the repository |
| `scripts` | build, test and restore scripts |

<details>
<summary>Scripts and tests</summary>

| Command | What it does |
|---|---|
| `scripts/fetch-fixtures.sh` | downloads the test pictures and makes two small video clips |
| `scripts/test.sh` | runs the tests of `Packages/RollKit` |
| `scripts/build-app.sh` | makes the Xcode project and the signed Release build in `.build/xcode` |
| `scripts/build-app.sh --install` | the same, then replaces `/Applications/Album.app` |
| `scripts/build-app.sh --debug` | the Debug build without a team: the engine runs in the app |
| `xcodebuild test -scheme Roll -derivedDataPath .build/xcode -only-testing:RollAppTests` | runs the tests of the app |
| `ROLL_E2E=1 scripts/e2e.sh` | the complete run: import, backup, recovery, limit, link and restore, on made-up libraries |
| `scripts/tests/restore-test.sh` | tests `scripts/restore.sh` with the `age` command |
| `scripts/tests/rehearse-update-test.sh` | tests what `scripts/rehearse-update.sh` calls passed, with a stand-in for `swift` |
| `scripts/make-test-card.sh 200` | mounts a made-up LUMIX card; `scripts/eject-test-card.sh` ejects it |

`scripts/build-app.sh` copies `Packages/RollKit/Package.resolved` into the project, so the app has the same package versions
as the tests. Run it, or `xcodegen generate`, one time before `xcodebuild`.

</details>

More to read: [using it](docs/GUIDE.md) · [getting your library back](docs/RESTORE.md) · [links](docs/SHARING.md) ·
[checks by hand](docs/TESTING.md) · [how it was designed](docs/design/README.md)

## License

The code is here for you to read, use, change and share, at home and at work. If you're a photographer and earn your living
with pictures you edited in Album, great, that's what it's for.

What you can't do is take it and make a competing product or service out of it. That's the whole catch, and it's written
down properly in the [PolyForm Shield License](LICENSE.md). Strictly speaking that makes Album "source available" rather than
"open source".

Album uses other people's work too: see [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

Found a bug or have an idea? [Open an issue](https://github.com/sorelxyz/album/issues). Please never paste a key, a password or
the address of your backup there. [CONTRIBUTING.md](CONTRIBUTING.md) has the rest.
