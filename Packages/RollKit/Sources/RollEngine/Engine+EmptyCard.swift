import Foundation
import RollCore
import RollIngest

// MARK: - Empty card

extension Engine {
    /// The numbers of "delete all" for the card status. Nil while nobody knows them: the card is out, the library comes back,
    /// this Mac only shows it, or files of the card must be read first. Then the reading starts, and the app hears of its end.
    func countCard(_ cardID: String) async -> (count: CardCount, notSafe: Int)? {
        guard (try? requireChangesAllowed()) != nil, let session = cardSession(cardID) else { return nil }
        let catalog = self.catalog
        let ids = confirmedIDs
        let contents = cardContents[cardID] ?? CardContents()
        let counted = await Task.detached(priority: .utility) { () -> (CardCount, notSafe: Int)? in
            guard let count = try? CardCount(
                session.files, cameraSerial: session.serial, withoutSerial: session.withoutSerial, catalog: catalog,
                content: { contents[$0] }) else { return nil }
            let safe = count.inAlbum.filter { file, found in
                (try? CardCleanGate.passesCatalogChecks(
                    file, cameraSerial: session.serial, catalog: catalog, destinationIDs: ids, found: found)) != nil
            }
            return (count, count.inAlbum.count - safe.count)
        }.value
        guard let (count, notSafe) = counted, count.unread.isEmpty else {
            readContents(of: counted?.0.unread ?? [], cardID: cardID, unread: true)
            return nil
        }
        return (count, notSafe)
    }

    public func emptyCard(cardID: String, notInAlbum: Int, mark: Int) async throws -> CleanResult {
        let session = try sessionToEmpty(cardID)
        let catalog = self.catalog
        let importRuns = self.importRuns
        let willRead = engineHooks.willReadCardFile
        // Without the lock: this can read many files. An error here (the card, the catalog) ends it: a file never counts as
        // "not in Album" because a question failed.
        let counted = await Task.detached {
            Result {
                let files = try CardScanner.scan(session.card)
                var contents = CardContents()
                let count = try CardCount(
                    files, cameraSerial: session.serial, withoutSerial: session.withoutSerial, catalog: catalog,
                    content: { file in
                        willRead?(file.relativePath)
                        contents[file] = try CardContents.read(file, isCancelled: { importRuns.isSet })
                        return contents[file]
                    })
                return (files, count, contents)
            }
        }.value
        if case .failure(let error) = counted, error is CancellationError { throw EngineError.importInProgress }
        let (files, count, contents) = try counted.get()
        return try await withDestinationsLockHeld {
            try await emptyCardLocked(cardID: cardID, files: files, count: count, contents: contents, seen: (notInAlbum, mark))
        }
    }

    /// The card, when `emptyCard` may run now. While the library comes back, or on a Mac that only shows it, nobody knows what
    /// is only on the card.
    private func sessionToEmpty(_ cardID: String) throws -> CardSession {
        try requireChangesAllowed()
        guard let session = cardSession(cardID) else { throw EngineError.unknownCard(cardID) }
        guard !isImporting else { throw EngineError.importInProgress }
        return session
    }

    /// `seen`: how many files are not in Album, and which ones, as the user read it before the yes.
    private func emptyCardLocked(
        cardID: String, files: [CardMediaFile], count: CardCount, contents: CardContents, seen: (number: Int, mark: Int)
    ) async throws -> CleanResult {
        // Asked again: the count took a while.
        let session = try sessionToEmpty(cardID)
        let card = session.card, serial = session.serial
        let now = count.onlyOnCard.count
        guard now == seen.number, count.mark == seen.mark else {
            // The app hears of it, and asks for the new number.
            cardContents[cardID, default: CardContents()].add(contents)
            changeCardSession(cardID) { $0.files = files }
            throw now > seen.number ? EngineError.moreFilesOnlyOnCard(now) : .otherFilesOnlyOnCard
        }

        // From here on nothing throws: the answer says what went and what stayed. The files that no backup has go first, right
        // after the count. An import that starts meanwhile ends it.
        let catalog = self.catalog
        let importRuns = self.importRuns
        var gone: [CardMediaFile] = []
        for file in count.onlyOnCard {
            await engineHooks.beforeCardDelete?(file.relativePath)
            guard !isImporting else { break }
            let isGone = await Task.detached {
                // Another card can be at the same place by now, and the photo can be in Album: restored, or imported.
                guard file.isOnCard, file.isUnchanged,
                      (try? InAlbum.answer(
                          for: file, cameraSerial: serial, withoutSerial: session.withoutSerial, catalog: catalog,
                          hasSize: catalog.hasAsset(byteSize:), content: { contents[file] })) == .no,
                      !importRuns.isSet
                else { return false }
                return (try? FileManager.default.removeItem(at: file.url)) != nil
            }.value
            if isGone { gone.append(file) }
        }
        noteCleaned(gone, cameraSerial: serial)
        var deleted = gone.count, refused = 0
        for (file, found) in count.inAlbum {
            guard !isImporting else { break }
            switch await cleanIfSafe(file, cameraSerial: serial, found: found) {
            case .deleted: deleted += 1
            case .refused: refused += 1
            case .failed: break
            }
        }

        // What is left is read from the card, so a file that came after the count is not forgotten. When the card is out,
        // another one can be in its place.
        let found = try? await Task.detached {
            let files = try CardScanner.scan(card)
            return (files: files, onCard: files.filter(\.isOnCard).count, links: files.filter(\.isLink).count,
                    others: try CardScanner.otherFiles(card))
        }.value
        let left = cardSession(cardID) == nil ? nil : found
        changeCardSession(cardID) { session in
            if let left { (session.files, session.otherFiles) = (left.files, left.others) }
            // Nobody waits for the import or the backup of a file that is gone.
            for file in gone {
                session.requested[file.relativePath] = nil
                session.skipped.remove(file.relativePath)
                session.reviewRecipes[file.relativePath] = nil
            }
        }
        return CleanResult(
            deleted: deleted, refused: refused, skippedNotKept: 0,
            otherFiles: left.map { $0.others.count + $0.links } ?? session.otherFiles.count, deletedNotInAlbum: gone.count,
            notDeleted: left.map { max(0, $0.onCard - refused) } ?? count.onCard - deleted - refused)
    }

    /// For photos that the user deleted in Album and may restore: the card does not hold them any more. The key of a file
    /// without a serial number can be that of another photo.
    private func noteCleaned(_ files: [CardMediaFile], cameraSerial: String) {
        let ids = files.filter(\.hasSerial).compactMap {
            (try? catalog.cardFile(cameraSerial: cameraSerial, quickKey: $0.quickKey))?.id
        }
        try? catalog.noteCleaned(cardFileIDs: ids, at: currentDate())
    }
}
