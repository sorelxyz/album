# Testing Album by hand

This document is for people who build Album. It has the checks that a person does by hand, because no automatic test can do them.
The steps take Album from a fresh checkout to a real backup of a real card. Do them in order.

You have a library already and want to install a new version? Go to section 8b, "Before an update".

The names in the examples (`my-album-backup`, `album-remove`, `u123456-sub1`) are made up. Use your own.

## 1. Tools and unit tests

1. Install Xcode 26.3 or newer and open it once to accept the license.
2. Run `brew install xcodegen age jq`.
3. Run `scripts/fetch-fixtures.sh`. It downloads the RW2 test file and makes two short clips.
4. Run `scripts/test.sh`. All tests pass; the live cloud tests and the end-to-end test are skipped.
5. Run `ROLL_E2E=1 scripts/e2e.sh`. It plays the whole life of two libraries on folders that it makes: a new one from a
   disk-image card, and one of an older version with its update. Import, both backup places, test recovery, recovery on another Mac, a
   limit, a link in a browser, and `scripts/restore.sh` alone. It prints one line for each step and ends with `OK`. It needs
   `node` and the web tests (the top of the script says how), and it detaches only the image that it made.
6. Run `bash scripts/tests/restore-test.sh`. It prints `OK`.
7. `scripts/test.sh` also plays an update on a small made-up library. To try an update on a copy of your own library data, see
   section 8b. `bash scripts/tests/rehearse-update-test.sh` tests a script for a much older library. It prints `OK`.

## 2. Signing with your team

Do the first real tests (sections 6 to 8) in the **in-process mode**: an ad-hoc build
(`scripts/build-app.sh --debug`), with no team ID. Use the helper mode only after a full run like
section 7 in the helper mode itself (a test card, a backup to both places, a clean and a
restore). The automatic tests cover the XPC calls (`XPCRoundTripTests`), not a full run through the
installed helper.

In the helper mode the helper makes the keys, and it reads the daily key from the keychain when it has to open a file of the
backup. The first design ([design/engine.md](design/engine.md)) said that the helper has public keys only. That is not so.

The background helper (`RollHelper`) and XPC need a team-signed app. Release builds are signed
with the team in `Config/Team.xcconfig`; Debug builds are ad hoc.

1. In Xcode → Settings → Accounts, add the Apple ID of your team.
2. Put the 10-character team ID in the file `Config/Team.xcconfig`, which git ignores:
   `echo 'DEVELOPMENT_TEAM = ABCDE12345' > Config/Team.xcconfig`. The build also puts it in the launchd plist of the helper. The
   team needs an account and a certificate in Xcode on this Mac.
3. Quit Album. Run `scripts/build-app.sh --install`. The script builds the Release app with
   `-allowProvisioningUpdates`, checks that the app and `RollHelper` carry the team of
   `RollTeamID`, and replaces `/Applications/Album.app` with `ditto`.
4. Check the signature: `codesign -dv /Applications/Album.app/Contents/MacOS/RollHelper` shows
   `TeamIdentifier=` and the team ID.
5. Open Album. It registers the background helper with `SMAppService`. On macOS 26 the helper
   starts at once, and macOS shows a "Background Items Added" notification. If macOS asks you to
   allow it first, the app shows the line "Allow Album in Login Items to start backups." Click
   Open Login Items and turn on Album in System Settings → General → Login Items.
