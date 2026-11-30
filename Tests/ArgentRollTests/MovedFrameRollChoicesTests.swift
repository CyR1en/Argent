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
        let bytes = try Data(contentsOf: incoming.url)
        try #require(FrameFiles.move([incoming.url], into: destination) == [.moved(target)])
        let earlier = try #require(FrameFiles.arrival(of: target, sha256: sha256))
        try files.removeItem(at: target)
        try bytes.write(to: incoming.url)
        let chosenStock = stock("source")
        var recipe = Recipe(frame: incoming, byteCount: RecipeStore.byteCount(of: incoming.url),
                            stock: chosenStock, stockDigest: chosenStock.digest, roll: RollControls(), own: FrameControls())
        recipe.raw.sha256 = sha256
        recipe.rollArrival = earlier

        try #require(FrameFiles.move([incoming.url], into: destination) == [.moved(target)])
        let arrived = Frame(id: incoming.id, url: target, info: incoming.info)
        let identifier = try #require(FrameFiles.arrival(of: target, sha256: sha256))
        #expect(identifier != earlier)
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

    @Test(arguments: ["A.ARW", "B.ARW"])
    func anIdenticalArrivalKeepsTheResidentsRollChoicesWhenEitherCopyLeaves(leaving: String) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        let onward = root.appendingPathComponent("Onward")
        let library = root.appendingPathComponent("Recipes")
        defer { try? files.removeItem(at: root) }
        for folder in [source, destination, onward] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let resident = try frame("A.ARW", in: destination)
        let incoming = source.appendingPathComponent("B.ARW")
        try files.copyItem(at: resident.url, to: incoming)
        let arrived = Frame(id: 1, url: destination.appendingPathComponent(incoming.lastPathComponent), info: resident.info)
        let chosenStock = stock("destination")
        let controls = RollControls(labBalance: .warm)
        let recipe = Recipe(frame: resident, byteCount: RecipeStore.byteCount(of: resident.url),
                            stock: chosenStock, stockDigest: chosenStock.digest, roll: controls, own: FrameControls(),
                            editRevision: 10, editLineage: "destination")
        let writer = RecipeWriter()
        _ = try await writer.commit(recipe: recipe, for: resident, library: library)
        try #require(FrameFiles.move([incoming], into: destination) == [.moved(arrived.url)])

        let reader = RecipeWriter()
        let saved = try #require(try await reader.load(for: resident, library: library))
        let unsaved = try await reader.load(for: arrived, library: library)
        #expect(unsaved == nil)
        let digest = try #require(saved.raw.sha256)
        let identifier = try #require(FrameFiles.arrival(of: arrived.url, sha256: digest))
        #expect(!FrameFiles.isIncoming(saved, for: resident))
        for restored in [RestoredRoll(frames: [resident, arrived], recipes: [saved, unsaved]),
                         RestoredRoll(frames: [resident, arrived], checked: RecipeStore.checked(for: [resident, arrived], library: library))] {
            #expect(restored.stockID == chosenStock.id)
            #expect(restored.controls == controls)
            #expect(restored.overrides.isEmpty)
        }

        let departing = destination.appendingPathComponent(leaving)
        try #require(FrameFiles.move([departing], into: onward) == [.moved(onward.appendingPathComponent(leaving))])
        if departing == resident.url {
            #expect(FrameFiles.arrival(of: arrived.url, sha256: digest) == identifier)
        } else {
            #expect(!files.fileExists(atPath: destination.appendingPathComponent(".argent-arrival-\(digest)").path))
            #expect(!FrameFiles.isIncoming(saved, for: resident))
        }
    }

    @Test func identicalArrivalsKeepTheirOwnIdentifiersWhenOneLeaves() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        defer { try? files.removeItem(at: root) }
        for folder in [source, destination] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let first = try frame("A.ARW", in: source).url
        let second = source.appendingPathComponent("B.ARW")
        try files.copyItem(at: first, to: second)
        let digest = try RecipeStore.sha256(of: first)
        let original = try #require(SourceStamp.of(first))
        let arrivedFirst = destination.appendingPathComponent(first.lastPathComponent)
        let arrivedSecond = destination.appendingPathComponent(second.lastPathComponent)

        try #require(FrameFiles.move([first], into: destination) == [.moved(arrivedFirst)])
        let relocated = try #require(SourceStamp.of(arrivedFirst))
        #expect(relocated.device == original.device)
        #expect(relocated.inode == original.inode)
        let firstIdentifier = try #require(FrameFiles.arrival(of: arrivedFirst, sha256: digest))
        try #require(FrameFiles.move([second], into: destination) == [.moved(arrivedSecond)])
        let secondIdentifier = try #require(FrameFiles.arrival(of: arrivedSecond, sha256: digest))
        #expect(secondIdentifier != firstIdentifier)
        #expect(FrameFiles.arrival(of: arrivedFirst, sha256: digest) == firstIdentifier)

        try #require(FrameFiles.move([arrivedSecond], into: source) == [.moved(second)])
        #expect(FrameFiles.arrival(of: arrivedSecond, sha256: digest) == nil)
        #expect(FrameFiles.arrival(of: arrivedFirst, sha256: digest) == firstIdentifier)
    }

    @Test func aFailedMoveKeepsTheExistingArrivalRecord() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        defer { try? files.removeItem(at: root) }
        for folder in [source, destination] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let first = try frame("A.ARW", in: source).url
        let blocked = source.appendingPathComponent("B.ARW")
        try files.copyItem(at: first, to: blocked)
        let digest = try RecipeStore.sha256(of: first)
        let arrived = destination.appendingPathComponent(first.lastPathComponent)
        try #require(FrameFiles.move([first], into: destination) == [.moved(arrived)])
        let identifier = try #require(FrameFiles.arrival(of: arrived, sha256: digest))
        let record = destination.appendingPathComponent(".argent-arrival-\(digest)")
        let before = try Data(contentsOf: record)

        try files.setAttributes([.immutable: true], ofItemAtPath: blocked.path)
        let outcomes = FrameFiles.move([blocked], into: destination)
        try files.setAttributes([.immutable: false], ofItemAtPath: blocked.path)
        guard case .failed = outcomes[0] else {
            Issue.record("Expected the immutable RAW's move to fail")
            return
        }
        #expect(files.fileExists(atPath: blocked.path))
        #expect(!files.fileExists(atPath: destination.appendingPathComponent(blocked.lastPathComponent).path))
        #expect(FrameFiles.arrival(of: arrived, sha256: digest) == identifier)
        #expect((try? Data(contentsOf: record)) == before)
    }

    @Test func copyingARollRecoversItsArrivalsByName() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        let copy = root.appendingPathComponent("Copy")
        let library = root.appendingPathComponent("Recipes")
        defer { try? files.removeItem(at: root) }
        for folder in [source, destination] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let first = try frame("A.ARW", in: source)
        let second = source.appendingPathComponent("B\nCopy.ARW")
        try files.copyItem(at: first.url, to: second)
        let arrivedFirst = Frame(id: 0, url: destination.appendingPathComponent(first.url.lastPathComponent), info: first.info)
        let arrivedSecond = destination.appendingPathComponent(second.lastPathComponent)
        let digest = try RecipeStore.sha256(of: first.url)
        try #require(FrameFiles.move([first.url], into: destination) == [.moved(arrivedFirst.url)])
        let firstIdentifier = try #require(FrameFiles.arrival(of: arrivedFirst.url, sha256: digest))
        let chosenStock = stock("destination")
        let controls = RollControls(labBalance: .warm)
        let recipe = Recipe(frame: arrivedFirst, byteCount: RecipeStore.byteCount(of: arrivedFirst.url),
                            stock: chosenStock, stockDigest: chosenStock.digest, roll: controls, own: FrameControls(),
                            editRevision: 10, editLineage: "destination")
        let writer = RecipeWriter()
        _ = try await writer.commit(recipe: recipe, for: arrivedFirst, library: library)
        try #require(FrameFiles.move([second], into: destination) == [.moved(arrivedSecond)])
        let secondIdentifier = try #require(FrameFiles.arrival(of: arrivedSecond, sha256: digest))

        try files.copyItem(at: destination, to: copy)
        let copiedFirst = Frame(id: 0, url: copy.appendingPathComponent(first.url.lastPathComponent), info: first.info)
        let copiedSecond = copy.appendingPathComponent(second.lastPathComponent)
        let firstInode = try #require(SourceStamp.of(arrivedFirst.url)?.inode)
        let secondInode = try #require(SourceStamp.of(arrivedSecond)?.inode)
        for raw in [copiedFirst.url, copiedSecond] {
            let inode = try #require(SourceStamp.of(raw)?.inode)
            try #require(inode != firstInode && inode != secondInode)
        }
        #expect(FrameFiles.arrival(of: copiedFirst.url, sha256: digest) == firstIdentifier)
        #expect(FrameFiles.arrival(of: copiedSecond, sha256: digest) == secondIdentifier)
        let restored = RestoredRoll(frames: [copiedFirst], checked: RecipeStore.checked(for: [copiedFirst], library: library))
        #expect(restored.controls == controls)
        #expect(restored.overrides.isEmpty)
    }

    /// A roll copied to another disk keeps its files' names and gets inodes of that volume's own, which can be the
    /// numbers the record holds for other files: there the name tells which arrival a raw is.
    @Test func anInodeRecordedOnAnotherVolumeDoesNotChooseTheArrival() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        defer { try? files.removeItem(at: root) }
        for folder in [source, destination] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let first = try frame("A.ARW", in: source).url
        let second = source.appendingPathComponent("B.ARW")
        try files.copyItem(at: first, to: second)
        let arrivedFirst = destination.appendingPathComponent("A.ARW"), arrivedSecond = destination.appendingPathComponent("B.ARW")
        let digest = try RecipeStore.sha256(of: first)
        try #require(FrameFiles.move([first], into: destination) == [.moved(arrivedFirst)])
        try #require(FrameFiles.move([second], into: destination) == [.moved(arrivedSecond)])
        let firstIdentifier = try #require(FrameFiles.arrival(of: arrivedFirst, sha256: digest))
        let secondIdentifier = try #require(FrameFiles.arrival(of: arrivedSecond, sha256: digest))
        try #require(firstIdentifier != secondIdentifier)

        // The record as another volume wrote it, where each file's number was the other's here.
        let record = destination.appendingPathComponent(".argent-arrival-\(digest)")
        var entries = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [[String: Any]])
        try #require(entries.count == 2)
        let inodes = try [arrivedFirst, arrivedSecond].map { try #require(SourceStamp.of($0)?.inode) }
        for index in entries.indices {
            let name = try #require(entries[index]["name"] as? String)
            entries[index]["inode"] = name == "A.ARW" ? inodes[1] : inodes[0]
            entries[index]["volume"] = "another-volume"
        }
        try JSONSerialization.data(withJSONObject: entries).write(to: record, options: .atomic)

        #expect(FrameFiles.arrival(of: arrivedFirst, sha256: digest) == firstIdentifier)
        #expect(FrameFiles.arrival(of: arrivedSecond, sha256: digest) == secondIdentifier)
        // Without a digest every record of the roll is searched, and the same holds.
        #expect(FrameFiles.arrival(of: arrivedFirst, sha256: nil) == firstIdentifier)
        #expect(FrameFiles.arrival(of: arrivedSecond, sha256: nil) == secondIdentifier)

        // Leaving takes the entry of the file that left, not the one whose number it has.
        let onward = root.appendingPathComponent("Onward")
        try files.createDirectory(at: onward, withIntermediateDirectories: true)
        try #require(FrameFiles.move([arrivedFirst], into: onward) == [.moved(onward.appendingPathComponent("A.ARW"))])
        #expect(FrameFiles.arrival(of: arrivedSecond, sha256: digest) == secondIdentifier)
        let left = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [[String: Any]])
        #expect(left.map { $0["name"] as? String } == ["B.ARW"])
    }

    /// Two arrivals with the same bytes trade names in Finder: each is still found by its inode, and the one that
    /// leaves takes its own entry, not the one under the name it has now.
    @Test func arrivalsThatTradedNamesKeepTheirOwnEntries() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("argent-move-\(UUID().uuidString)")
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        let onward = root.appendingPathComponent("Onward")
        defer { try? files.removeItem(at: root) }
        for folder in [source, destination, onward] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let first = try frame("A.ARW", in: source).url
        let second = source.appendingPathComponent("B.ARW")
        try files.copyItem(at: first, to: second)
        let nameA = destination.appendingPathComponent("A.ARW"), nameB = destination.appendingPathComponent("B.ARW")
        let digest = try RecipeStore.sha256(of: first)
        try #require(FrameFiles.move([first], into: destination) == [.moved(nameA)])
        try #require(FrameFiles.move([second], into: destination) == [.moved(nameB)])
        let firstIdentifier = try #require(FrameFiles.arrival(of: nameA, sha256: digest))
        let secondIdentifier = try #require(FrameFiles.arrival(of: nameB, sha256: digest))
        try #require(firstIdentifier != secondIdentifier)

        let aside = destination.appendingPathComponent("aside.ARW")
        try files.moveItem(at: nameA, to: aside)
        try files.moveItem(at: nameB, to: nameA)
        try files.moveItem(at: aside, to: nameB)
        // The first arrival is now B.ARW and the second A.ARW.
        #expect(FrameFiles.arrival(of: nameB, sha256: digest) == firstIdentifier)
        #expect(FrameFiles.arrival(of: nameA, sha256: digest) == secondIdentifier)
        #expect(FrameFiles.arrival(of: nameB, sha256: nil) == firstIdentifier)

        try #require(FrameFiles.move([nameB], into: onward) == [.moved(onward.appendingPathComponent("B.ARW"))])
        #expect(FrameFiles.arrival(of: nameA, sha256: digest) == secondIdentifier)
        let record = destination.appendingPathComponent(".argent-arrival-\(digest)")
        let left = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [[String: Any]])
        #expect(left.map { $0["identifier"] as? String } == [secondIdentifier])
    }

    /// The rule itself, where a test cannot make the volume: a share named by its address, a volume with no name,
    /// and another volume.
    @Test func anInodeDecidesFirstOnlyOnAVolumeKnownToBeItsOwn() {
        func entries(on volume: String?) -> [FrameFiles.Arrival] {
            [("first", 1, "A.ARW"), ("second", 2, "B.ARW")].map {
                FrameFiles.Arrival(identifier: $0.0, inode: $0.1, volume: volume, name: $0.2, arrivedAt: Date(timeIntervalSince1970: 1000))
            }
        }
        func arrival(_ entries: [FrameFiles.Arrival], inode: UInt64, volume: String?, name: String) -> String? {
            FrameFiles.matchingArrival(in: entries, inode: inode, volume: volume, name: name)?.identifier
        }
        let share = "smb://server.local/Shared", alias = "smb://10.0.0.2/Shared"

        // Recorded on this share, and the two have since traded names: the inode tells.
        #expect(arrival(entries(on: share), inode: 1, volume: share, name: "B.ARW") == "first")
        #expect(arrival(entries(on: share), inode: 2, volume: share, name: "A.ARW") == "second")

        // A volume with no name cannot be told from the one a roll was copied from, where a copy that kept its name can
        // have the number another entry holds: the name tells.
        #expect(arrival(entries(on: nil), inode: 2, volume: nil, name: "A.ARW") == "first")
        #expect(arrival(entries(on: nil), inode: 1, volume: nil, name: "B.ARW") == "second")
        // Renamed there, it is still found by its inode.
        #expect(arrival(entries(on: nil), inode: 1, volume: nil, name: "C.ARW") == "first")

        // Recorded on another volume, whose numbers mean nothing here: the name tells.
        for volume in [share, nil] as [String?] {
            #expect(arrival(entries(on: "another-volume"), inode: 2, volume: volume, name: "A.ARW") == "first")
            #expect(arrival(entries(on: "another-volume"), inode: 1, volume: volume, name: "B.ARW") == "second")
        }
        // The same share mounted under another address is another volume by name: a raw that kept its name is found by
        // it, and one renamed by its inode.
        #expect(arrival(entries(on: share), inode: 1, volume: alias, name: "A.ARW") == "first")
        #expect(arrival(entries(on: share), inode: 1, volume: alias, name: "C.ARW") == "first")

        // A raw with neither is no arrival.
        for volume in [share, alias, nil] as [String?] {
            #expect(arrival(entries(on: share), inode: 3, volume: volume, name: "C.ARW") == nil)
        }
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

    @Test(arguments: [false, true], [false, true])
    func aFirstRecipeRecordsItsArrival(digestKnown: Bool, rename: Bool) async throws {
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
            try #require(FrameFiles.move([incoming.url], into: destination) == [.moved(target)])
            try files.removeItem(at: target)
            try Data("A different exposure".utf8).write(to: incoming.url)
        }
        try #require(FrameFiles.move([incoming.url], into: destination) == [.moved(target)])
        let url = rename ? destination.appendingPathComponent("Renamed.ARW") : target
        if rename { try files.moveItem(at: target, to: url) }
        if digestKnown { try await cacheDigest(of: url) }
        else { try #require(SourceDigests.shared.known(url) == nil) }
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
        #expect(!FrameFiles.isIncoming(loaded, for: moved))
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
