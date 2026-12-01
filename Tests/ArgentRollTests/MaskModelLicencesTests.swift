import Foundation
import Testing
@testable import ArgentRoll

struct MaskModelLicencesTests {
    @Test func theCheckedInListPinsTheReadingOrderAndExclusions() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let list = try String(contentsOf: root.appendingPathComponent("scripts/models/mask-licences.txt"), encoding: .utf8)
        let names = MaskModelLicences.filenames(in: list)
        #expect(names == [
            "NOTICE.txt",
            "DINOv3-LICENSE.md",
            "S3OD-LICENSE-MIT.txt",
            "EoMT-LICENSE-MIT.txt",
            "ViTMatte-LICENSE-MIT.txt",
            "DA3-LICENSE",
            "ADE20K-terms.txt",
            "FLUX1-Krea-dev-LICENSE.md",
            "S3OD-sod-model-card.md",
            "ViTMatte-S-Composition1k-model-card.md",
        ])
        #expect(!names.contains("README.md"))
        #expect(!names.contains { $0.localizedCaseInsensitiveContains("objectclear") })
    }

    /// Remove's model's texts: its notice first, then the licences its notice names, each the text its source published.
    @Test func removesListPinsTheReadingOrderAndTheTextsAreTheirSources() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let list = try String(contentsOf: root.appendingPathComponent("scripts/models/remove-licences.txt"), encoding: .utf8)
        let names = MaskModelLicences.filenames(in: list)
        #expect(names == [
            "Remove-NOTICE.txt",
            "ObjectClear-LICENSE-S-Lab-1.0.txt",
            "SDXL-LICENSE.md",
            "CLIP-LICENSE-MIT.txt",
            "SDXL-inpainting-0.1-model-card.md",
        ])
        #expect(!names.contains("README.md") && !names.contains("NOTICE.txt"))
        let licences = root.appendingPathComponent("scripts/models/licences", isDirectory: true)
        // ObjectClear's LICENSE at c052d91, SDXL 1.0 base's LICENSE.md at 46216598, CLIP's LICENSE at d05afc43, and SD-XL
        // Inpainting 0.1's card at 115134f3: a text changed here is no longer the one its licence asks to go with every copy.
        let pinned = [
            "ObjectClear-LICENSE-S-Lab-1.0.txt": "73c84d2c2ebcdde03cb7fc853aaec0d4b3b280ee8b47f98a3d6c1931430d5aae",
            "SDXL-LICENSE.md": "19b6998b569b53ac1fc2158a8a3202c8699a9a4605b47075715d9c96be7fb6d0",
            "CLIP-LICENSE-MIT.txt": "987e63b32f6c89ff5160e429458a872ff048e6860b590a3912e938f9da8f14db",
            "SDXL-inpainting-0.1-model-card.md": "80f91748ac64a5f0a72d7b133fc6a2ff5291a35464ea341960b8c23ea59affa4",
        ]
        for name in names {
            let file = licences.appendingPathComponent(name)
            #expect(FileManager.default.fileExists(atPath: file.path), "\(name)")
            if let digest = pinned[name] { #expect(try MaskModelPack.sha256(of: file) == digest, "\(name)") }
        }
    }

    /// The Open RAIL++-M licence asks that its use restrictions be a condition of any distribution: the notice the user agrees to
    /// gives every one of Attachment A's in the licence's own words.
    @Test func removesNoticeGivesEveryUseRestrictionOfTheSDXLLicence() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let licences = root.appendingPathComponent("scripts/models/licences", isDirectory: true)
        let licence = try String(contentsOf: licences.appendingPathComponent("SDXL-LICENSE.md"), encoding: .utf8)
        let notice = try String(contentsOf: licences.appendingPathComponent("Remove-NOTICE.txt"), encoding: .utf8)
        func plain(_ text: String) -> String {
            text.replacingOccurrences(of: "’", with: "'").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let attachment = try #require(licence.range(of: "Attachment A\nUse Restrictions\n"))
        let restrictions = licence[attachment.upperBound...].split(whereSeparator: \.isNewline).dropFirst().map { plain(String($0)) }.filter { !$0.isEmpty }
        #expect(restrictions.count == 11)
        let said = plain(notice.replacingOccurrences(of: "\n    - ", with: " "))
        for restriction in restrictions {
            #expect(said.contains(restriction), "the notice lacks: \(restriction)")
        }
        // Each licence's own copyright line is kept, however the notice's lines are broken.
        let whole = plain(notice)
        #expect(whole.contains("non-commercial use only") && whole.contains("Copyright 2025 S-Lab") && whole.contains("Copyright (c) 2023 Stability AI")
                && whole.contains("Copyright (c) 2021 OpenAI"))
        // And the notice says the files were changed, which the Open RAIL++-M licence asks of a modified model.
        #expect(whole.contains("These files are not the published ones") && whole.contains("Argent trained and fine-tuned nothing"))
    }

    @Test func removesTextsAreReadFromTheirOwnListAndFolder() throws {
        let resources = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: resources) }
        let masks = resources.appendingPathComponent("Model Licences"), remove = resources.appendingPathComponent(MaskModelLicences.removeFolder)
        try FileManager.default.createDirectory(at: masks, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remove, withIntermediateDirectories: true)
        try "NOTICE.txt\n".write(to: resources.appendingPathComponent("mask-licences.txt"), atomically: true, encoding: .utf8)
        try "masks".write(to: masks.appendingPathComponent("NOTICE.txt"), atomically: true, encoding: .utf8)
        #expect(MaskModelLicences.removeTexts(in: resources).isEmpty)
        try "Remove-NOTICE.txt\nSDXL-LICENSE.md\n".write(to: resources.appendingPathComponent(MaskModelLicences.removeList), atomically: true, encoding: .utf8)
        try "remove".write(to: remove.appendingPathComponent("Remove-NOTICE.txt"), atomically: true, encoding: .utf8)
        try "sdxl".write(to: remove.appendingPathComponent("SDXL-LICENSE.md"), atomically: true, encoding: .utf8)
        #expect(MaskModelLicences.removeTexts(in: resources).map(\.name) == ["Remove-NOTICE.txt", "SDXL-LICENSE.md"])
        #expect(MaskModelLicences.removeTexts(in: resources).map(\.text) == ["remove", "sdxl"])
        #expect(MaskModelLicences.texts(in: resources).map(\.text) == ["masks"])
    }

    @Test func emptyListsHaveNoNames() {
        #expect(MaskModelLicences.filenames(in: "").isEmpty)
        #expect(MaskModelLicences.filenames(in: "\n\n").isEmpty)
    }

    @Test func textsKeepListOrderAndSkipMissingOrUnreadableFiles() throws {
        let resources = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = resources.appendingPathComponent("Model Licences")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: resources) }
        #expect(MaskModelLicences.texts(in: resources).isEmpty)
        let list = resources.appendingPathComponent("mask-licences.txt")
        try "second.txt\nmissing.txt\nbad.txt\nfirst.txt\n".write(to: list, atomically: true, encoding: .utf8)
        try "second".write(to: folder.appendingPathComponent("second.txt"), atomically: true, encoding: .utf8)
        try "first".write(to: folder.appendingPathComponent("first.txt"), atomically: true, encoding: .utf8)
        try Data([0xff]).write(to: folder.appendingPathComponent("bad.txt"))
        let texts = MaskModelLicences.texts(in: resources)
        #expect(texts.map(\.name) == ["second.txt", "first.txt"])
        #expect(texts.map(\.text) == ["second", "first"])
        try "".write(to: list, atomically: true, encoding: .utf8)
        #expect(MaskModelLicences.texts(in: resources).isEmpty)
        try Data([0xff]).write(to: list)
        #expect(MaskModelLicences.texts(in: resources).isEmpty)
    }
}