6. The first time the helper starts after an ad-hoc build, it cannot read the saved passwords
   yet: the ad-hoc build saved them, so macOS must ask you once. The helper never waits for that
   dialog at start. The backup circle shows "Album cannot read the saved password for Cloud copy 1.
   Choose Try again, then allow access when macOS asks." Do these steps:
   1. Click the circle at the bottom of the sidebar.
   2. Click **Try again**.
   3. In each dialog ("RollHelper wants to use your confidential information stored in
      "app.roll.keys" in your keychain"), type your login password and click **Always Allow**.
   macOS asks once for each backup place, and once for the daily key. Without the daily key Album does
   not write the library information, and no original leaves this Mac. **Go on** after a pause and **Test connection** in Settings also read the passwords again.
7. If the helper does not start, Album registers it again once at launch. If it still does not
   start, the window shows "The background helper did not start. Open System Settings > General
   > Login Items, turn Album off and on, then open the app again." Do what it says.
8. Check the mode: `/usr/bin/log show --last 5m --predicate 'subsystem BEGINSWITH "app.roll"' --info`
   shows `Engine mode: helper over XPC (team …)` and
   `RollHelper (team …) is listening on app.roll.Roll.Helper`.

The helper uses `~/Library/Application Support/Roll/`, the same folder as the in-process engine,
so the library, catalog and settings carry over. The keys and passwords stay in the login keychain:
the data protection keychain needs a provisioning profile, and a command-line helper has none.

The helper keeps running when Album quits (it is a launch agent). The app tests skip the test that
builds the engine in the app if the test app sees a registered helper, because that path
unregisters it.

The ad-hoc Debug app (`scripts/build-app.sh --debug`) has another bundle ID, `app.roll.Roll.debug`,
so launchd never starts the installed Album's helper from a Debug copy. **Do not open the Debug app
on the Mac that runs the installed Album, except with `ROLL_PREVIEW=1`.** Its engine runs in the
app, and first it unregisters a helper that it sees as registered (the catalog must never have two
writers); the test app saw the installed helper as registered. The next launch of
`/Applications/Album.app` registers the helper again.

After `scripts/build-app.sh --install`, the script registers the new copy with LaunchServices and
removes the build folder's copy from it, so `app.roll.Roll` means `/Applications/Album.app` only.
If another copy of the app has the bundle ID `app.roll.Roll`, launchd can start the helper from
that copy. The log then shows `Launch Constraint Violation` for `RollHelper`. The next launch of
Album sees that the helper does not run and registers it again (`HelperRepair`). Do not run
`launchctl kickstart` on the helper right after an install: open Album instead.

Without a team ID (an ad-hoc build, such as `scripts/build-app.sh --debug`) the engine runs inside the app
(`Engine mode: in-process`), and the helper is not registered. A helper without a team refuses
every app that connects and logs why. In an ad-hoc build the keys and passwords go to the login
keychain, because the data protection keychain needs a signed app.

In the in-process mode the uploads stop when Album quits. Keep Album open until everything is backed up.
While uploads wait, Quit asks "Backups are not finished. Quit anyway?". The next launch continues
from where the uploads stopped. Only one engine can use the Album folder at a time: a second copy of
Album shows "Another copy of Album is running" and does nothing.

## 3. Editing

Album edits RAW photos itself, so no other app is needed. An edit never changes the original: **Reset** in the edit list
brings the photo back as the camera made it, and the message has Undo. To see the original, hold the photo down, or the round
button beside "Edit with AI...".

**Numbers.** Click the number of a slider and type a value. Return, Tab or a click elsewhere takes it, Escape leaves it as it was.
↑ and ↓ change it by one step, with Shift by ten. A comma works like a point, and a value that is too high or too low becomes the
last one that is possible. A double-click on a slider sets it back.

**Save as JPG** (⌘E, or the box with the arrow) writes a copy with the edits into Downloads or another folder. It never
writes over a file, and it leaves the location and the serial numbers out until you turn "Keep the location in the file" on.

**The tone sliders** (Contrast, Highlights, Shadows, Whites, Blacks) work on the light that the sensor recorded, before the
picture is made from it. To see it, take a RAW photo with a white sky or window and move Highlights to −100: the detail and the
colour come back. A JPEG has no light above white, so Highlights only makes the tones just below white darker there.

A photo that was edited with these sliders before version 2 of the edits keeps its look. Its "Light" part has the button **Use
the new sliders**; the message has Undo.

**Enhanced** in "Detail" is a switch for macOS 27 and newer: Apple's RAW 9 decoder, with finer detail and less noise. It is
there only for a RAW photo from a camera that the decoder knows, it is off until you turn it on, and it is saved for each
photo. A photo whose original is only in the backup downloads the original first. An update of macOS alone changes no photo.

### Masks, presets and groups

**Histogram.** In "Light". Drag on it: the five parts, from left to right, are Blacks, Shadows, Exposure,
Highlights and Whites.

**Undo.** ⌘Z takes the last step back, ⇧⌘Z does it again. One drag, one brush stroke and one click are one step each. The steps
of a photo end when you open another one.

**Mixer.** Eight colours with hue, saturation and light. With the picker, a drag on the photo changes the colour below it.
The other picker, at "Colour", needs a point that must be grey.

**Masks.** The plus at the mask row makes a mask; what you change then changes only that part of the photo. The chosen mask has a
small bin at its corner. ⌫ deletes it too, and Undo brings it back.

- **Click** takes a thing. On macOS 26 these are people, animals and large objects that stand out; a click beside them says
  once that macOS 27 can do more. On macOS 27, in an app that was built with Xcode 27, it is anything, also the sky. In an app
  that was built with an older Xcode it stays with the same things, and the message says which ones. Until then,
  **Linear** is the way to a sky.
- **Brush**, **Linear** and **Radial** are drawn on the photo. ⌥ takes away. The preview shows the mask while you draw.
- A mask from a click is a small picture in the edit. An update of macOS does not change it.

**Presets.** The word beside "Edit" at the top of the panel. Album has seven, **Save as preset** keeps the edit of the photo, and
**Import** reads the preset files of Lightroom (`.xmp`, `.lrtemplate`, or a folder of them). Album says what it leaves out: for example lens
profiles, point curves and masks. A photo keeps its look when you delete the preset.

**One edit on many photos.** ⌘C on one photo, choose others in the library, ⌘V. The crop and the masks of each photo stay. The
message has Undo.

**Groups.** Photos of one camera that are alike and at most 10 seconds apart are one tile with a number. A click on the number
opens the group. What you do to a closed group happens to its top photo only. The menu has **Put on top**, **Take out of the
group** and **Group**; the search for groups never changes what you did.

**Location.** The row with the pin in the details. Type a place; the search finds it. No exported file and no link has it.

## 4. The two backup places

Album works with any SFTP server, any S3 bucket and any external drive. The two examples here were tested with real accounts. The app calls them "Cloud copy 1" and "Cloud copy 2"; a drive is "Drive copy 1" or "Drive copy 2".

**Example 1: a Hetzner Storage Box (SFTP)**

1. Order a Storage Box at hetzner.com (BX11 or larger) and open it in the Hetzner Console.
2. Turn on SSH support and external reachability for the box.
3. Create a sub-account for Album. Give it its own base folder, turn on SSH support and external
   reachability, and save its password. Its user name is like `u123456-sub1`.
4. Album connects to `u123456-sub1.your-storagebox.de` on **port 23** (SFTP plus the `sha256sum`
   check). The main account and its password never go on the Mac.
5. Optional: turn on automatic snapshots for the box. They keep old versions if a file changes.

**Example 2: OVHcloud Object Storage (S3 with Object Lock)**

The example uses the region that the form of Album fills in for OVHcloud, Virginia (`us-east-va`, endpoint
`https://s3.us-east-va.io.cloud.ovh.us`), and the storage class "Infrequent Access" (`STANDARD_IA`), the default of "Storage class"
under **More choices**. OVH Cold Archive (`DEEP_ARCHIVE`) exists only in Paris (`eu-west-par`), and only an EU OVH account can use
Paris.

With a delete lock (Object Lock), nobody can delete a file of the backup before the lock ends, also not somebody who has your
Mac. "Test connection" asks the bucket whether it has a lock. It does not check how many days the lock has: check that yourself.

1. In the OVH Control Panel, open Public Cloud → Object Storage and create a bucket, for example `my-album-backup`:
   - Region: Virginia (`us-east-va`).
   - Versioning and Object Lock: on. You cannot turn on Object Lock later.
   - Default retention: mode **Compliance**, for example **7 days**.
     Nobody, not you and not OVH, can delete an object or shorten its lock before the days end.
     Album sets no retention on each object; the default of the bucket applies. A later change of the default
     counts only for new objects.
     The console may not show this setting. Then set it with the AWS CLI:
     `aws s3api put-object-lock-configuration --endpoint-url https://s3.us-east-va.io.cloud.ovh.us
     --bucket my-album-backup --object-lock-configuration
     '{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"COMPLIANCE","Days":7}}}'`
2. Only for the live tests (section 5): make a second bucket the same way, `my-album-test`, with a retention of
   1 day. The tests leave their objects behind.
3. Create an S3 user and its access key. Give it this policy (Object Storage → S3 users → import
   a JSON policy). It covers both buckets; without the live tests, leave out
   the two lines with `my-album-test`.

   ```json
   {
     "Statement": [
       {
         "Sid": "RollUpload",
         "Effect": "Allow",
         "Action": [
           "s3:PutObject",
           "s3:GetObject",
           "s3:ListBucket",
           "s3:AbortMultipartUpload",
           "s3:ListMultipartUploadParts"
         ],
         "Resource": [
           "arn:aws:s3:::my-album-backup",
           "arn:aws:s3:::my-album-backup/*",
           "arn:aws:s3:::my-album-test",
           "arn:aws:s3:::my-album-test/*"
         ]
       },
       {
         "Sid": "RollNoDelete",
         "Effect": "Deny",
         "Action": [
           "s3:DeleteObject",
           "s3:DeleteBucket",
           "s3:PutBucketObjectLockConfiguration",
           "s3:PutObjectRetention",
           "s3:PutObjectLegalHold",
           "s3:BypassGovernanceRetention",
           "s3:PutBucketVersioning",
           "s3:PutLifecycleConfiguration",
           "s3:PutBucketAcl",
           "s3:PutObjectAcl"
         ],
         "Resource": [
           "arn:aws:s3:::my-album-backup",
           "arn:aws:s3:::my-album-backup/*",
           "arn:aws:s3:::my-album-test",
           "arn:aws:s3:::my-album-test/*"
         ]
       }
     ]
   }
   ```

   The user that made the buckets owns them, and OVH lets an owner do everything that no policy forbids. So the policy must
   **deny** the deletes and the lock changes in words; a policy that only allows some actions has no effect. OVH refuses a
   policy with an action name that it does not know. Album stores this key in the keychain, and with it Album can never
   delete in OVH. Check it after the import: a delete with this key must fail with `AccessDenied`.

4. Make a second S3 user for removals, for example `album-remove`. This user does not own the buckets, so it can do only what its policy
   allows. Import this policy for it:

   ```json
   {
     "Statement": [
       {
         "Sid": "RollRemove",
         "Effect": "Allow",
         "Action": [
           "s3:ListBucket",
           "s3:ListBucketVersions",
           "s3:ListBucketMultipartUploads",
           "s3:DeleteObject",
           "s3:AbortMultipartUpload",
           "s3:GetObjectRetention"
         ],
         "Resource": [
           "arn:aws:s3:::my-album-backup",
           "arn:aws:s3:::my-album-backup/*",
           "arn:aws:s3:::my-album-test",
           "arn:aws:s3:::my-album-test/*"
         ]
       }
     ]
   }
   ```

   Create its access key and save the access key and the secret key **only in your password manager**. Never type them into
   the settings. Album asks for them only in Recently deleted, for one removal at a time ("Remove"), and forgets
   them after that call.

### Other places

Each of the two places can be an SFTP server, an S3 bucket or an external drive. A new place starts with three cards: **My own
server**, **Cloud storage** and **A drive**. In the form of a saved place (Settings > Backup places > **Change**) the same choice is
"Kind". The first place is `hot` and the second is `cold` in `config.json` and in the catalog, whatever they are.

- **One place** is enough to start. Album backs up to it and says "One backup place. Add a second one to clean cards." Nothing
  counts as safe: no card is cleaned, and no original leaves this Mac.
- **External drive:** **Choose a drive…** takes a drive or a folder on it, and **Save** checks it. A drive without a chosen folder
  gets the folder `Album Backup`. Album knows the drive by the UUID of its volume, not by its name. While it is away, the backup
  page says "Connect <name>" and the files wait; the other place goes on. Album never uses the disk of this Mac, the disk of the
  library, or one drive for both places. It reads each file back from the disk to check it. Another partition of one of these
  disks is refused too, and so is a disk image: they break with the disk. A place that was set up like that before stays, and the
  backup page and the settings warn. A plain folder is a place only in tests, and in dev data whose `config.json` has it already.
- **A drive that comes back:** each time a drive is connected (and after a save or a test), Album lists its files and compares names
  and sizes with the catalog. Until that is done, nothing on it counts as safe. Files that are not there any more wait for a new
  upload. When the folder cannot be read, or is gone, nothing changes and the backup page says "Album could not check the files on
  <name>." Album remembers that also when it quits: a drive that was taken out before a look ended well does not count until it is
  connected again and looked at. A drive that was looked at counts as it was left. When Album cannot save this (the disk of the Mac
  is full), it says "Album cannot save what it knows about your drive." and tries again until it can.
- **A drive that takes no files:** a full or read-only drive gets one sentence on the backup page, and its files wait. Album tries
  again after some minutes, and at once when the drive is connected again. A file over 4 GB does not fit on FAT32: that file fails
  with a sentence that says so. The Mac may sleep while files wait only for a drive.
- **Other S3 providers:** choose **Other**, and type the endpoint, the region and the bucket. "Test connection" asks the bucket
  whether it has a delete lock (Object Lock) and saves the answer. When the bucket does not tell, the tick under **More choices**
  decides, and a test never changes a choice that is saved. A provider that returns no CRC-64/NVME checksum, or that refuses the
  checksum headers, gets each file read back and compared. In a bucket without a lock the test finds that out with the small file
  `probe/connection-test`, which it removes; in a bucket that has or may have a lock it writes nothing, and the first upload finds
  it out. A later test asks again, and forgets a refusal that is not true any more. A server that only says for a moment that it
  cannot give a checksum is asked again after ten minutes. Without a lock, Album asks after each delete whether the file is gone,
  and whether the bucket only hid it and kept its old version. When the saved key may not delete, "Recently deleted" asks for
  another key.
- **Other SFTP servers:** port 22 unless the server says another one. Two places on one server need two folders: Album asks the
  server for the full paths, because `album` and `/home/u/album` can be one folder. A server without `sha256sum` gets each file
  read back and compared; the connection test finds that out. A server that takes the login and then answers no command (for example, one that
  allows only SFTP) needs the tick "Read files back", which the form shows after such a test. A slow server looks the same, so
  the form says to test again first. Two places on one login share six connections, so each of them sends two files at a time.

`ROLL_DRIVE_TESTS=1 scripts/test.sh --filter DriveImageTests` makes four small disk images (exFAT, FAT32, HFS+ and APFS) in a temporary
folder and checks the drive code on each: store, check, never write over a file, a full disk, a file over 4 GB on FAT32, a drive
that is pulled out, another mount point, and a read-only drive. It also makes two images with two partitions each, to check that
partitions of one disk are found. It detaches only its own images.

## 5. Live cloud tests

1. Set the test credentials in the terminal:

   ```sh
   export ROLL_TEST_SFTP_HOST=u123456-sub1.your-storagebox.de
   export ROLL_TEST_SFTP_USER=u123456-sub1
   export ROLL_TEST_SFTP_PASSWORD='…'
   export ROLL_TEST_SFTP_ROOT=roll-test

   export ROLL_TEST_S3_ENDPOINT=https://s3.us-east-va.io.cloud.ovh.us
   export ROLL_TEST_S3_REGION=us-east-va
   export ROLL_TEST_S3_BUCKET=my-album-test
   export ROLL_TEST_S3_KEY='…'
   export ROLL_TEST_S3_SECRET='…'
   export ROLL_TEST_S3_STORAGE_CLASS=STANDARD_IA
   ```

   `ROLL_TEST_SFTP_ROOT` and `ROLL_TEST_S3_STORAGE_CLASS` are optional: these are their defaults. The default port is 23. With
   `DEEP_ARCHIVE` the download step is skipped.

2. Run `scripts/test.sh --filter LiveTests`. No test may say "skipped".
3. Unset the variables, or close the terminal.

## 6. First run of the app

1. Open `Album.app`. The first run opens when Album has no keys or no backup place. It starts with "Welcome to Album" and four more
   pages about the app; each plays one short scene. Return and **Continue** go on, Escape and **Back** go back. The dots go to these
   pages and to the backup place, never past it. **I already have a library** on the first page is section 6a. **Set up later** closes
   the pages; Settings has the same forms.
2. **"Where does the first copy go?"** Choose the card **My own server**, then **Continue**. Fill in host, port 23, user name, password
   and a folder, for example `my-album-backup`. Choose **Test connection**. The first test only reads the server's key: Album shows its
   fingerprint (`SHA256:…`) and does not send the password. Compare it with the key of your server, for example with
   `ssh-keyscan -p 23 u123456-sub1.your-storagebox.de | ssh-keygen -lf -` on a network you trust. If it is the same, choose
   **Trust this server**. Album saves the key, logs in and shows "Connected". After that Album refuses a server with a
   different key. Until you trust the key, uploads to this place wait with "Test the connection and trust the server's
   key first."
3. The page says "One backup place. Add a second one to clean cards." The first run connects only this one. Choose **Continue**. Album
   looks for an existing backup in the place first. A place that has a library opens "Unlock your backup" (section 6a, step 3). A place
   that does not answer holds the page, and the page says why.
4. **"This is your passphrase"** has six random words. Click a word: only that one changes. ⌘C copies all six. Choose **use your
   own**: one field, and "3 more" while three characters are missing. **Continue** waits until it has 12. Choose the one that you want
   to keep, write it down, and choose **Continue**.
5. **"And a spare key, for paper"** shows the paper key, only once. Choose **Print it**, or write it down. Keep the paper away
   from the Mac. Then choose **It’s on paper**: the last six characters are hidden, and Album asks for them. Wrong ones say "Not
   the same as on the paper.", and **Show the whole key** shows the key again. Do step 6 now. Then type the right ones and choose
   **Open Album**. Album uses the new keys only after this confirmation: until then nothing is encrypted or uploaded with them.
6. Try to quit while the paper key is on screen: Album asks "Quit without confirming the paper key?". **Stay** keeps the page.
   After **Quit**, the next start opens the first run again, and the page of the passphrase says that the last paper key was not
   confirmed. When uploads wait too, a second question comes, and **Keep open** there leaves the paper key on screen.
7. After the confirmation, every backup place gets the passphrase-protected daily key as
   `keys/daily-identity-<8 characters>.age`, and the same key for the paper key as `keys/recovery-daily-<8 characters>.age`.
8. The empty library shows "Your first photos go here".
9. **The second place:** open Settings > Backup places. Under "Where does the second copy go?" choose **Cloud storage**, then
   **OVHcloud**. Album fills in the endpoint `https://s3.us-east-va.io.cloud.ovh.us` and the region `us-east-va`. Type your bucket, the
   access key and the secret key. **More choices** has the storage class "Infrequent Access" and the tick for a delete lock. Choose
   **Test connection**. With one place only, no card is ever cleaned.
10. Each saved place is one line with its state. **Change** opens its form, filled in. Passwords are never shown again; an empty
    password field ("Saved in the keychain") keeps the saved one.

## 6a. A library on a new Mac, and the keys in the settings

Do this with a second Mac or a second user account, never with the account of your real library.

1. On the old Mac: open the backup page and choose **Back up now**. Wait until it shows the new date.
2. On the new Mac: open Album and choose **I already have a library**. On "Where is your backup?" choose the card of
   one backup place, then **Continue**, and type the same settings as on the old Mac. Here "Test connection" only reads:
   type a wrong folder, and Album says "There is no folder with this name. Check the name." and makes none. Only a place
   that works is saved. **Continue** waits while the form is not what was tested. A saved place is one line: **Remove**
   forgets it on this Mac, and **Set up** beside "Not set up" connects the other place.
3. On "Unlock your backup" type one key: the passphrase, or the paper key with its 74 characters (small letters and
   spaces are fine). Then choose **Find my library**. Album recognises which one it is. A wrong key says so, and Album
   stays on this page. Six random words also open the backup when you type them with capitals or two spaces.
4. Compare the page "Your library is here" with the old Mac: photos and videos, albums, edits, people and the date
   of the copy. **Choose an earlier copy** shows the other copies. **Back** goes to the page before; only the
   backup place stays saved, until **Remove**.
5. Click **Bring it back**. Quit Album while it puts the library together and open it again: the
   pages start again, and the backup place is still there. When the library is back, Album runs the full
   connection test of each place by itself, and the backup page shows a problem that it finds.
6. Choose **Open library**. The photos come back one after the other. A tile without a picture shows its
   date. Click one: it comes first. The backup page says "Bringing back N of M", with a **Pause** button.
7. The old Mac now shows a bar: the library is used on the new Mac, since when, and **Use this Mac
   again**. It changes nothing meanwhile: an import and a delete are refused. Move the library back
   with the button; the question says what happens to the other Mac. When the old Mac saved newer work
   that the new Mac did not see, the new Mac gives the library up: the bar says so on that Mac. When the
   backup place with that work is away again, the button there names the place, and asks a second time
   before it goes on without the newer work.
8. Settings > Keys: **Change** the passphrase. macOS asks for Touch ID or the login password first. The
   old passphrase is not needed. Until a backup place has the new one, the row "Passphrase" says "The new one is not in
   your backup yet", and the line under it says which passphrase opens the backup until then, by its date.
   **Check** the paper key: Album tries it in each backup place, forgets it, and names a place that did not
   answer.
9. Settings > Keys: **Test recovery** with each of the keys. It downloads a few photos and changes
   nothing. The row then shows the date, the key and the result, and an open problem never says
   "works". After 180 days, or after a change of the passphrase, the paper key or a place, it asks for a new
   test, in the same words as "Space on this Mac". A test with the old passphrase says so, and does not count.
   The test also looks whether each backup place alone is enough: a key file that the typed key opens, the library
   information and a saved copy of the library. It names the place and what is missing, and then it does not count.
   To see it: bring a library back with the paper key, add an empty second place, choose **Back up now**, and test with the
   passphrase. The row "Passphrase" names that place too, until you set a new passphrase.

The automatic tests of these pages are in `AppTests` (`RecoveryFlowTests`, `ConnectPageTests`, `RecoveryBackupTests`,
`KeysModelTests`); those of the engine are in `RollEngineTests` (`Recovery…`, `ActiveMacTests`).

## 7. A test card

1. Run `scripts/make-test-card.sh 200`. It mounts `/Volumes/LUMIX` with `DCIM/100_PANA/`:
   `P1000001.RW2`, `P1000002.MP4` and `P1000003.MOV`.
2. Album shows the card. Keep all three files, then choose **Import 3**.
3. Wait until the Backup page says "All 3 backed up". The sheet "Delete the backed-up files from the card?" opens
   only then, and only while the card is mounted.
4. Choose **Delete 3 files**. Album deletes the files from the card only now, and says "The card is clean".
5. Run `scripts/make-test-card.sh 200` again. Album must find no new files and upload nothing.
6. Run `scripts/eject-test-card.sh`.
7. Check a restore: download the folder of one backup place and run `scripts/restore.sh` as in
   [RESTORE.md](RESTORE.md), part B. It prints `OK 3 files`.
8. If you quit Album and open it again before you clean the card, open the card in the sidebar.
   **Clean card** shows when files on the card are checked in both backup places.
9. "Delete all" deletes photos that are nowhere else. Try it only with this test card:
   - Run `scripts/make-test-card.sh 300`. Copy a photo that Album does not have into `/Volumes/LUMIX/DCIM/100_PANA/`. Then
     take the card out and put it back, so that Album reads it again: `hdiutil detach /Volumes/LUMIX` and
     `hdiutil attach .build/test-card/roll-test-card.dmg`.
   - Open the card and choose **Clean card**. The main button is **Delete 3 files**. After a moment there is also
     **Delete all 4 from the card**: Album can have to read the new photo first.
   - Choose that. The sheet asks "1 photo is only on this card". Return does nothing. **Back** deletes nothing.
   - Choose it again, and copy a second new photo to the card before you go on. Then choose **Delete all 4**. Album says
     "2 photos on the card are not in Album now. Look at the number again. No file was deleted."
   - Choose **Back**. The button says **Delete all 5 from the card** now. Delete them: "The card is clean", and
     "Deleted 5 files from the card. 2 of them were not in Album."

## 7a. Pause, delete and Recently deleted

1. While files upload, open the Backup page and choose **Pause**. The page says "Paused". Import a card: the copy to this Mac
   continues, and nothing uploads. During an import the button is **Pause backup**.
2. Quit Album and open it again. The backup is still paused. Choose **Go on**.
3. In the library, ⌘-click some photos. A bar with "3 selected" comes in at the bottom. Press ⌫, or choose the trash in the bar, or
   right-click and choose **Delete**. There is no question. The files leave the library, People, the albums and search, and their
   waiting uploads stop. The message "3 photos deleted" has an Undo arrow for seven seconds; it or ⌘Z brings the photos back. The
   pointer on the message stops the time. Only for more than 100 photos Album asks first, for example "Move 200 items to Recently
   Deleted?", and says "You can restore them for 30 days."
   Then open a photo and press ⌫, or choose the trash button. There is no question here either: the photo goes to Recently deleted, the
   next one comes, and the message has Undo.
4. Open **Recently deleted** in the sidebar; it is there while it has items. Each item shows
   its days left. Select one and choose **Restore**: it is back in the library and its uploads run.
5. Select one and choose **Delete now**. Album asks "Delete 1 item now?" and says what each place does. With a delete lock on
   the second place: "They go to the Trash of this Mac, and Cloud copy 1 deletes them. Cloud copy 2 keeps them until its
   lock ends." Album does the same each day for items that are in Recently deleted for more than 30 days. Snapshots that
   your server makes keep the files as long as you set there.
6. A deleted file is never imported again: insert the same card, and Album shows it as already there.
7. A place with a delete lock keeps a file until its lock ends (counted from the upload). Then Recently deleted
   shows "N files ready to remove from Cloud copy 2". Choose **Remove**, paste the access key and
   the secret key of the user for removals (step 4 of section 4), and choose **Remove**. Album
   deletes every version of those files. Files that are still locked stay in the list
   until their lock ends. A key that the storage refuses removes nothing. Album saves the key nowhere.
8. A file that never reached a backup place is only moved to the Trash.

## 7b. The Finder folder

The Finder folder is a read-only File Provider location "Album" with the originals as
`YYYY/MM/<file name>` (not edits, not Recently deleted). It works in the helper mode only: the
`RollFinder` extension (sandboxed) reads through RollHelper's service `<team>.app.roll.finder`,
which accepts only the extension signed by the same team and can only list and open originals.

1. Open Album. It adds the location at each launch. After an update that changes the helper's
   plist, Album registers the helper again once (the log says "The helper's plist changed since it
   was registered: registering it again.").
2. macOS keeps a new File Provider off until you turn it on. Finder shows "Album" under Locations.
   Turn it on where macOS asks: click Album in Finder's sidebar, or open System Settings > General >
   Login Items & Extensions and turn on Album under the File Provider extensions.
3. In Album, open Settings > Finder and choose **Open in Finder**. Open a year, then a
   month. Two files with the same name in one month show as `P1000001.RW2` and `P1000001 (2).RW2`.
4. Open a photo or video. A file that is not on this Mac downloads from a backup place first.
5. Try to rename, move, delete or add a file: Finder refuses. The library does not change.
6. Delete a photo in Album: it leaves the Finder folder (Album tells Finder after each library
   change while Album is open).
7. Check: `ls ~/Library/CloudStorage/<the Album folder>/2026/06` lists files, and
   `cmp "<one of them>" "$HOME/Pictures/Roll Library/2026/06/<same file>"` prints nothing.

## 8. A real card

1. Before the first real import, copy the card's `DCIM` folder to another disk. Keep it until
   you trust Album.
2. Insert the card. Keep or skip files, then import. Album imports the photos and videos in the
   camera folders of `DCIM`, and Sony's videos in `PRIVATE/M4ROOT/CLIP`. Any camera works: Album reads every RAW type that
   macOS reads. The page of the card and the sheet that cleans it count the other files; copy those yourself before you
   format the card. To accept only some cameras, put their model names in `allowedCameraModels` in `config.json`. An empty list
   means any camera, and so does the list `["DC-S5M2X"]`, which was the default of older versions.
3. Wait until the Backup page says "All N backed up". Leave the Mac awake and online.
4. Clean the card. "The card is clean" shows only when no file is left on it.
5. Format the card in the camera, not on the Mac.

Album keeps every original on this Mac until you choose a limit (section 8a).

## 8a. Space on this Mac

"Settings > Space on this Mac" is `originalsLimit` in `config.json`, in bytes; without it Album keeps all originals.
`evictionEnabled`, `keepLocalDays` and `localCacheBytes` of older versions have no meaning any more. Album always writes
`evictionEnabled` as false, because an older version removes originals by it. Do these steps with a test library first
(`ROLL_APP_SUPPORT`, two local folders as places, a copy of some photos).

1. Settings > Keys: test the recovery. No original leaves this Mac without a good test of the last 180 days, made with the
   keys and places of today.
2. Choose a limit that is smaller than "Used now". Album says how many originals and how many GB leave now, how many leave after
   their small copy is made (all videos, before the first limit), and that they stay in both backup places. Before the recovery
   test it says "Nothing leaves yet". On battery, or with less than 20 GB of free space, it says that the small copies wait.
   With a place that is away, "Asking your backup places…" stands there for up to 11 seconds: choose another size meanwhile, or
   "Keep all originals". Only the last choice asks, and only the last choice is saved.
3. Wait. Per file, both places confirm the original and its details, the file is hashed again, and its small copy is opened. An
   original leaves when its card is clean, or 7 days after the import, and one hour after its last use.
4. Open a photo that left: it opens at once from the small copy. Zoom to 100%: the original comes back into its folder, and
   `shasum -a 256` gives the same number as before.
5. Turn the network off and do the same with another photo: you can look and edit; the zoom shows one sentence.
6. When nothing leaves, the settings say why in one sentence. A file that macOS does not let go (locked in the Finder, for
   example) is tried again after one day. A video whose small copy stopped this Mac two times stays, until "Try again".

`editing/` and `videos/` in `~/Library/Application Support/Roll/` hold the small copies. The editing copies are also in both places
(`YYYY/MM/<id>.edit.age`); `scripts/restore.sh` leaves them out.

## 8b. Before an update

For the owner of a library. The last line of Settings shows the commit of the build, for example "Album 0.1.0 (1a2b3c4)". Write
yours down, without a `+` at its end: you need it to go back. The `+` says that files were changed and not committed.

### Before you install

1. Open the Backup page and wait until it says "All N backed up". In the details of a single photo the word is "Safe".
   Do not update while it says anything else.
2. No import runs, no card is in the Mac, and nothing waits under **Remove** in Recently deleted that you want to finish first.
3. Choose **Back up now** on the Backup page, and wait for the new time.
4. Keep a copy of the settings file and of the catalog outside the folder of Album. The settings file has the addresses and user
   names of your backup places, and no password. The catalog has your albums, people and edits, and it is not encrypted: do not use
   Desktop or Documents, because iCloud can copy them. Keep Album open for this step, and change nothing in it until step 6.

   ```sh
   mkdir -p -m 700 ~/album-way-back
   cp ~/Library/"Application Support"/Roll/config.json ~/album-way-back/config.json
   sqlite3 -readonly ~/Library/"Application Support"/Roll/catalog.sqlite ".backup '$HOME/album-way-back/catalog.sqlite'"
   ```

   Never copy the catalog of an open Album with `cp` or the Finder: the last changes are in a second file. `.backup` puts both in
   one file.
5. In the checkout of the new version, run `scripts/check-catalog.sh`. It tries the update on a copy of your library data and
   compares every row. It only reads your library, and it prints counts only. The last line must say "The check passed". When it says
   "The check FAILED", do not install the update.
6. Quit Album. In the same checkout, run `scripts/build-app.sh --install`. Wait one minute. Then open Album.

### What the first start does

When the new version has to change the catalog, it first writes a complete copy of it next to the old one:
`~/Library/Application Support/Roll/catalog-before-<name>.sqlite`. When it cannot write that copy, it changes nothing and does not
start. Only three of these copies stay. They are not encrypted.

The first start changes no original on this Mac, and it deletes nothing in a backup place. A new version can add small files there.

When the library page stays at "Getting your library ready", the log of the helper has the reason, after "RollHelper could not start":
`/usr/bin/log show --last 1h --predicate 'subsystem == "app.roll.Roll.Helper"'`.

### Do not do this until you are sure that you keep the new version

To go back, you need the catalog from before the update. It does not know what you did after it. So:

- **Do not bring photos back from Recently deleted.** The old catalog still says that they are deleted. The version before deletes them
  for good when 30 days are over, on this Mac and in the backup.
- Do not use **Delete now** or **Remove** in Recently deleted. The old catalog still has these photos, but their files are gone. Album
  itself deletes for good what is there for more than 30 days, so do not wait too long with your decision.
- Do not change the passphrase. A version that does not know the new key file can take your backup for one of somebody else and stop
  its uploads.
- Do not change, replace or remove a backup place, and do not delete what is in it. The old settings and the old catalog know only the
  places from before.
- Do not choose a limit under Space on this Mac, or a smaller one. The old catalog does not know which originals left this Mac since.
- Do not make links to albums. The old catalog does not know them, so the version before cannot stop them.
- Do not use the library on another Mac.

### How to go back

**Going back is the last choice. Nobody has tried this whole way yet**, and a mistake can cost photos. Do this first:

1. Stay on the new version. Import nothing, delete nothing, and do not clean a card.
2. Write down the problem: what you did, the exact words of Album, the time, and the last line of Settings.
3. Ask the people who make Album, for example with an issue in its repository. Write no key, no password and no address of a backup
   place there.

Go back only when nothing else helps. **Did you change the passphrase since the update? Then do not go back:** the old version can stop
its backup.

An old version can open a changed catalog without a warning, but it cannot read all of it. So the old app needs the old catalog too.
You lose the albums, edits and names that you made since the update. For photos this means:

- Photos that you imported since the update stay in the library folder and in the backup, but the old version does not show them.
- Photos that you deleted since the update are back in the library of the old version. Delete them there again. When they were deleted
  for good, the old version shows them without a picture: the original is in the Trash of this Mac or gone.
- Photos that you brought back from Recently deleted since the update are deleted again. Step 4 is for them.

The steps:

1. In the new version: stop all links. When you have a limit, choose **Keep all originals**, and bring back each original that is
   only in the backup. They come back one by one: choose **Download original** in the details of the photo. The row "Only in the
   backup" in Settings > Space on this Mac must not be there any more. Wait until the Backup page says "All N backed up".
2. Quit Album.
3. Stop the helper, which goes on without the window: System Settings > General > Login Items, turn Album off. Check it:
   `pgrep -x RollHelper` prints nothing. Do not go on while it prints a number.
4. **Make a copy of your originals. Do not leave this step out:** the old version can delete photos at its first start, and you cannot
   stop it then. On an APFS disk the copy is instant and takes almost no space. Settings > Space on this Mac shows the folder of the
   originals, when yours is another one.

   ```sh
   mkdir -p -m 700 ~/album-way-back
   cp -Rc ~/Pictures/"Roll Library" ~/album-way-back/originals
   ```

   Did you bring photos back from Recently deleted since the update? When you deleted them less than 30 days ago, the old version
   shows them in Recently deleted: choose **Restore** there at once, in step 8. When it is longer ago, the old version deletes them at
   its first start, and does not import them again. Then only this copy has them. Keep it.
5. Move the files of the new catalog to the folder of your copies. Do not delete them.

   ```sh
   cd ~/Library/"Application Support"/Roll
   mkdir -p -m 700 ~/album-way-back/new-catalog
   mv catalog.sqlite* ~/album-way-back/new-catalog/
   ```

6. Put your copies from before the update in their place. The settings file matters too: an old version can read a new one wrong.

   ```sh
   cp ~/album-way-back/catalog.sqlite catalog.sqlite
   cp ~/album-way-back/config.json config.json
   ```

   You have no copy of the catalog? `ls -lt catalog-before-*` shows the ones that Album made, with their dates. Take the one with the
   date and time of the first start after the update, without a number at its end (`-2`, `-3`). Do not take one with `recovery` or
   `move` in its name.
7. Build and install the old version from its commit, next to your checkout. git does not know the file with your team (section 2), so
   copy it too:

   ```sh
   cd <the folder of your checkout>
   git worktree add ../album-before <the commit that you wrote down>
   cp Config/Team.xcconfig ../album-before/Config/
   cd ../album-before
   scripts/build-app.sh --install
   ```

8. Turn Album on again under Login Items, and open it. Look in Recently deleted first (step 4). Then compare the number of photos with
   what you know.

### After you went back

- Do not delete the files in the library folder that the old version does not show. They are your photos since the update.
- Do not choose **Restore keys** and do not make new keys. The old version still has the right ones.
- Keep the folder `~/album-way-back` and the copies `catalog-before-…`.
- When you install a new version again, it can find newer library data in the backup than this Mac has. Then it says that this Mac only
  shows the library, and **Use this Mac again** brings the newer data back. Read what it says before you choose. Nobody has tried this.

## 9. When something is wrong

- The Backup page says under its headline why the backup waits: "Paused" (by you), "Waits for the internet", "Waits for power",
  "Waits for your keys", "Connect <name>" (a drive), or "One backup does not answer. Trying again." A pause by you never counts
  as a stopped backup.
- The circle at the bottom of the sidebar asks for you with a reason when the backup stopped: the keys or a backup
  place are not set up, a place refused the user name or password (Album keeps trying every hour),
  uploads need you, a card could not be read, or a place finished no upload for 6 hours
  ("Backups have not moved for 6 hours: …").
- If the engine cannot start (for example, `config.json` cannot be read), a line at the bottom
  of the window gives the reason. Album then shows no card and imports, backs up and deletes
  nothing. It never replaces the config file.
- A backup place that fails keeps the files on the card: Album does not clean a card until every
  copy is verified.

## 10. Development switches (Debug builds only)

Release builds ignore all of these.

- `ROLL_PREVIEW=1`: the app shows the preview engine (fake card and data, nothing on disk). A
  Release build ignores it, so it never shows fake data.
- `ROLL_DEV_PLACES=none|one|drive|away|other` gives the preview engine other backup places, for the settings, the first run and the
  backup page.
- `ROLL_DEV_FIRSTRUN=<state>` with `ROLL_PREVIEW=1` shows one page of section 6 on a Mac without keys: `library`, `card`, `search`,
  `edit`, `backup`; the place with `destinations`, `picked`, `drive`, `storage`, `server`, `away`; the passphrase with `keys`,
  `pending`, `own`, `typed`; the paper key with `recovery`, `check`, `wrong`, `right`.
- `ROLL_DEV_ROUTE=settings:<part>` opens a page of the settings: `places`, `keys`, `sharing`, `space`, `ai`, `finder` or `mac`.
  `ROLL_DEV_CONNECT=drive|storage|ovh|aws|other|server|working|failed|trust|connected` opens "Backup places" at a new place in that
  state. It needs a free place: `ROLL_DEV_PLACES=one` or `none`.
- `ROLL_DEV_RECOVERY=<state>` with `ROLL_PREVIEW=1` shows one page or state of section 6a. The preview
  engine answers; no backup and no key is real. The states are in `DevLaunchOptions.RecoveryState`:
  - the pages that bring a library back: `welcome`, `connect`, `archive`, `empty`, `unreachable`, `unlock`,
    `paper`, `unfinished`, `both`, `wrong`, `searching`, `confirm`, `copies`, `note`, `failed`, `loading`,
    `done`, `newerdone`, `waiting`, `keysonly`, and `settingsfound` for the settings. `nofolder`, `refused` and `driveaway` show a
    place that does not work, and `details` a library whose copies do not open;
  - the backup page: `filling`, `later`, `paused`, `last`, `problem`, `missing`, `list`, `unheard`. With
    `ROLL_DEV_ROUTE=library` they show the grid instead;
  - a Mac that only shows the library: `inactive`, `takeover`, `takingover`, `uploads`, `moved`,
    `movedkey`, `movedconfirm`, and `newerwork`, `newertake` when another Mac saved newer work, `newerlost` when no place gives it now;
  - the rows of Keys: `never`, `tested`, `old`, `testfailed`, `testpaused`, `teststopped`, `testempty`, `testproblem`, `passphrase`, `changed`,
    `arrived`, `check`, `right`, `other`, `test`, `testing`, `oldpassphrase`, `unconfirmed`,
    `paperaway`, `testdamaged`, `newwaits`, `oldwaits`, `inactivewaits`, and `nopassphrase`, `testgap`, `testlost`, `testwaits` when one
    place alone is not enough.
- `ROLL_DEV_SPACE=limit|blocked|problems|full` fills "Space on this Mac" (`ROLL_DEV_ROUTE=settings:space`), and
  `ROLL_DEV_SPACE_ASK=<GB>|other` chooses a limit there. `ROLL_DEV_AWAY=1|slow|offline`
  leaves every original of the sample library only in the backup, to look at a photo or a video that opens from its small copy.
- `ROLL_APP_SUPPORT=<folder>`: the in-process engine keeps its config, catalog and staging in
  that folder, and its keys under the keychain service `app.roll.keys.dev`. Put a
  `config.json` there to set the library folder and local-folder destinations. Ignored when the
  engine runs in the helper.
- `ROLL_DEV_ROUTE`, `ROLL_DEV_IMPORT_MODE`, `ROLL_DEV_IMPORT_DRAWER` and the other `ROLL_DEV_*`
  switches open screens for screenshots. They act only with the preview engine or with
  `ROLL_APP_SUPPORT`, never on the real library. `ROLL_DEV_ROUTE=backup` imports every new file
  of the first card; no switch cleans a card. With `ROLL_DEV_BACKUP=1` (it stays where it is) or
  `ROLL_DEV_BACKUP=live` (it goes on and ends) it shows the backup of the sample library instead,
  with the pause or the problem of `ROLL_DEV_PAUSE`. The list is in `App/Shell/DevLaunchOptions.swift`.
- The AI in the preview needs no key and no network: `PreviewImageModel` answers with a simple change
  of the colours. `ROLL_DEV_AI=open|painted|working|versions|original|deleted|error|nokey` opens the
  black screen of `ROLL_DEV_ROUTE=photo` in that state.
- `ROLL_DEV_SHARE=form|large|only-large|password|short|new|close|link|preparing|waiting|changes|left-out|failed|outdated|held|stop|stopping|public|forget|setup|silent`
  and `ROLL_DEV_SHARE=maybe|held-maybe|held-alone|stopping-maybe|public-maybe|forget-closed|silent-form|quit|interrupted|hot`
  opens the share sheet in that state, for the album of `ROLL_DEV_ROUTE=album:<name>` or the first one. `marks` shows
  shared albums without the sheet, and `quit` asks about a password that nobody copied. `works`, `change`, `untested`, `refused`, `lost` (links, and no storage) and `silent`
  fill the storage of `ROLL_DEV_ROUTE=settings:sharing`. The preview uploads nothing, and its links open nothing.
- To look at a motion: `ROLL_DEV_SLOW=5` makes every motion five times slower. `ROLL_DEV_STEPS=open:4,wait:0.5,picture,esc` does these
  steps one after the other: `open:<n>`, `choose:<n>` and `heart:<n>` for a tile of the library, `delete`, `undo`, `esc`, `f`, `left`,
  `right`, `wait:<seconds>`, and `picture`, which draws the window at that moment into `<ROLL_DEV_PICTURE>-<n>.png`.
  `ROLL_DEV_PICTURE=<file.png>` alone draws the window once and quits. `ROLL_DEV_BACKGROUND=1` opens the window behind the others.
- `ROLL_DEV_SEARCH=an,tab,down` opens the search and does each step. `ROLL_DEV_MESSAGE=undo|held|button|text|long` shows a message.
  `ROLL_DEV_EDIT_NUMBER=Exposure,1.2` types in the number of that slider, and `ROLL_DEV_EDIT_DOWN=<points>` scrolls the edit list.
- `ROLL_DEV_ALONE=1` shows the photo of `ROLL_DEV_ROUTE=photo|import` alone on black in the window as it is, so
  the state can be checked without the full screen. `ROLL_DEV_ALONE=full` takes over the screen for some seconds.
