# Share an album

Album can make a link to an album. People open it in a browser: no app, no account. They see the photos and videos and
download them. This document has the steps to set up the storage once, and says what a link shows and what it does not.

## What happens

- Album makes a copy of every photo for the link: a preview and a full JPG with your edits, without the location. The RAW
  file goes with it when "People can download RAW files" is on. Videos become 1080p; a video that is still above 300 MB
  stays out, and Album names it before you share. A photo stays out too when this Album cannot read its edit, for example
  because a newer Album made it. The sheet of the link names it.
- Making a video is hard work for a Mac. When this Mac or Album stops during that work, Album tries it one more time,
  after all other work. After the second stop, the link goes without the video. The page of the link names it. Choose
  **Try again** there to give the video one more try. **Update link** does not do that.
- Album stops a video for an import, when this Mac is hot, in Low Power Mode, and when the battery is below 20 percent. It
  makes the video later. The photos of the link go up meanwhile, but not during an import. A new link opens when its
  videos are there too.
- Album encrypts every copy on this Mac, then uploads it with a small web page.
- The link has two parts: `https://<public address>/s/<share id>/index.html#<key>`. The browser does not send the part
  after `#` to the storage. It opens the files on the computer of the visitor.

The files are encrypted. The key is in the link. So:

- Everybody with the link can see the photos. Send it only to people who may see them.
- With a password, people need the link and the password. Send them in two different ways. Album does not save the
  password: a new password needs a new link.
- The storage company also serves the web page. A company that changes that page could read what a visitor opens. For
  photos that nobody else may ever see, do not make a link.
- The copies of the library data in your backup hold the keys of your links. They are encrypted like the originals.
- The storage shows how many files a link has, how large they are, and when somebody opens them. It does not show names,
  titles or places. The storage company also sees the IP address of your Mac, the IP address and the browser of each
  visitor, and which files each visitor opens.
- The preview and the JPG do not have the location or a serial number. They do have the exact date and time, the camera,
  the lens and the exposure. They also have the artist and the copyright, if the camera or another app saved them in the
  photo. That can be your name.
- RAW files show the whole picture, without your crop and edits. RAW files contain the camera's serial number, and the
  location if the camera saved it. Turn off "People can download RAW files" when people must not see what you cut off.

## Set up the storage at OVHcloud

You do this once. Sharing needs a bucket of its own. **Never use a bucket that has a backup:** the files of a link are
public. Album refuses a bucket that is one of your backup places, and a bucket that has other files.

The names of the menus are from the OVHcloud guides in the list at the end (read in December 2026). **Nobody has tried
these steps with an OVHcloud account yet.** The part "What OVHcloud says, and what nobody has tested" says which is which.

### 1. A user only for sharing

1. In the OVHcloud Control Panel, open your **Public Cloud** project, then **Object Storage** under **Storage**, then the
   tab **Users**.
2. Choose **Create a user**. Give it a name such as `album-sharing`, then choose **Create**.
3. Save the **access key** and the **secret key** in your password manager.

Make a new user, and never use the user of a backup. This key can make files public and delete them. The separate user
is what protects your backup from it; the policy of step 3 is only a second wall.

### 2. A bucket only for sharing

1. Open the tab **Containers** and choose **Create an object container**.
2. Choose the type **S3-compatible API** and type a name, for example `my-shared-albums`: 3 to 63 small letters, numbers
   and hyphens.
3. Choose the deployment mode:
   - **1-AZ Region:** take this one. It costs less, and a link has only copies of photos that are in your library.
   - **3-AZ Region:** it is possible too. It costs more, because it keeps the files in three separate zones. Take it only
     when a link has to open while a whole data center is down.
   - **Local Zones:** do not take this one. Files cannot be public one by one there, and every key of the project opens
     every bucket. Album refuses a Local Zone.
