# Get your library back

There are two ways:

- **With Album** on a new Mac: the whole library comes back, with albums, people and edits. This is part A.
- **Without Album**, with `scripts/restore.sh` on a Mac or a Linux computer: every original comes back with its real name.
  Albums, people and edits stay in a file that Album can read. This is part B.

Use part B also when all your backup places are in a cold archive. Album cannot start from a cold archive, because its files take
hours to come back.

For both you need **one** of your two keys, the passphrase or the paper key, and **one** of your backup places.

# A. With Album

## Test it before you need it

Settings > Keys > **Test recovery**. Type one of your keys. Album opens your backup, looks for every photo in it, and downloads a
few to check them. It also looks whether each backup place alone is enough. It changes nothing. The row then shows the date, the key
and the result. Do it with each of the two keys.

## On the new Mac

1. Does the old Mac still work? Open Album there first. On the Backup page choose **Back up now**, and wait until the line shows the
   new time. So the newest albums, people and edits come with you.
2. On the new Mac, open Album. On the page "Welcome to Album", choose **I already have a library**.
3. **Where is your backup?** Choose **A drive**, **Cloud storage** or **My own server**, then **Continue**. Type the same details as
   on the old Mac, then choose **Test connection**. For a drive, choose **Choose a drive…** and the same folder, then **Save**. At the
   first test of a server, Album shows its key: compare it, then choose **Trust this server**. This page only reads. A folder that is
   not there is not made: "There is no folder with this name. Check the name." One place is enough. You can connect the other one
   here too, with **Set up**. Then choose **Continue**.
4. **Unlock your backup.** Type the passphrase or the paper key in the one field. Album sees which one it is. For the paper key,
   small letters and spaces are fine. Choose **Find my library**. A backup that only an old version of Album wrote needs both keys;
   Album says so.
5. **Your library is here.** Compare what the page shows with what you know: photos and videos, albums, edits, people, the date and
   the name of the Mac. **Choose an earlier copy** shows older ones. Until now nothing on this Mac changed. Choose
   **Bring it back**.
6. **Your library is back.** Choose **Open library**. The photos come back by themselves, the newest first. You can use Album
   meanwhile; a photo that you open comes first. The Backup page shows "Bringing back 120 of 500", with **Pause**.
7. Only one place connected? Add the other one in Settings > Backup places, under "Where does the second copy go?". Album looks
   through it and sends only what is missing. Did you use the paper key? Then the old passphrase does not open an empty place that you
   add now. Settings > Keys names this place. Choose **Change** next to Passphrase there: a new passphrase goes to every place.

When you stop Album in the middle of step 5 or 6, open it again. The library is either not there yet, and the pages start again, or
it is there and the photos go on.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/recovery-dark.webp">
  <img src="screenshots/recovery-light.webp" alt="The page 'Where is your backup?' with three cards: A drive, Cloud storage, My own server" width="700">
</picture>

## What does not come back by itself

- Changes that you made after the last copy of the library data. Album makes one after an import, and else one each day.
- Photos that never reached a backup place. The Backup page lists them: import them again from the card or from the old Mac.
- The passwords of your backup places, and the OpenRouter key for the AI edits: type them again.
- The key of the bucket for links. Your links come back; [SHARING.md](SHARING.md) says how to use them again.

## The old Mac

One Mac at a time uses a library. When the old Mac is online, it shows a bar that names the new Mac. It finishes the uploads of
its own photos, and from then on it only shows the library. **Use this Mac again** moves the library back: Album first says what
happens to the other Mac, and which changes do not come over. When Album knows of newer work in a backup place that does not answer
now, it names that place, and goes on without this work only after a second question.

## A disk that was copied to a new Mac

Migration Assistant and Time Machine copy the library too. Album sees that this is another Mac, and says "This library came from another
Mac." Choose **Use this Mac**, and type one of your keys. The originals on the disk are used; only what is missing is downloaded.

