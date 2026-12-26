# Using Album

The details: the first start, your two keys, where the files are, a second Mac, and space.

## First start

1. Open Album. The first five pages only show what it does: the library, a camera card, the search, the edits, the backup.
   **Continue** takes you through them. In a hurry? Click the first dot after the gap, and you're at the backup place.
2. **Where does the first copy go?** Pick **A drive**, **Cloud storage** or **My own server**, then **Continue**. Fill in the
   fields. The steps beside them say where to find each thing. Then choose **Test connection**. For a drive it's **Choose a
   drive…**, then **Save**. The first time you test a server, Album shows you its key and doesn't send your password yet.
   Compare the key, then choose **Trust this server**. When the place is connected, choose **Continue**.
3. **This is your passphrase.** You get six random words. Click a word for another one, or choose **use your own** and type at
   least 12 characters. Write it down now, because Album doesn't keep it. Then **Continue**.
4. **And a spare key, for paper.** This is your **paper key**, and you see it only this once. Choose **Print it**, or write it
   down. Then choose **It’s on paper**, type the last six characters from your paper, and choose **Open Album**.
5. Put in a camera card, or drop photos on the window.

If the place you picked already has an Album library, Album asks for one of its keys and brings that library back instead.

**Set up later** closes these pages, on every page before the paper key. You can import to this Mac without any setup. The
backup waits until you have a place and keys. Both are in the settings too, under **Backup places** and **Keys**.

Add the second place soon: Settings > Backup places. With only one, Album says "One backup place. Add a second one to clean
cards." Until then it cleans no card, and no original leaves this Mac.

When the window says "Allow Album in Login Items to start backups.", choose **Open Login Items** and turn Album on. A small
helper does the backup, also when the window is closed.

Settings starts with one sentence about the backup, such as "Everything is backed up in two places." When something needs you,
it says what, mostly with a button for it.

[TESTING.md](TESTING.md) has the steps to set up a server and a bucket, and a first import that you can check.

## Your two keys

Your files are encrypted before they leave this Mac. Two keys open them, and **each of them alone opens the whole backup**:

- the **passphrase**: six random words, or one of your own. Album doesn't save it. Capitals and extra spaces between the six words
  don't matter when you type them.
- the **paper key**, which Album makes. It starts with `AGE-SECRET-KEY-1`. Album shows it once and has no copy.

Keep the paper away from this Mac. Then:

| What is lost | What you can do |
|---|---|
| The passphrase | On the Mac with the library: Settings > Keys > Passphrase > **Change**. You don't need the old one. On a new Mac: use the paper key. |
| The paper key | Keep the passphrase safe. Album can't show the paper key again, and it can't make a new one for a backup that exists. |
| The Mac | Bring the library back with one of the two keys: [RESTORE.md](RESTORE.md). |
| Both keys, and the Mac still works | Change the passphrase now, as above. |
| Both keys and the Mac | **Nobody can open the backup.** Not you, not the storage company, not the people who make Album. |

Settings > Keys has two checks. **Check** says whether your paper is the right one. **Test recovery** opens your backup with
one of the keys and says whether the library can come back. It changes nothing. Do it once after the first backup, before
you need it.

## Where your files are

| What | Where |
|---|---|
| The originals | `~/Pictures/Roll Library`, in folders by year and month. Settings > Space on this Mac shows the folder. |
| The same originals to look at and copy | "Album" under Locations in the Finder. You can only read there. A file that is only in the backup is downloaded when you open it. Settings > Finder says whether the folder is on. |
| Albums, people, edits, settings, small copies | `~/Library/Application Support/Roll` |
| The key of this Mac and the passwords of your backup places | the login keychain |
| The backup | your two places. The files there have random names, and only your keys open them. |

Please don't move, rename or change files in the first and the third row yourself: Album doesn't notice.

You don't need Album to open a backup. `scripts/restore.sh` brings every original back with its name, with only `age` and `jq`:
[RESTORE.md](RESTORE.md).

## A second Mac

One Mac at a time uses a library. Album doesn't keep two Macs the same.

- On the new Mac, choose **I already have a library** on the first page and follow [RESTORE.md](RESTORE.md).
- From then on the old Mac only shows the library. It finishes the uploads of the photos that it has, and changes nothing.
- **Use this Mac again** on the old Mac moves the library back. Album asks first, and says what doesn't come over.

## Space on this Mac

Album keeps all originals until you choose a limit: Settings > Space on this Mac > Originals > **Keep up to … GB**.

- The originals that you haven't used for the longest time leave first. A small copy of each one stays, so you can still look
  at every photo and edit it.
- An original comes back when you zoom in on it, save it as a JPG, or choose **Download original** in its details.
- An original leaves only when both backup places confirm it at that moment, and only after a recovery test that worked in the
  last 180 days.

From then on your two backup places have the only full copies of these originals. Keep both.

## Links to albums

**Share** on the page of an album makes a link. The photos and videos are encrypted, and the key is a part of the link. Everybody
who has the link can open it, if you set no password. Sharing needs an S3 bucket of its own, never one with a backup.
[SHARING.md](SHARING.md) has the steps, what a link shows, and what it doesn't protect.