4. Choose the region. A region near the people who open the links is good.
5. Leave **Offsite Replication** off. The page shows it only for a 3-AZ Region. It also turns versioning on.
6. Leave **versioning** off. With it, old versions stay after a delete.
7. Leave **Object Lock** off. With it, Album could not delete the files of a link. It cannot be turned off later.
8. At **User**, choose the user from step 1.
9. Choose the encryption:
   - **No encryption:** take this one. Album encrypts the photos on your Mac already, before the upload.
   - **Server-side encryption (SSE-OMK):** you do not need it. OVHcloud has its keys, so it adds nothing against OVHcloud.
10. Choose **Create**.
11. Do not make the bucket public. Album makes only the files of a link public (`public-read` on each file). A public
    bucket lets everybody list its files, and "Test sharing" refuses it.
12. Open the bucket and its tab **Overview**. Under **Connection details**, copy the **Endpoint**.

### 3. Limit the key to this bucket

1. In Album, open Settings → Sharing. Type the endpoint, the region, the bucket and both keys, as in step 4.
2. Choose **Save policy file…**. The file has this text, with your bucket in it. You can also paste the text into a file
   `album-sharing-policy.json` yourself. Then replace `my-shared-albums` with the name of your bucket, two times.

```json
{
  "Statement": [
    {
      "Sid": "AlbumSharing",
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:PutObjectAcl",
        "s3:DeleteObject",
        "s3:ListBucket",
        "s3:ListBucketVersions",
        "s3:ListBucketMultipartUploads",
        "s3:AbortMultipartUpload"
      ],
      "Resource": [
        "arn:aws:s3:::my-shared-albums",
        "arn:aws:s3:::my-shared-albums/*"
      ]
    }
  ]
}
```

3. At OVHcloud, on the tab **Users**, open the menu (`⋮`) at the end of the line of the user from step 1. Choose **Import a
   policy** and take the file. It replaces the policy that the user has now. A user only for sharing has no other policy
   to lose.

What each right is for:

| Right | Album needs it to |
|---|---|
| `PutObject`, `PutObjectAcl` | upload a file and make this one file public |
| `DeleteObject` | stop a link, and take out a photo |
| `ListBucket`, `ListBucketVersions` | prove that no file of a stopped link is left |
| `ListBucketMultipartUploads`, `AbortMultipartUpload` | remove the parts of a large upload that stopped |

Album reads the files of a link without the key, like a visitor. So the key needs no right to read them.

### 4. Settings in Album

| Field | Value |
|---|---|
| Endpoint | from the tab **Overview** of the bucket, for example `https://s3.gra.io.cloud.ovh.net`, in the US `https://s3.us-east-va.io.cloud.ovh.us` |
| Region | the part of the endpoint after `s3.`, for example `gra` or `us-east-va` |
| Bucket | the name from step 2 |
| Access key, Secret key | from step 1. Album keeps the secret key in the keychain |
| Public address | empty. Album then uses the address of the bucket |

Then choose **Test sharing**.

### 5. What "Test sharing" checks

Album uploads one small page and opens it as a visitor, without a key. It checks that:

- the bucket has no other files and is not a backup place
- the page opens over https at the public address, and the address does not lead to another host
- the browser gets the page as a web page
- nobody can list the files of the bucket without a key
- the page is gone after Album deletes it

It says the first thing that is wrong in one sentence, and what to do. Album saves the settings and the key only when the
test passed. A test that fails changes nothing: your links keep the address and the key that work.

## A public address of your own

The field **Public address** is for a name such as `https://photos.example.com` that leads to the bucket. It has to serve
the files itself, with a valid certificate. A redirect to another host does not work: the page of a link loads its files
only from its own address. If a cache (CDN) is in front of the bucket, it has to follow `Cache-Control`: the page and the
list are never kept, and the encrypted files at most one hour.

A new public address changes your links. Links that you sent keep the old address.

## Share, update, stop

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/share-dark.jpg">
  <img src="screenshots/share-light.jpg" alt="The share sheet of an album: RAW files on or off, a password or not, and Create link" width="700">