# B. Without Album

You get every original back with its real name, in `YYYY/MM/` folders, and each file is checked against its SHA-256.

You need:

- A Mac or Linux computer with `bash`, [`age`](https://age-encryption.org) and `jq`.
  On a Mac: `brew install age jq`.
- `scripts/restore.sh` from the Album repository. It is one file; it needs nothing else. Do you have only this file? Then type
  `bash restore.sh` where these steps say `scripts/restore.sh`.
- One of the two keys:
  - **The paper key** (the line that starts with `AGE-SECRET-KEY-1`), or
  - **Your passphrase.** With it you unlock the daily key, which is stored in both places as
    `keys/daily-identity-<xxxxxxxx>.age`. The 8 characters are the start of the SHA-256 of the
    daily public key (`age1…`), so keys made at another time have another name. If you changed the
    passphrase, the newest one belongs to the file with the highest number:
    `keys/daily-identity-<xxxxxxxx>-2.age`, then `-3`, and so on.
- One of your backup places. An external drive needs no download: go to step 4 with its folder.

The steps use a Hetzner Storage Box as the example for a server, and OVHcloud Object Storage as the example for a bucket. Other
companies work in the same way.

## What is in a backup place

Every place has the same layout. The names are random, so a place shows no file names.

| Object | What |
|---|---|
| `YYYY/MM/<remoteID>.age` | One original, encrypted |
| `YYYY/MM/<remoteID>.json.age` | Its sidecar, encrypted: original name, SHA-256, capture date, camera, collections, subjects. An AI edit also has `aiSource` (the `remoteID` of its original) and `aiPrompt`; a favourite has `isFavourite` |
| `YYYY/MM/<remoteID>.edit.age` | A small copy of a photo for viewing and editing, encrypted. Not every photo has one. You do not need it: the original has everything |
| `catalog/roll-<date>-<time>-<xxxx>.sqlite.age` | A daily snapshot of the Album catalog (SQLite) |
| `keys/daily-identity-<xxxxxxxx>.age` | The daily key, protected by your first passphrase |
| `keys/daily-identity-<xxxxxxxx>-<n>.age` | The same daily key, protected by a changed passphrase. The highest number is the newest |
| `keys/recovery-daily-<xxxxxxxx>.age` | The same daily key, encrypted to the paper key. Album uses it, so that the paper key alone opens the backup. There can be more (`-2`, `-3`, …): Album never replaces a file, and it uses the one that opens and has the right key |
| `library/<number>-<xxxx>.json.age` | Which library this is, its public keys, and the Mac that it is used on. The highest number counts |

A backup that only an earlier Album wrote has no `library/` and no `keys/recovery-daily-…`. These steps
do not need them.

`keys/`, `library/` and `catalog/` always use the normal storage class. When the photos are in Cold
Archive, you can still download these three at once (but not the keys that an earlier Album wrote there).

After a changed passphrase, Album removes the file of the old one from a place without a delete lock. In a place with a lock
(Object Lock) that file stays until you remove it with a delete key, together with other files that wait there. Until then the old
passphrase still opens that copy.

Files that you deleted in Album (Recently deleted, then after 30 days or "Delete now") are no longer in a place without a delete
lock. If your server makes snapshots, they are in the older ones. In a place with a lock they stay until the lock ends and you remove
them in Recently deleted with a delete key (see [TESTING.md](TESTING.md), section 7a). Until then a restore from that place also
brings them back. A copy of the catalog keeps their rows, with `deletedAt` set.

The printed paper key shows `age -d -i key.txt -o photo.jpg photo.jpg.age` as an example.
That name is only an example. Real objects are `<remoteID>.age` files with `<remoteID>.json.age`
sidecars, so use `scripts/restore.sh` to get the real names back.

## 1. Make the key file

**With the paper key**

1. Type the secret key line into a file named `key.txt`. You can also scan the QR code on the sheet.
   The file holds one line: `AGE-SECRET-KEY-1…`. Type it in capital letters and without spaces: `age` is stricter than Album.
2. Run `chmod 600 key.txt`.

**With your passphrase**

1. Download the `keys/` folder with the rest of the files (step 2 or 3).
2. Type the word `passphrase` instead of a key file: then `scripts/restore.sh` finds the
   `keys/daily-identity*.age` files in the download and tries them, the newest first. It asks for the
   passphrase once. (With `age` older than 1.3 and a changed passphrase, `age` asks for each file.)
   You can also give one of these files as the key file.

The app turns passphrases into Unicode NFC form before it uses them. A passphrase with only plain
ASCII characters (`a-z`, `A-Z`, `0-9`, punctuation) is not changed. If yours has accented letters and
age says it is wrong, type it on a Mac keyboard, which types NFC.

## 2. Download from a server (SFTP)

1. Find the address, the port, the user name and the password of the server. For a Storage Box: log in to the
   Hetzner Console, open the Storage Box, and find the user that Album has there (for example `u123456-sub1`). If you do not
   have its password, reset the password there.
2. Download the folder that you typed in Album as "Folder" (for example `my-album-backup`) over SFTP. A Storage Box uses
   port 23. `scp` on macOS uses SFTP:

   ```sh
   mkdir -p ~/RollDownload
   scp -P 23 -r u123456-sub1@u123456-sub1.your-storagebox.de:my-album-backup ~/RollDownload/
   ```

   For a large library, `rclone` resumes after a break:

   ```sh
   rclone copy --progress \
     --sftp-host u123456-sub1.your-storagebox.de --sftp-port 23 --sftp-user u123456-sub1 \
     --sftp-pass "$(rclone obscure 'THE-PASSWORD')" \
     :sftp:my-album-backup ~/RollDownload/my-album-backup
   ```

3. To restore only one month, keep the folders of the year and the month. The script looks for `YYYY/MM/`:

   ```sh
   mkdir -p ~/RollDownload/2026
   scp -P 23 -r u123456-sub1@u123456-sub1.your-storagebox.de:my-album-backup/2026/12 ~/RollDownload/2026/
   ```

   With your passphrase you also need the folder `keys`:

   ```sh
   scp -P 23 -r u123456-sub1@u123456-sub1.your-storagebox.de:my-album-backup/keys ~/RollDownload/
   ```

## 3. Download from a bucket (S3)

Use the endpoint, the region and the bucket that you typed in Album. The examples use OVHcloud in the region `us-east-va`.
Files in the classes "Infrequent Access" and "Standard" can be downloaded at once. The storage company can charge a small fee
for each GB that you read back.

If you chose "Cold Archive (Paris only)" (`DEEP_ARCHIVE`, `eu-west-par`) in Album, you must ask for a restore of each
object first (steps 3 and 4). A restore takes up to 48 hours. With Infrequent Access or Standard, skip steps 3 and 4, and leave
out `--force-glacier-transfer`.

1. Install the AWS CLI: `brew install awscli`.
2. Set the S3 keys of the user that Album has there (at OVHcloud: Control Panel → Public Cloud → Object Storage →
   S3 users), the bucket, the endpoint and the region:

   ```sh
   export AWS_ACCESS_KEY_ID='…' AWS_SECRET_ACCESS_KEY='…'
   BUCKET=my-album-backup
   PLACE=(--endpoint-url https://s3.us-east-va.io.cloud.ovh.us --region us-east-va)
   ```

3. Cold Archive only: ask for a restore of every object (keep each restored copy for 7 days):

   ```sh
   aws s3api list-objects-v2 "${PLACE[@]}" --bucket "$BUCKET" --query 'Contents[].Key' --output text \
     | tr '\t' '\n' > keys.txt
   while read -r key; do
     aws s3api restore-object "${PLACE[@]}" --bucket "$BUCKET" --key "$key" --restore-request Days=7
   done < keys.txt
   ```

   To restore one month only, add `--prefix 2026/12/` to the first command. Also restore
   the `keys/daily-identity-<xxxxxxxx>*.age` objects if you use your passphrase. An error for an object
   in `keys/`, `library/` or `catalog/` is normal: it is in the normal class and needs no restore.
4. Cold Archive only: wait. Check one object; it is ready when the output shows `ongoing-request="false"`:

   ```sh
   aws s3api head-object "${PLACE[@]}" --bucket "$BUCKET" --key "$(head -n 1 keys.txt)" --query Restore
   ```

5. Download everything:

   ```sh
   aws s3 sync "${PLACE[@]}" --force-glacier-transfer "s3://$BUCKET" ~/RollDownload/my-album-backup
   ```

   For one month only, name its folder on both sides, and with your passphrase do the same with `keys`:

   ```sh
   aws s3 sync "${PLACE[@]}" --force-glacier-transfer "s3://$BUCKET/2026/12" ~/RollDownload/my-album-backup/2026/12
   aws s3 sync "${PLACE[@]}" --force-glacier-transfer "s3://$BUCKET/keys" ~/RollDownload/my-album-backup/keys
   ```

## 4. Decrypt and check

With the paper key:

```sh
scripts/restore.sh ~/RollDownload key.txt ~/RollRestored
```

With your passphrase. The script finds `keys/daily-identity-<xxxxxxxx>.age` in the download and asks for the passphrase:

```sh
scripts/restore.sh ~/RollDownload passphrase ~/RollRestored
```

The script does this for every sidecar:

1. It decrypts the sidecar and reads `originalName`, `contentHash` and `captureDate`.
2. It decrypts the original to `~/RollRestored/YYYY/MM/<originalName>`. If that name is already
   used in the folder, it adds ` (2)` before the extension, then ` (3)`, and so on.
3. It sets the file's modification time to the capture date.
4. It compares the file's SHA-256 with `contentHash`.

An original without its sidecar (`<remoteID>.age` with no `<remoteID>.json.age`) is decrypted too.
Its name and checksum were in the missing sidecar, so the script keeps it as
`~/RollRestored/YYYY/MM/<remoteID>` and lists it as `NO SIDECAR`. The bytes are the real file; give
it its name yourself (for example from its type or from a catalog snapshot).

At the end it prints `OK <n> files`, and how many of them had no sidecar. If a file is wrong, missing or cannot be decrypted, it lists
each problem and exits with status 1. A file with a wrong SHA-256 is kept as `<name>.CORRUPT`,
never under its real name; get that file again from the other backup place. You can run it again: files that are already restored are
kept, not copied again.

The script does not restore `catalog/`, `library/`, `keys/` and the small copies (`<remoteID>.edit.age`). To read a catalog snapshot (collections,
subjects, ratings), decrypt the newest one with `age -d -i key.txt -o roll.sqlite catalog/roll-….sqlite.age`
and open it with `sqlite3`. With your passphrase, use `-i keys/daily-identity-<xxxxxxxx>.age` in place of `-i key.txt`. You do not need
the snapshot to get your photos and videos back.

## One file by hand

If you do not have `scripts/restore.sh`, decrypt one file with only `age` and `jq`. Go to the downloaded folder, the one that has
the folders of the years, and put `key.txt` there. With your passphrase, use `-i keys/daily-identity-<xxxxxxxx>.age` in place of
`-i key.txt`; `age` then asks for the passphrase.

```sh
age -d -i key.txt 2026/12/<remoteID>.json.age | jq .
age -d -i key.txt -o P1000001.RW2 2026/12/<remoteID>.age
shasum -a 256 P1000001.RW2
```

The first command shows `originalName` and `contentHash`. Use the real name in the second one. The number of the last command must be
the same as `contentHash`.
