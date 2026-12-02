import AppKit
import ArgentCore
@testable import ArgentRoll
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Testing
@testable import ArgentApp

@MainActor @Suite(.serialized) struct NativeMaterialReplayTests {
    struct Config: Decodable {
        var roll: String
        var stockRolls: [String: String]
        var stocks: String
        var output: String
        var endpoints: [String]
        var frameCount: Int
        var legacy: String?
        var negatives: [Negative]

        struct Negative: Decodable {
            var id: String
            var roll: String
            var endpoints: [String]
            var reason: String
            var explicitBlocked: Bool
        }
    }

    struct Raster: Codable {
        var arm: String
        var stock: String
        var frame: String
        var path: String
        var sha256: String
        var width: Int
        var height: Int
        var decision: String
        var baseline: PrintAim
        var effective: PrintAim
        var recipe: Recipe.Develop
        var rawSHA256: String
        var recipeVersion: Int
    }

    private func model(_ stores: URL, stocks: URL) -> RollModel {
        RollModel(bookmarks: BookmarkStore(file: stores.appendingPathComponent("Bookmarks.json"), securityScoped: false),
                  stocksDirectory: stocks, decisions: AutoDecisionStore(library: stores),
                  flagStore: FlagStore(library: stores), recipeLibrary: stores,
                  previewCache: stores.appendingPathComponent("Previews"), digestsFile: nil,
                  presetStore: PresetStore(folder: stores.appendingPathComponent("Presets")))
    }

    private func write<T: Encodable>(_ data: T, _ url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(data).write(to: url)
    }

    private func use(_ id: String, in model: RollModel) throws {
        let index = try #require(model.films?.stocks.firstIndex { $0.id == id })
        model.stockIndex = index
    }

    private func targets(_ names: [String], in model: RollModel) throws -> [Frame] {
        let frames = (model.roll?.frames ?? []).filter { names.contains($0.name) }
        #expect(frames.map(\.name) == names)
        return frames
    }