</picture>

- **Share:** open an album and choose **Share**, or use the menu of the album in the sidebar. Uploads for links wait for
  the backup, and follow the same pause, network and battery rules. The sheet says what an upload waits for.
  "Waits until a backup place answers" means: Album first asks your backup which Mac is the active one. Another Mac can
  have stopped the link. A stop does not wait for that, and the files of a deleted photo do not wait either.
- **Update:** a link shows the album as it was when you shared it. Album says "3 changes since you shared". **Update
  link** uploads only what is new and deletes what left. What left goes first, also while uploads wait for the backup, the
  network or the battery. The link stays the same.
- **A deleted photo** leaves all links without an update. Album deletes its files at once, so nobody can open it any more.
  Then Album takes it out of the list of the link. While no backup place answers, the list has to wait: the page still has a
  place for the photo and says "This photo is no longer here." Its name, its date and the sizes of its files stay in the list
  until then. The sheet says this too. The same happens to a photo that you took out with **Update link**.
- **Stop sharing:** Album deletes the list and the page first, then every file. Then it lists the files again, and says
  that the link is gone only when nothing is left. When the storage does not answer, Album says that the link is still
  public and tries again until the files are gone, also after a restart.

- **Forget this link…** is only there when Album cannot delete the files, for example because the account at the storage
  company is closed. Album then forgets the link. If the storage still exists, people with an open link can still open it.

Two things that no app can take back: files that somebody downloaded, and a copy that a browser or a cache keeps for up to
one hour.

## If something is wrong

| Album says | Do this |
|---|---|
| The storage refused the key. Check both keys, then import the policy file again. | Copy both keys again from the tab Users. Then do step 3 again. |
| The key may not upload public files. Import the policy file again. | Do step 3 again. `s3:PutObjectAcl` is missing. |
| The key may not delete files. Import the policy file again. | Do step 3 again. `s3:DeleteObject` is missing. |
| There is no bucket with this name in this region. Check the bucket, the region and the endpoint. | Compare them with the tab Overview of the bucket. |
| This address does not show the bucket. … | Empty "Public address". Without one, check the bucket and the region. |
| The storage keeps deleted files. Make a new bucket without Object Lock and versioning. | Do step 2 again. |
| Everybody can list the files in this bucket. Make the bucket itself private. | Set the access of the bucket to private. |
| This bucket has other files. Make a new bucket only for sharing. | Make a new bucket. Do not delete files to make this one empty. |
| Your links are in the bucket "…". Enter this bucket again, or stop the links first. | A link stays in its bucket. Stop all links before you take another bucket. |
| Your links use the endpoint "…". Enter this endpoint again, or stop the links first. | The same bucket name at another endpoint can be another bucket. Copy the endpoint again. |
| The bucket of this link is a backup place too. Choose another bucket for the backup in the settings. | Only on a new Mac: its backup place is the bucket of your links. In Settings → Backup places, give the backup a bucket of its own. Album copies the backup there. "Test sharing" takes the old bucket only when it has nothing but the folder `s/`. |
| The link is still public. The storage does not answer. (Or: People may still be able to open the link. …) | Wait: Album tries again. If the key does not exist any more, enter a new one in the settings. |

## If this Mac is lost

- **You have a recovered library on a new Mac.** Your links are in it. Settings → Sharing names their bucket. Enter its
  access key and secret key, then choose **Test sharing**. Now you can update and stop the links. Make a new key at
  OVHcloud when you do not have the old one. A link that was not finished on the old Mac waits until you update it or stop
  it. Album does not know at first whether the old Mac finished it, so it says that people may be able to open the link.
  When Album has the storage again, it asks at the address of the link, like a visitor. When the link is there, Album says
  so. Many buckets answer "forbidden" and not "not found" for a file that is not there. Then the sentence stays until you
  update the link or stop it.
