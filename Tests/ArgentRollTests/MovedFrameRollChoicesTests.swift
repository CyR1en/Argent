import ArgentCore
import CryptoKit
import Darwin
import Foundation
import Testing
@testable import ArgentRoll

@Suite struct MovedFrameRollChoicesTests {
    @Test func aMovePreservesTheRawsBytesModificationDateAndExtendedAttributes() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        defer { try? files.removeItem(at: root) }
        for folder in [source, destination] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let raw = try frame("DSC00001.ARW", in: source).url
        let target = destination.appendingPathComponent(raw.lastPathComponent)
        let attribute = "camera.argent.test"
        try #require(setxattr(raw.path, attribute, [UInt8(1)], 1, 0, 0) == 0)
        try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: raw.path)
        let names = try attributeNames(of: raw)
        let digest = try SHA256.hash(data: Data(contentsOf: raw))
        let date = try #require(raw.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)

        try #require(FrameFiles.move([raw], into: destination) == [.moved(target)])
        let movedNames = try attributeNames(of: target)
        #expect(movedNames == names)
        #expect(try SHA256.hash(data: Data(contentsOf: target)) == digest)
        #expect(try target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == date)
    }

    @Test func aNewArrivalReplacesTheRecordLeftByADeletedRaw() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        defer { try? files.removeItem(at: root) }
        for folder in [source, destination] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let incoming = try frame("DSC00001.ARW", in: source)
        let target = destination.appendingPathComponent(incoming.url.lastPathComponent)
        let sha256 = try RecipeStore.sha256(of: incoming.url)
        let record = destination.appendingPathComponent(".argent-arrival-\(sha256)")
        let earlier = "first-" + UUID().uuidString
        try Data("\(earlier)\n\(target.lastPathComponent)".utf8).write(to: record)
        let chosenStock = stock("source")
        var recipe = Recipe(frame: incoming, byteCount: RecipeStore.byteCount(of: incoming.url),
                            stock: chosenStock, stockDigest: chosenStock.digest, roll: RollControls(), own: FrameControls())
        recipe.raw.sha256 = sha256
        recipe.rollArrival = earlier

        try #require(FrameFiles.move([incoming.url], into: destination) == [.moved(target)])
        let arrived = Frame(id: incoming.id, url: target, info: incoming.info)
        let identifier = try #require(FrameFiles.arrival(of: target, sha256: sha256))
        #expect(identifier != earlier)
        #expect(try String(contentsOf: record, encoding: .utf8) == "\(identifier)\n\(target.lastPathComponent)")
        #expect(FrameFiles.isIncoming(recipe, for: arrived))

        try files.setAttributes([.immutable: true], ofItemAtPath: target.path)
        let blocked = FrameFiles.move([target], into: source)
        try files.setAttributes([.immutable: false], ofItemAtPath: target.path)
        #expect(blocked.allSatisfy { !$0.isMoved })
        #expect(try files.contentsOfDirectory(atPath: source.path).isEmpty)
        #expect(FrameFiles.arrival(of: target, sha256: sha256) == identifier)

        try #require(FrameFiles.move([target], into: source) == [.moved(incoming.url)])
        #expect(!files.fileExists(atPath: record.path))
        let returnedIdentifier = try #require(FrameFiles.arrival(of: incoming.url, sha256: sha256))
        #expect(returnedIdentifier != identifier)

        let trashed = FrameFiles.trash([incoming.url]) { file in
            let placed = destination.appendingPathComponent(file.lastPathComponent)
            try files.moveItem(at: file, to: placed)
            return placed
        }
        #expect(trashed == [.moved(target)])
        #expect(FrameFiles.arrival(of: incoming.url, sha256: sha256) == returnedIdentifier)
        #expect(!files.fileExists(atPath: record.path))
    }

    @Test func aRecipeRecordsAnArrivalWithoutRequiringANewerVersion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let plain = try frame("DSC00001.ARW", in: root)
        let chosenStock = stock("source")
        var recipe = Recipe(frame: plain, byteCount: RecipeStore.byteCount(of: plain.url),
                            stock: chosenStock, stockDigest: chosenStock.digest, roll: RollControls(), own: FrameControls())
        let version = recipe.requiredVersion
        let before = try #require(JSONSerialization.jsonObject(with: recipe.encoded()) as? [String: Any])
        #expect(before["rollArrival"] == nil)
        #expect(version < Recipe.currentVersion)

        let identifier = UUID().uuidString
        recipe.rollArrival = identifier
        let after = try #require(JSONSerialization.jsonObject(with: recipe.encoded()) as? [String: Any])
        #expect(after["rollArrival"] as? String == identifier)
        #expect(recipe.requiredVersion == version)
    }

    @Test(arguments: [false, true], [false, true])
    func aNewerIncomingRecipeKeepsItsPrintWithoutChangingTheDestinationRoll(journalOnly: Bool, rename: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        let library = root.appendingPathComponent("Recipes")
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in [source, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        let existing = try frame("DSC00001.ARW", in: destination)
        let incoming = try frame("DSC00002.ARW", in: source)
        let destinationStock = stock("destination")
        let sourceStock = stock("source")
        let destinationControls = RollControls(ratedAt: .twoStopsUnder, labBalance: .cool)
        let sourceControls = RollControls(ratedAt: .oneStopOver, labBalance: .warm)
        let writer = RecipeWriter()
        let existingRecipe = Recipe(frame: existing, byteCount: RecipeStore.byteCount(of: existing.url),
                                    stock: destinationStock, stockDigest: destinationStock.digest,
                                    roll: destinationControls, own: FrameControls(), editRevision: 10, editLineage: "destination")
        _ = try await writer.commit(recipe: existingRecipe, for: existing, library: library)
        let own = journalOnly ? FrameControls(labBalance: .neutral) : FrameControls()
        let incomingRecipe = Recipe(frame: incoming, byteCount: RecipeStore.byteCount(of: incoming.url),
                                    stock: sourceStock, stockDigest: sourceStock.digest,
                                    roll: sourceControls, own: own, editRevision: 100, editLineage: "source")
        let saved = try await writer.commit(recipe: incomingRecipe, for: incoming, library: library)
        if journalOnly { try FileManager.default.removeItem(at: RecipeStore.besideRaw(incoming.url)) }

        let target = destination.appendingPathComponent(incoming.url.lastPathComponent)
        try #require(FrameFiles.move([incoming.url], into: destination) == [.moved(target)])
        let renamed = destination.appendingPathComponent("Renamed.ARW")
        if rename {
            try FileManager.default.moveItem(at: target, to: renamed)
            if !journalOnly {
                try FileManager.default.moveItem(at: RecipeStore.besideRaw(target), to: RecipeStore.besideRaw(renamed))
            }
        }
        let moved = Frame(id: 1, url: rename ? renamed : target, info: incoming.info)
        let frames = [existing, moved]
        let sidecars = frames.map { RecipeStore.checked(for: $0, library: library, check: .knownOnly) }
        let reopened = RestoredRoll(frames: frames, checked: sidecars)
        let reader = RecipeWriter()
        // The renamed sidecar still names the original RAW. Test RecipeWriter's recovery from
        // that sidecar alone, without falling back to the journal for the same recipe.
        let restoreLibrary = rename && !journalOnly ? root.appendingPathComponent("Sidecar Recovery") : library
        let loaded = try await reader.load(for: moved, library: restoreLibrary)
        let kept = try #require(loaded)
        let resident = try await reader.load(for: existing, library: library)
        let journal = RestoredRoll(frames: frames, recipes: [resident, kept])

        for (restored, hasIncomingRecipe) in [(reopened, !journalOnly && !rename), (journal, true)] {
            #expect(restored.stockID == destinationStock.id)
            #expect(restored.controls == destinationControls)
            #expect(restored.overrides[existing.url] == nil)
            if !hasIncomingRecipe { continue }
            let own = restored.overrides[moved.url]
            #expect(own?.stock == sourceStock.id)
            let settings = own?.applied(to: destinationControls).settings(for: sourceStock)
            #expect(settings == saved.frame.applied(to: saved.roll).settings(for: sourceStock))
        }
        #expect(kept.render == saved.render)

        // A later save in the destination can let the frame follow its new roll and restore that roll's latest choices.
        let updated = RollControls(ratedAt: .boxSpeed, labBalance: .warm)
        let editedHere = Recipe(frame: moved, byteCount: RecipeStore.byteCount(of: moved.url),
                                stock: destinationStock, stockDigest: destinationStock.digest,
                                roll: updated, own: FrameControls(), previous: kept, editRevision: 101, editLineage: kept.editLineage)
        #expect(editedHere.rollArrival != nil)
        _ = try await reader.commit(recipe: editedHere, for: moved, library: library)
        let savedHere = try await reader.load(for: moved, library: library)
        let restoredHere = RestoredRoll(frames: frames, recipes: [resident, savedHere])
        #expect(restoredHere.stockID == destinationStock.id)
        #expect(restoredHere.controls == updated)
        #expect(restoredHere.overrides.isEmpty)
    }

    @Test func puttingBackTheRawAndSidecarRestoresTheSameArrival() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        let trash = root.appendingPathComponent("Trash")
        let library = root.appendingPathComponent("Recipes")
        defer { try? files.removeItem(at: root) }
        for folder in [source, destination, trash] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let resident = try frame("DSC00001.ARW", in: destination)
        let incoming = try frame("DSC00002.ARW", in: source)
        let destinationStock = stock("destination"), sourceStock = stock("source")
        let destinationControls = RollControls(ratedAt: .twoStopsUnder, labBalance: .cool)
        let sourceControls = RollControls(ratedAt: .oneStopOver, labBalance: .warm)
        let writer = RecipeWriter()
        let residentRecipe = Recipe(frame: resident, byteCount: RecipeStore.byteCount(of: resident.url),
                                    stock: destinationStock, stockDigest: destinationStock.digest,
                                    roll: destinationControls, own: FrameControls(), editRevision: 10, editLineage: "destination")
        _ = try await writer.commit(recipe: residentRecipe, for: resident, library: library)
        let incomingRecipe = Recipe(frame: incoming, byteCount: RecipeStore.byteCount(of: incoming.url),
                                    stock: sourceStock, stockDigest: sourceStock.digest,
                                    roll: sourceControls, own: FrameControls(), editRevision: 100, editLineage: "source")
        _ = try await writer.commit(recipe: incomingRecipe, for: incoming, library: library)
        let moved = Frame(id: 1, url: destination.appendingPathComponent(incoming.url.lastPathComponent), info: incoming.info)
        try #require(FrameFiles.move([incoming.url], into: destination) == [.moved(moved.url)])
        let records = try files.contentsOfDirectory(atPath: destination.path).filter { $0.hasPrefix(".argent-arrival-") }
        let record = destination.appendingPathComponent(try #require(records.first))

        let trashed = trash.appendingPathComponent(moved.url.lastPathComponent)
        try #require(FrameFiles.trash([moved.url]) { file in
            let target = trash.appendingPathComponent(file.lastPathComponent)
            try files.moveItem(at: file, to: target)
            return target
        } == [.moved(trashed)])
        #expect(files.fileExists(atPath: record.path))
        #expect(!files.fileExists(atPath: trash.appendingPathComponent(record.lastPathComponent).path))
        #expect(RollScanner.rawFiles(in: destination).map(\.lastPathComponent) == [resident.url.lastPathComponent])
        try files.moveItem(at: trashed, to: moved.url)
        try files.moveItem(at: RecipeStore.besideRaw(trashed), to: RecipeStore.besideRaw(moved.url))

        let frames = [resident, moved]
        let restored = RestoredRoll(frames: frames, checked: RecipeStore.checked(for: frames, library: library))
        #expect(restored.stockID == destinationStock.id)
        #expect(restored.controls == destinationControls)
        #expect(restored.overrides[moved.url]?.stock == sourceStock.id)
        #expect(restored.overrides[moved.url]?.labBalance == sourceControls.labBalance)
    }

    @Test(arguments: [false, true])
    func aDifferentRawReusingAnArrivalNameIsLocal(digestKnown: Bool) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        let library = root.appendingPathComponent("Recipes")
        defer { try? files.removeItem(at: root) }
        for folder in [source, destination] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let incoming = try frame("DSC00001.ARW", in: source)
        let target = destination.appendingPathComponent(incoming.url.lastPathComponent)
        try #require(FrameFiles.move([incoming.url], into: destination) == [.moved(target)])
        try files.removeItem(at: target)
        try Data("A different exposure".utf8).write(to: target)
        let replacement = Frame(id: 0, url: target, info: incoming.info)
        if digestKnown { try await cacheDigest(of: target) }
        else { try #require(SourceDigests.shared.known(target) == nil) }
        let chosenStock = stock("destination")
        let recipe = Recipe(frame: replacement, byteCount: RecipeStore.byteCount(of: target),
                            stock: chosenStock, stockDigest: chosenStock.digest,
                            roll: RollControls(), own: FrameControls(), editRevision: 10, editLineage: "destination")
        #expect((recipe.rollArrival == nil) == digestKnown)

        let writer = RecipeWriter()
        _ = try await writer.commit(recipe: recipe, for: replacement, library: library)
        let loaded = try #require(try await writer.load(for: replacement, library: library))
        #expect(!FrameFiles.isIncoming(loaded, for: replacement))
        var withoutStamp = loaded
        withoutStamp.rollArrival = nil
        #expect(!FrameFiles.isIncoming(withoutStamp, for: replacement))
        let restored = RestoredRoll(frames: [replacement], recipes: [loaded])
        #expect(restored.stockID == chosenStock.id)
        #expect(restored.overrides.isEmpty)
    }

    @Test func aRawThatCannotBeHashedStaysInItsSourceFolder() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let raw = root.appendingPathComponent("DSC00001.ARW", isDirectory: true)
        let destination = root.appendingPathComponent("Destination")
        defer { try? files.removeItem(at: root) }
        for folder in [raw, destination] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }

        let outcomes = FrameFiles.move([raw], into: destination)

        #expect(files.fileExists(atPath: raw.path))
        #expect(try files.contentsOfDirectory(atPath: destination.path).isEmpty)
        guard case .failed(let reason)? = outcomes.first else {
            Issue.record("Expected the move to report a RAW read failure")
            return
        }
        #expect(reason.hasPrefix("the raw could not be read: "))
    }

    @Test(arguments: [false, true])
    func aFirstRecipeRecordsItsArrival(digestKnown: Bool) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        let library = root.appendingPathComponent("Recipes")
        defer { try? files.removeItem(at: root) }
        for folder in [source, destination] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let incoming = try frame("DSC00001.ARW", in: source)
        let target = destination.appendingPathComponent(incoming.url.lastPathComponent)
        if !digestKnown {
            // A prior arrival under the same name can leave its record behind.
            let oldDigest = try RecipeStore.sha256(of: incoming.url)
            try #require(FrameFiles.move([incoming.url], into: destination) == [.moved(target)])
            try files.removeItem(at: target)
            let old = destination.appendingPathComponent(".argent-arrival-\(oldDigest)")
            try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: old.path)
            try Data("A different exposure".utf8).write(to: incoming.url)
        }
        try #require(FrameFiles.move([incoming.url], into: destination) == [.moved(target)])
        let url = digestKnown ? destination.appendingPathComponent("Renamed.ARW") : target
        if digestKnown {
            try files.moveItem(at: target, to: url)
            try await cacheDigest(of: url)
        } else {
            try #require(SourceDigests.shared.known(url) == nil)
        }
        let moved = Frame(id: 0, url: url, info: incoming.info)
        let chosenStock = stock("destination")
        let recipe = Recipe(frame: moved, byteCount: RecipeStore.byteCount(of: url),
                            stock: chosenStock, stockDigest: chosenStock.digest,
                            roll: RollControls(), own: FrameControls(), editRevision: 10, editLineage: "destination")
        #expect(recipe.raw.sha256 == nil)
        #expect(recipe.rollArrival != nil)

        let writer = RecipeWriter()
        _ = try await writer.commit(recipe: recipe, for: moved, library: library)
        let loaded = try #require(try await writer.load(for: moved, library: library))
        let restored = RestoredRoll(frames: [moved], recipes: [loaded])
        #expect(restored.stockID == chosenStock.id)
        #expect(restored.overrides.isEmpty)
    }

    @Test func aReadOnlyRawCanSeedAnEmptyRollWithoutGivingLaterArrivalsTheRollsChoices() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in [source, destination] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let first = try frame("DSC00001.ARW", in: source)
        let second = try frame("DSC00002.ARW", in: source)
        var arrived: [Frame] = []
        for (revision, frame) in [first, second].enumerated() {
            let chosenStock = stock(frame.name)
            let recipe = Recipe(frame: frame, byteCount: RecipeStore.byteCount(of: frame.url),
                                stock: chosenStock, stockDigest: chosenStock.digest, roll: RollControls(), own: FrameControls(),
                                editRevision: UInt64(revision + 1))
            try recipe.encoded().write(to: RecipeStore.besideRaw(frame.url))
            if frame == first {
                try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: frame.url.path)
            }
            let target = destination.appendingPathComponent(frame.url.lastPathComponent)
            try #require(FrameFiles.move([frame.url], into: destination) == [.moved(target)])
            arrived.append(Frame(id: revision, url: target, info: frame.info))
        }
        let library = root.appendingPathComponent("Recipes")
        let restored = RestoredRoll(frames: arrived, recipes: arrived.map { RecipeStore.read(for: $0, library: library) })
        #expect(restored.stockID == first.name)
        #expect(restored.overrides[arrived[0].url]?.stock == first.name)
        #expect(restored.overrides[arrived[1].url]?.stock == second.name)
    }

    private func attributeNames(of url: URL) throws -> Set<String> {
        let count = listxattr(url.path, nil, 0, 0)
        try #require(count >= 0)
        guard count > 0 else { return [] }
        var bytes = [UInt8](repeating: 0, count: count)
        let read = listxattr(url.path, &bytes, count, 0)
        try #require(read == count)
        return Set(bytes.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
    }

    private func cacheDigest(of url: URL) async throws {
        let digests = SourceDigests.shared
        // A fresh or just-renamed fixture is too recent for SourceDigests to cache.
        try await Task.sleep(for: .nanoseconds(digests.settleNanoseconds))
        let verified = try digests.digest(of: url)
        try #require(digests.known(url) == verified)
    }

    private func frame(_ name: String, in folder: URL) throws -> Frame {
        let url = folder.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return Frame(id: 0, url: url, info: ARWFrameInfo())
    }

    private func stock(_ id: String) -> Stock {
        Stock(id: id, displayName: id, status: "synthetic", boxSpeed: 400, densityRange: 2.5,
              exposurePerUnit: SIMD3(0.8, 0.85, 0.8), negative: LUT3D.identity(size: 5), print: LUT3D.identity(size: 5))
    }
}