    private func render(_ arm: String, stock: String, model: RollModel, frames: [Frame], into out: URL, size: OutputSettings.Size = .full) async throws -> [Raster] {
        let destination = out.appendingPathComponent(stock).appendingPathComponent(arm)
        model.developFolder = DevelopFolder(base: destination, usesSubfolder: false, rollName: model.developRollName)
        model.output = OutputSettings(format: .tiff16, size: size, space: .sRGB, grain: .natural)
        var shipped: [RollDeveloper.Job] = []
        model.observeDevelopJobs = { shipped = $0 }
        defer { model.observeDevelopJobs = nil }
        if frames.count == model.roll?.frames.count {
            #expect(model.selected.isEmpty)
            model.develop()
        } else {
            model.develop(frames: frames.map(\.url))
        }
        try await #require(model.developTask).value
        #expect(shipped.count == frames.count)
        let decision = try #require(model.autoDecision)
        var rasters: [Raster] = []
        for (frame, job) in zip(frames, shipped) {
            let saved = try #require(model.manualRecipes[frame.url])
            let receipt = try #require(saved.develops.last)
            let file = URL(fileURLWithPath: receipt.file)
            #expect(file.deletingLastPathComponent().standardizedFileURL.path == destination.standardizedFileURL.path)
            #expect(job.recipe.render == receipt.render)
            #expect(receipt.render.settings == model.settings(for: frame, stock: model.stockIndex))
            #expect(receipt.autoRevision == decision.revision)
            #expect(receipt.decode?.decoderVersion == "9")
            let image = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
            let props = try #require(CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any])
            #expect(props[kCGImagePropertyDepth as String] as? Int == 16)
            let baseline = try #require(decision.aims[frame.url])
            rasters.append(Raster(arm: arm, stock: stock, frame: frame.name, path: file.path,
                sha256: try RecipeStore.sha256(of: file), width: receipt.width, height: receipt.height,
                decision: decision.revision, baseline: baseline, effective: model.printAim(for: frame),
                recipe: receipt, rawSHA256: try #require(saved.raw.sha256), recipeVersion: saved.version))
            let encoded = try saved.encoded()
            let roundTrip = try Recipe.decodeStrict(encoded)
            #expect(roundTrip.render.settings == saved.render.settings)
            #expect(roundTrip.develops.last?.render.settings == receipt.render.settings)
            try encoded.write(to: destination.appendingPathComponent(frame.name + ".recipe.json"))
        }
        return rasters
    }

    private func preview(_ frames: [Frame], model: RollModel, directory: URL) async throws {
        let films = try #require(model.films)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for frame in frames {
            let pixels = 1080
            let settings = model.settings(for: frame, stock: model.stockIndex)
            _ = try #require(await films.frameFilm(frame, stock: model.stockIndex, settings: settings, space: .sRGB, pixels: pixels))
            #expect(await films.refineFrame(frame, lens: settings.lens, pixels: pixels))
            let refined = try #require(await films.frameFilm(frame, stock: model.stockIndex,
                settings: settings, space: .sRGB, pixels: pixels))
            let refinedURL = directory.appendingPathComponent(frame.name + "-refined.png")
            let refinedDestination = try #require(CGImageDestinationCreateWithURL(refinedURL as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(refinedDestination, refined, nil)
            #expect(CGImageDestinationFinalize(refinedDestination))
        }
    }

    @Test func fullContext() async throws {
        guard let path = ProcessInfo.processInfo.environment["ARGENT_NATIVE_MATERIAL_REPLAY"] else { return }
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let stocks = URL(fileURLWithPath: config.stocks, isDirectory: true)
        let out = URL(fileURLWithPath: config.output, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let stockIDs = ["kodak-portra-400", "kodak-ektar-100"]
        for stockID in stockIDs {
            let roll = URL(fileURLWithPath: try #require(config.stockRolls[stockID]), isDirectory: true)
            let stores = roll.deletingLastPathComponent().appendingPathComponent("Library")
            let report = out.appendingPathComponent(stockID)
            try FileManager.default.createDirectory(at: report, withIntermediateDirectories: true)
            var rasters: [Raster] = []
            let current = model(stores, stocks: stocks)
            await current.open(roll)
            try use(stockID, in: current)
            current.selection = nil
            current.controls = RollControls()
            let original = try #require(await current.settledDecision())
            let all = try #require(current.roll?.frames)
            #expect(all.count == config.frameCount && original.aims.count == all.count)
            let settleStart = ContinuousClock.now
            current.controls.labBalance = .autoMaterialPrint
            let decision = try #require(await current.settledDecision())
            let settleTime = settleStart.duration(to: .now)
            print("MATERIAL settle \(stockID) \(settleTime)")
            #expect(decision.aims.count == config.frameCount)
            #expect(original.failed.isEmpty && decision.failed.isEmpty)
            try write(try #require(current.sceneColorAudit), report.appendingPathComponent("links.json"))
            try write(decision.record, report.appendingPathComponent("decision.json"))
            let changed = all.filter { original.aims[$0.url] != decision.aims[$0.url] }
            let renderable = all.filter { changed.contains($0) || config.endpoints.contains($0.name) }
            let corrected = all.filter { decision.aims[$0.url]?.commonPrint?.material != nil }
            #expect(changed.count == 2 && corrected == changed)
            print("MATERIAL residual targets \(corrected.map(\.name))")
            for frame in all {
                var aim = decision.aims[frame.url]
                aim?.commonPrint = nil
                #expect(aim == original.aims[frame.url])
            }
            print("MATERIAL \(stockID) full context \(all.count) measured, common targets \(changed.map(\.name))")
            if ProcessInfo.processInfo.environment["ARGENT_MATERIAL_AUDIT_ONLY"] != nil { continue }
            try await preview(renderable, model: current, directory: report.appendingPathComponent("preview"))
            rasters += try await render("full", stock: stockID, model: current, frames: all, into: out)
            for raster in rasters where !renderable.contains(where: { $0.name == raster.frame }) {
                try FileManager.default.removeItem(atPath: raster.path)
            }
            let selected = try targets([try #require(config.endpoints.last)], in: current)
            rasters += try await render("1080", stock: stockID, model: current, frames: selected, into: out, size: .instagramFeed)
            try await current.flushManualSaves()
            await current.decisionSave?.value

            let reopened = model(stores, stocks: stocks)
            await reopened.open(roll)
            let restored = try #require(await reopened.settledDecision())
            #expect(restored.aims == decision.aims && restored.revision == decision.revision)
            #expect(reopened.controls.labBalance == .autoMaterialPrint)
            #expect(reopened.sceneColorAudit == nil)
            try await preview(selected, model: reopened, directory: report.appendingPathComponent("preview-reopened"))
            for frame in selected {
                let name = frame.name + "-refined.png"
                for arm in ["preview-reopened"] {
                    #expect(try RecipeStore.sha256(of: report.appendingPathComponent(arm).appendingPathComponent(name))
                         == RecipeStore.sha256(of: report.appendingPathComponent("preview").appendingPathComponent(name)))
                }
            }
            let repeated = try await render("reopened", stock: stockID, model: reopened, frames: selected, into: out)
            #expect(repeated.map(\.sha256) == rasters.filter { $0.arm == "full" && selected.map(\.name).contains($0.frame) }.map(\.sha256))
            rasters += repeated
            for raster in repeated { try FileManager.default.removeItem(atPath: raster.path) }
            let before = rasters.first { $0.arm == "1080" }!
            let repeatSmall = try await render("1080-reopened", stock: stockID, model: reopened, frames: selected,
                                               into: out, size: .instagramFeed)
            #expect(repeatSmall.first?.sha256 == before.sha256)
            rasters += repeatSmall
            try write(rasters, report.appendingPathComponent("rasters.json"))
            let frame = try #require(selected.first)
            await reopened.prepareManualAdjustments(for: frame)
            let aim = reopened.printAim(for: frame)
            let settings = reopened.settings(for: frame, stock: reopened.stockIndex)
            let field = try #require(settings.materialPrint)
            reopened.recordVisibleAutomatic(for: frame, stock: reopened.stockIndex, aim: aim, settings: settings)
            #expect(reopened.setManualAdjustments(try ManualAdjustments(exposureEV: 0.15), for: frame))
            let manual = try #require(reopened.manualEdits[frame.url])
            #expect(manual.baseline.baseRender.materialPrint == field)
            #expect(reopened.settings(for: frame, stock: reopened.stockIndex).materialPrint == field)
            #expect(reopened.sceneColorLocks.contains(frame.url))
            try await reopened.flushManualSaves()
            let pinned = model(stores, stocks: stocks)
            await pinned.open(roll)
            if let restoration = pinned.manualRestoreTask { await restoration.value }
            #expect(pinned.manualEdits[frame.url] == manual)
            #expect(pinned.settings(for: frame, stock: pinned.stockIndex).materialPrint == field)
            let changedManual = try await render("manual-pin", stock: stockID, model: pinned, frames: selected,
                                                into: out, size: .instagramFeed)
            #expect(changedManual.first?.sha256 != before.sha256)
            #expect(changedManual.first?.recipe.render.materialPrint == field)
            try write(changedManual, report.appendingPathComponent("manual-pin.json"))
        }
        if ProcessInfo.processInfo.environment["ARGENT_MATERIAL_AUDIT_ONLY"] != nil { return }
        if let legacy = config.legacy {
            let roll = URL(fileURLWithPath: legacy, isDirectory: true)
            let stores = roll.deletingLastPathComponent().appendingPathComponent("Library")
            let old = model(stores, stocks: stocks)
            await old.open(roll)
            let original = try #require(await old.settledDecision())
            let frames = try #require(old.roll?.frames)
            #expect(frames.count == config.frameCount)
            #expect(old.controls.labBalance == .autoCommonPrint)
            #expect(original.record.method == .commonPrint)
            #expect(old.manualRecipes.count == frames.count)
            #expect(old.manualRecipes.values.allSatisfy { (18...19).contains($0.version) })
            #expect(original.aims.values.allSatisfy { $0.commonPrint?.material == nil })
            old.controls.labBalance = .autoMaterialPrint
            let upgraded = try #require(await old.settledDecision())
            let changes = frames.filter { upgraded.aims[$0.url]?.commonPrint?.material != nil }
            #expect(changes.count == 2)
            try write(upgraded.record, out.appendingPathComponent("legacy-decision.json"))
            print("MATERIAL legacy \(frames.count) frames, migrated \(changes.map(\.name))")
        }
        for control in config.negatives {
            for stockID in stockIDs {
                let roll = URL(fileURLWithPath: control.roll, isDirectory: true)
                let stores = roll.deletingLastPathComponent().appendingPathComponent("Library-" + stockID)
                let current = model(stores, stocks: stocks)
                await current.open(roll)
                try use(stockID, in: current)
                current.selection = nil
                current.controls = RollControls()
                let ordinary = try #require(await current.settledDecision())
                current.controls.labBalance = .autoMaterialPrint
                let decision = try #require(await current.settledDecision())
                let selected = try targets(control.endpoints, in: current)
                #expect(selected.allSatisfy { ordinary.aims[$0.url] == decision.aims[$0.url] })
                let directory = out.appendingPathComponent(control.id)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try write(try #require(current.sceneColorAudit), directory.appendingPathComponent(stockID + "-links.json"))
                let rasters = try await render("common", stock: stockID, model: current, frames: selected, into: directory)
                try write(rasters, directory.appendingPathComponent(stockID + "-rasters.json"))
                for raster in rasters {
                    try FileManager.default.removeItem(atPath: raster.path)
                }
                try await current.flushManualSaves()
                await current.decisionSave?.value
                print("CONTROL \(control.id) \(stockID) \(selected.map(\.name))")
            }
        }
    }
}
