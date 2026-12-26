import GRDB

/// The catalog schema. Add new migrations at the end; never edit a shipped one.
enum Migrations {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.create(table: "asset") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("contentHash", .text).notNull().unique()
                t.column("originalName", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("captureDate", .datetime).notNull().indexed()
                t.column("timeZoneOffsetSeconds", .integer)
                t.column("byteSize", .integer).notNull()
                t.column("pixelWidth", .integer)
                t.column("pixelHeight", .integer)
                t.column("durationSeconds", .double)
                t.column("cameraModel", .text)
                t.column("cameraSerial", .text)
                t.column("lensModel", .text)
                t.column("focalLength", .double)
                t.column("aperture", .double)
                t.column("shutterSeconds", .double)
                t.column("iso", .integer)
                t.column("place", .text)
                t.column("remoteID", .text).notNull().unique()
                t.column("localPath", .text)
                t.column("localVerified", .boolean).notNull().defaults(to: false)
                t.column("pinned", .boolean).notNull().defaults(to: false)
                t.column("importedAt", .datetime).notNull()
            }

            try db.create(table: "assetSubject") { t in
                t.belongsTo("asset", onDelete: .cascade).notNull()
                t.column("label", .text).notNull().indexed()
                t.column("confidence", .double).notNull()
                t.primaryKey(["assetID", "label"])
            }