- **You chose "Use this Mac again".** The library of the other Mac comes back to this one. A link that only this Mac knew
  stays in Album: "This link is from before your library moved." You can stop it. You can also update it when its album is
  still there. But you can also have stopped it on the other Mac. So Album first looks in the storage whether the link still
  exists. A link that you stopped leaves the list by itself, and its address never opens again. Until the storage answers,
  the link stays in the list, and "Update link" waits.
- **You do not have the library.** Delete the bucket for sharing in the Control Panel: tab **Containers**, menu `...` of
  the bucket, **Delete**. That stops every link, and no backup is in it. The Control Panel empties a bucket only up to
  2,000 objects. For a larger one:
  1. Open the bucket and its tab **Objects**. In each folder below `s/`, delete the files `list` and `index.html`. From
     then on the links open nothing.
  2. Open the tab **Lifecycle** and choose **Create a rule**. Let the objects expire after 1 day, and let unfinished
     multipart uploads end after 1 day.
  3. OVHcloud applies most rules within 24 hours; a large bucket can take longer. Delete the bucket when it is empty.

  When you cannot wait, delete the user for sharing too. That does not stop the links, but nobody can change them with a
  key from the lost Mac.

## What OVHcloud says, and what nobody has tested

From the pages of OVHcloud (list below, read in December 2026):

- the names of the menus, tabs and fields
- Offsite Replication turns versioning on, and Object Lock cannot be turned off later
- a Local Zone has no ACL for one file, and every key of a project opens every bucket there
- the forms of the endpoints
- the list of rights that a policy can have. `s3:DeleteObjectVersion` is not in it, so Album deletes by name in a bucket
  without versioning
- an imported policy replaces the one that the user has
- the three deployment modes: a 1-AZ Region costs less than a 3-AZ Region, and a 3-AZ Region has three separate zones
- the two choices for the encryption, and that OVHcloud manages the keys of SSE-OMK
- 2,000 objects as the limit for a bucket that the Control Panel empties, and the times of a lifecycle rule

Not tested by anybody, because Album has been tried only with a storage of its own tests:

- all steps of this document with a real OVHcloud account
- whether the storage takes the policy as it is
- the exact words of the choices on the page for a new bucket. The guide for a new bucket does not name the deployment
  modes; the names here are from the page that compares them
- whether a bucket without versioning answers a question about versions
- how soon a deleted file is gone for visitors. "Test sharing" checks this with one file

## The OVHcloud guides

- Users and policies:
  <https://docs.ovhcloud.com/en/guides/storage-and-backup/object-storage/s3-identity-and-access-management>
  (US: <https://docs.us.ovhcloud.com/en/storage-and-backup/object-storage/identity-and-access-management>)
- Rights of buckets and files (ACL): <https://docs.ovhcloud.com/en/guides/storage-and-backup/object-storage/s3-bucket-acl>
- Public files in a private bucket:
  <https://docs.ovhcloud.com/en/guides/storage-and-backup/object-storage/s3-share-object-externally>
- What the storage supports: <https://docs.ovhcloud.com/en/guides/storage-and-backup/object-storage/s3-s3-compliancy>
- A new bucket, and how to delete one:
  <https://docs.ovhcloud.com/en/guides/storage-and-backup/object-storage/s3-getting-started-with-object-storage>
- Deployment modes: <https://docs.ovhcloud.com/en/guides/storage-and-backup/object-storage/s3-regions-comparison>
- Endpoints and regions: <https://docs.ovhcloud.com/en/guides/storage-and-backup/object-storage/s3-location>
  (US: <https://docs.us.ovhcloud.com/en/storage-and-backup/object-storage/endpoints-geoavailability>)
- Local Zones: <https://docs.ovhcloud.com/en/guides/storage-and-backup/object-storage/s3-local-zones-limitations>
- Lifecycle rules: <https://docs.ovhcloud.com/en/guides/storage-and-backup/object-storage/s3-bucket-lifecycle>