            try db.create(table: "collection") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull().unique().collate(.nocase)
                t.column("createdAt", .datetime).notNull()
            }

            try db.create(table: "assetCollection") { t in
                t.belongsTo("asset", onDelete: .cascade).notNull()
                t.belongsTo("collection", onDelete: .cascade).notNull()
                t.column("addedAt", .datetime).notNull()
                t.primaryKey(["assetID", "collectionID"])
            }

            try db.create(table: "person") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text)
                t.column("createdAt", .datetime).notNull()
            }

            try db.create(table: "assetPerson") { t in
                t.belongsTo("asset", onDelete: .cascade).notNull()
                t.belongsTo("person", onDelete: .cascade).notNull()
                t.primaryKey(["assetID", "personID"])
            }

            try db.create(table: "cardFile") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("cameraSerial", .text).notNull()
                t.column("quickKey", .text).notNull()
                t.column("relativePath", .text).notNull()
                t.column("contentHash", .text).indexed()
                t.belongsTo("asset", onDelete: .setNull)
                t.column("firstSeenAt", .datetime).notNull()
                t.uniqueKey(["cameraSerial", "quickKey"])
            }

            try db.create(table: "uploadJob") { t in
                t.autoIncrementedPrimaryKey("id")
                // Assets with upload jobs must not be deleted (no cascade).
                t.belongsTo("asset", onDelete: .restrict)
                t.column("role", .text).notNull()
                t.column("destinationID", .text).notNull()
                t.column("remoteKey", .text).notNull()
                t.column("localFile", .text).notNull()
                t.column("byteCount", .integer).notNull()
                t.column("sha256Hex", .text).notNull()
                t.column("crc64", .integer).notNull()
                t.column("status", .text).notNull()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("nextAttemptAt", .datetime)
                t.column("lastError", .text)
                t.column("resumeState", .blob)
                t.column("updatedAt", .datetime).notNull()
                t.uniqueKey(["destinationID", "remoteKey"])
            }
            try db.create(index: "uploadJob_on_destination_status", on: "uploadJob", columns: ["destinationID", "status"])

            // Free-text search. The rowid is the asset id. Catalog methods keep it in sync
            // through `SearchIndex.reindex(_:assetIDs:)`.
            try db.create(virtualTable: "assetSearch", using: FTS5()) { t in
                t.tokenizer = .unicode61(diacritics: .remove)
                t.prefixes = [2, 3]
                t.column("originalName")
                t.column("place")
                t.column("lens")
                t.column("camera")
                t.column("subjects")
                t.column("collections")
                t.column("people")
            }
        }

        // MARK: - Edits

        // One non-destructive edit recipe (JSON `EditRecipe`) per photo.
        migrator.registerMigration("m2-edits") { db in
            try db.create(table: "edit") { t in
                t.primaryKey("assetID", .integer)
                    .references("asset", onDelete: .cascade)
                t.column("recipe", .text).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
            // Photos whose thumbnails do not show their current recipe yet (the original was not
            // available when the edit was saved or reverted). The engine makes them again later.
            try db.create(table: "editThumbnailStale") { t in
                t.primaryKey("assetID", .integer)
                    .references("asset", onDelete: .cascade)
                t.column("markedAt", .datetime).notNull()
            }
        }

        // MARK: - Pause and delete
        migrator.registerMigration("m2-delete") { db in
            try db.alter(table: "asset") { t in
                t.add(column: "deletedAt", .datetime)
                t.add(column: "purgedAt", .datetime)
            }
            try db.create(index: "asset_on_deletedAt", on: "asset", columns: ["deletedAt"])
            // Remote objects of purged assets that are still to be deleted. `uploadJob.status` also gains
            // "cancelled" (a text column: no schema change).
            try db.create(table: "remoteDeletion") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("asset", onDelete: .restrict).notNull()
                t.column("destinationID", .text).notNull()
                t.column("remoteKey", .text).notNull()
                t.column("status", .text).notNull()
                t.column("eligibleAt", .datetime).notNull()
                t.column("lastError", .text)
                t.column("updatedAt", .datetime).notNull()
                t.uniqueKey(["destinationID", "remoteKey"])
            }
        }

        // MARK: - Faces

        migrator.registerMigration("m2-faces") { db in
            try db.create(table: "face") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("asset", onDelete: .cascade).notNull()
                t.belongsTo("person", onDelete: .setNull)
                // The face box, normalized to the image, origin bottom-left (as Vision reports it).
                t.column("x", .double).notNull()
                t.column("y", .double).notNull()
                t.column("w", .double).notNull()
                t.column("h", .double).notNull()
                t.column("quality", .double).notNull()
                // 512 × Float32, little-endian.
                t.column("embedding", .blob).notNull()
                // The asset's capture date, for date-aware matching.
                t.column("captureDate", .datetime).notNull()
                t.column("createdAt", .datetime).notNull()
            }
            try db.alter(table: "person") { t in
                t.add(column: "hidden", .boolean).notNull().defaults(to: false)
                t.add(column: "coverFaceID", .integer).references("face", onDelete: .setNull)
            }
            try db.alter(table: "asset") { t in
                t.add(column: "facesScannedAt", .datetime)
            }
        }

        // MARK: - Favourites and AI edits

        migrator.registerMigration("m5-favourites-ai") { db in
            try db.alter(table: "asset") { t in
                t.add(column: "isFavourite", .boolean).notNull().defaults(to: false)
                // The first original of an AI edit, never another AI edit.
                t.add(column: "aiSourceID", .integer).references("asset", onDelete: .setNull)
                // What the user asked for; null for every asset that is no AI edit.
                t.add(column: "aiPrompt", .text)
                t.add(column: "aiHeld", .boolean).notNull().defaults(to: false)
            }
            try db.create(index: "asset_on_aiSourceID", on: "asset", columns: ["aiSourceID"])
        }

        // MARK: - Recovery

        migrator.registerMigration("m6-recovery") { db in
            // Which library this is, and which Mac wrote this catalog (`LibraryRow`): one row, made by the engine.
            try db.create(table: "libraryInfo") { t in
                t.primaryKey("id", .integer).check { $0 == 1 }
                t.column("libraryID", .text).notNull()
                t.column("macID", .text).notNull()
                t.column("macName", .text)
                t.column("hardware", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("recoveredAt", .datetime)
                t.column("dailyRecipient", .text)
                t.column("recoveryRecipient", .text)
                t.column("isLoaded", .boolean).notNull().defaults(to: true)
                t.column("mustClaim", .boolean).notNull().defaults(to: false)
                t.column("claimName", .text)
                t.column("informationName", .text)
                t.column("knownDeletionID", .integer).notNull().defaults(to: 0)
                t.column("unknownFiles", .integer).notNull().defaults(to: 0)
                t.column("seenCopy", .text)
                t.column("seenCopyTurn", .text)
                t.column("seenInformation", .text)
                t.column("loadedDigest", .text)
            }
            // The newest remote deletion that each catalog copy knows (`remoteDeletion.id`).
            try db.create(table: "catalogCopy") { t in
                t.primaryKey("remoteKey", .text)
                t.column("lastDeletionID", .integer).notNull()
                t.column("takenAt", .datetime).notNull()
            }
            // Photos that a recovery still works on (`RecoveryItem`).
            try db.create(table: "recoveryItem") { t in
                t.primaryKey("assetID", .integer).references("asset", onDelete: .cascade)
                t.column("state", .text).notNull().indexed()
                t.column("reason", .text)
                t.column("localCandidate", .text)
                t.column("keepsThumbnails", .boolean).notNull().defaults(to: false)
                t.column("needsCheck", .boolean).notNull().defaults(to: false)
                t.column("needsSpace", .boolean).notNull().defaults(to: false)
                t.column("wantedAt", .datetime)
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("nextAttemptAt", .datetime)
                t.column("lastError", .text)
            }
            // Places that must be listed before any photo is prepared for them: they can hold a backup already.
            try db.create(table: "placeCheck") { t in
                t.primaryKey("destinationID", .text)
                t.column("requestedAt", .datetime).notNull()
            }
            // Copies of the daily key with an old passphrase that must go.
            try db.create(table: "keyRemoval") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("destinationID", .text).notNull()
                t.column("remoteKey", .text).notNull()
                t.column("status", .text).notNull()
                t.column("eligibleAt", .datetime).notNull()
                t.column("lastError", .text)
                t.column("updatedAt", .datetime).notNull()
                t.uniqueKey(["destinationID", "remoteKey"])
            }
        }

        // MARK: - Sharing

        // Everything that is needed to change or stop a link, also after a recovery: the keys, the place and the files.
        // The catalog leaves this Mac only encrypted.
        migrator.registerMigration("m6-shares") { db in
            try db.create(table: "share") { t in
                t.primaryKey("id", .text)
                // The album can go, the link stays until somebody stops it.
                t.column("collectionID", .integer).references("collection", onDelete: .setNull)
                t.column("title", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.column("allowsRAW", .boolean).notNull()
                t.column("hasPassword", .boolean).notNull()
                // Never the password itself.
                t.column("linkKey", .blob).notNull()
                t.column("salt", .blob).notNull()
                t.column("shareKey", .blob).notNull()
                t.column("endpoint", .text).notNull()
                t.column("region", .text).notNull()
                t.column("bucket", .text).notNull()
                t.column("publicAddress", .text).notNull()
                t.column("state", .text).notNull()
                // Counts the requests ("Create", "Update"), so that work for an older one never counts as done.
                t.column("revision", .integer).notNull()
                // The list that visitors see now (JSON); null before the first one.
                t.column("published", .blob)
                t.column("problem", .text)
            }
            // The photos and videos that the link was made or updated for.
            try db.create(table: "shareItem") { t in
                t.column("shareID", .text).notNull().references("share", onDelete: .cascade)
                t.column("assetID", .integer).notNull().references("asset", onDelete: .cascade)
                t.column("position", .integer).notNull()
                // The content with its edits; another value is a change.
                t.column("source", .text).notNull()
                t.column("leftOut", .text)
                t.primaryKey(["shareID", "assetID"])
            }
            // The encrypted files in the storage. A row is there before its file is.
            try db.create(table: "shareFile") { t in
                t.primaryKey("id", .text)
                t.column("shareID", .text).notNull().references("share", onDelete: .cascade)
                t.column("assetID", .integer).notNull()
                t.column("role", .text).notNull()
                t.column("source", .text).notNull()
                t.column("width", .integer).notNull()
                t.column("height", .integer).notNull()
                t.column("bytes", .integer).notNull()
                t.column("isStored", .boolean).notNull()
            }
            try db.create(index: "shareFile_on_shareID", on: "shareFile", columns: ["shareID"])
            try db.create(index: "shareItem_on_assetID", on: "shareItem", columns: ["assetID"])
        }

        // MARK: - Space

        // `uploadJob.role` also gains "editing" (a text column: no schema change).
        migrator.registerMigration("m6-space") { db in
            try db.alter(table: "asset") { t in
                t.add(column: "lastUsedAt", .datetime)
            }
            try db.alter(table: "cardFile") { t in
                t.add(column: "cleanedAt", .datetime)
            }
            try db.alter(table: "recoveryItem") { t in
                t.add(column: "hasCopy", .boolean).notNull().defaults(to: false)
            }
            // What this Mac has to show a photo or video without its original (`LocalCopy`).
            try db.create(table: "localCopy") { t in
                t.primaryKey("assetID", .integer).references("asset", onDelete: .cascade)
                t.column("state", .text).notNull().indexed()
                t.column("version", .integer).notNull()
                t.column("reason", .text)
                // The version of Album that could not make it.
                t.column("build", .text)
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("nextAttemptAt", .datetime)
                t.column("updatedAt", .datetime).notNull()
                // The thumbnails were made from this copy and look a little different from those of the original.
                t.column("hasOwnLook", .boolean).notNull().defaults(to: false)
            }
            // Originals whose removal has started: the asset has no path any more, and the file can still be there.
            try db.create(table: "leavingOriginal") { t in
                t.primaryKey("assetID", .integer).references("asset", onDelete: .cascade)
                t.column("path", .text).notNull()
                t.column("startedAt", .datetime).notNull()
            }
            // Originals on this Mac whose content is not the one from their import.
            try db.create(table: "damagedOriginal") { t in
                t.primaryKey("assetID", .integer).references("asset", onDelete: .cascade)
                t.column("foundAt", .datetime).notNull()
            }
        }

        migrator.registerMigration("m6-space-refusals") { db in
            // Originals that macOS did not let Album remove: a locked file, for example. The next try is a day later.
            try db.create(table: "refusedRemoval") { t in
                t.primaryKey("assetID", .integer).references("asset", onDelete: .cascade)
                t.column("refusedAt", .datetime).notNull()
            }
        }

        migrator.registerMigration("m6-space-copies") { db in
            // How often this Mac stopped while it made the copy, and how large the copy is.
            try db.alter(table: "localCopy") { t in
                t.add(column: "interruptions", .integer).notNull().defaults(to: 0)
                t.add(column: "byteCount", .integer)
            }
        }

        // What is known of the list of a link while `published` is null (`ShareRecord.ListMark`).
        migrator.registerMigration("m6-share-list") { db in
            try db.alter(table: "share") { t in t.add(column: "listMark", .text) }
        }

        // Videos that Album or the Mac did not survive while they were made for a link (`shareEncodeInterruptions`).
        migrator.registerMigration("m6-share-encodes") { db in
            try db.create(table: "shareEncode") { t in
                t.primaryKey("assetID", .integer).references("asset", onDelete: .cascade)
                t.column("interruptions", .integer).notNull()
            }
        }

        migrator.registerMigration("m6-space-slow-places") { db in
            // Not macOS but the two places: both need too long to confirm the original.
            try db.alter(table: "refusedRemoval") { t in
                t.add(column: "isSlowPlaces", .boolean).notNull().defaults(to: false)
            }
        }

        // MARK: - Presets

        // The user's own and imported presets (`Preset`). No photo refers to a row: its edit has a copy.
        migrator.registerMigration("m7-presets") { db in
            try db.create(table: "preset") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("groupName", .text).notNull()
                // `PresetValues`, and the list of what Album leaves out (JSON).
                t.column("content", .text).notNull()
                t.column("missing", .text).notNull()
                t.column("createdAt", .datetime).notNull()
            }
        }

        // MARK: - Groups of similar photos

        // `assetLikeness`: the scan has looked at the photo. `assetGroup`: a row that the user made (`byHand`) stays as it is,
        // and one without a group says that the user took the photo out.
        migrator.registerMigration("m7-groups") { db in
            try db.create(table: "assetLikeness") { t in
                t.primaryKey("assetID", .integer).references("asset", onDelete: .cascade)
                t.column("sharpness", .double).notNull()
                t.column("scannedAt", .datetime).notNull()
            }
            try db.create(table: "assetGroup") { t in
                t.primaryKey("assetID", .integer).references("asset", onDelete: .cascade)
                t.column("groupID", .integer)
                t.column("byHand", .boolean).notNull().defaults(to: false)
                t.column("isTop", .boolean).notNull().defaults(to: false)
            }
            try db.create(index: "assetGroup_on_groupID", on: "assetGroup", columns: ["groupID"])
        }

        return migrator
    }
}
