import ArgentRoll
import Foundation
import Testing
@testable import ArgentApp
@testable import ArgentCore

@MainActor @Suite(.serialized) struct RollModelPresetTests {
    private func withRoll(_ work: (RollModel, [Frame]) async throws -> Void) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("other", in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            model.stockIndex = try #require(model.films?.stocks.firstIndex { $0.id == "toy" })
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            try await work(model, frames)
            try await model.flushManualSaves()
        }
    }

    @Test func reopeningTheShelfRefreshesPresetsAndDismissalDropsPendingResults() async throws {
        try await withRoll { model, frames in
            let preset = model.makePreset(from: frames[0], name: "Saved film", includedParts: [.stock])
            try model.presetStore.save(preset)
            await model.refreshShelfPresets()
            #expect(model.lookPresets.map(\.id) == [preset.id])

            try model.presetStore.delete(id: preset.id)
            let dismissed = Task { await model.refreshShelfPresets() }
            dismissed.cancel()
            await dismissed.value
            #expect(model.lookPresets.map(\.id) == [preset.id])
            await model.refreshShelfPresets()
            #expect(model.lookPresets.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func reopeningDuringAReadSharesTheScanAndKeepsInterveningEdits(saveDuringRead: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model()
            let original = UserPreset(name: "Original", includedParts: [.stock], baseStockID: "toy")
            let saved = UserPreset(name: "Saved", includedParts: [.stock], baseStockID: "toy")
            try await confirmation("One directory scan") { scanned in
                let release = AsyncStream.makeStream(of: Void.self)
                defer { release.continuation.finish() }
                let read: @Sendable (PresetStore) async throws -> [UserPreset] = { _ in
                    scanned()
                    for await _ in release.stream {}
                    return [original]
                }
                let dismissed = Task.immediate { await model.refreshShelfPresets(load: read) }
                dismissed.cancel()
                if saveDuringRead {
                    try model.presetStore.save(original)
                    try model.presetStore.save(saved)
                    model.reloadLookPresets()
                }
                let reopened = Task.immediate { await model.refreshShelfPresets(load: read) }
                release.continuation.finish()
                await dismissed.value
                await reopened.value
                #expect(model.lookPresets.map(\.id) == (saveDuringRead ? [original.id, saved.id] : [original.id]))
            }
        }
    }

    @Test(arguments: [false, true])
    func reopeningDuringAnExternalEditSharesOneFreshListing(deleting: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model()
            let preset = UserPreset(name: "Outside the app", includedParts: [.stock], baseStockID: "toy")
            let external = PresetStore(folder: model.presetStore.folder)
            if deleting {
                try external.save(preset)
                model.reloadLookPresets()
            }
            try await confirmation("Initial scan and one shared retry", expectedCount: 2) { scanned in
                let listed = AsyncStream.makeStream(of: Void.self)
                let release = AsyncStream.makeStream(of: Void.self)
                defer { release.continuation.finish() }
                let read: @Sendable (PresetStore) async throws -> [UserPreset] = { store in
                    scanned()
                    let result = Result { try store.loadAll().presets }
                    listed.continuation.finish()
                    for await _ in release.stream {}
                    return try result.get()
                }
                let dismissed = Task.immediate { await model.refreshShelfPresets(load: read) }
                for await _ in listed.stream {}
                dismissed.cancel()
                if deleting { try external.delete(id: preset.id) }
                else { try external.save(preset) }
                let reopened = Task.immediate { await model.refreshShelfPresets(load: read) }
                let joined = Task.immediate { await model.refreshShelfPresets(load: read) }
                release.continuation.finish()
                await dismissed.value
                await reopened.value
                await joined.value
                #expect(model.lookPresets.map(\.id) == (deleting ? [] : [preset.id]))
            }
        }
    }

    @Test func replacingTheRollDismissesItsPresetLibrary() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            model.showPresetLibrary(for: [frames[0]])
            try #require(model.presetPresentation?.id == "library")

            let other = fixture.folder.appendingPathComponent("Other Roll")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let raw = other.resolvingSymlinksInPath().appendingPathComponent(frames[0].url.lastPathComponent)
            try FileManager.default.copyItem(at: frames[0].url, to: raw)
            gate.release(raw)
            await model.open(other)
            if let restoration = model.manualRestoreTask { await restoration.value }

            #expect(model.roll?.frames.map(\.url.canonicalPath) == [raw.canonicalPath])
            #expect(model.presetPresentation == nil)
        }
    }

    @Test func lookPresetsCommandUsesTheDevelopGridSelection() async throws {
        try await withRoll { model, frames in
            model.showWorkspacePage(.develop)
            model.select(frames[1])
            model.select(frames[3], .toggle)
            let state = model.menuState
            try #require(state.page == .develop && state.actsOnFrames)
            try #require(model.selectedFrames.map(\.url) == [frames[1].url, frames[3].url])

            model.showPresetLibrary(for: model.presetTargetFrames)

            let presentation = try #require(model.presetPresentation)
            guard case .library(let selected, _, _) = presentation else {
                Issue.record("Expected the preset library")
                return
            }
            #expect(selected.map(\.url) == [frames[1].url, frames[3].url])
        }
    }

    @Test func capturesEffectiveFilmSettingsAndAppliesStockSeparatelyFromFilmSettings() async throws {
        try await withRoll { model, frames in
            let source = frames[0], target = frames[1]
            let index = try #require(model.films?.stocks.firstIndex { $0.id == "other" })
            model.setStock(index, for: source)
            model.controls.ratedAt = .oneStopOver
            model.setLabBalance(.warm, for: source)
            model.setHalation(45, for: source)
            model.setLabBalance(.cool, for: target)
            let stock = model.makePreset(from: source, name: "Stock only", includedParts: [.stock])
            let film = model.makePreset(from: source, name: "Film only", includedParts: [.filmControls])
            #expect(stock.baseStockID == "other" && stock.halation == nil)
            #expect(film.baseStockID == nil && film.ratedAt == .oneStopOver && film.labBalance == .warm && film.halation == 45)
            let first = try #require(await model.applyPreset(film, to: target)?.value)
            #expect(first.pasted == [target.url] && model.frameControls(target).stock == nil)
            #expect(model.frameControls(target).labBalance == .warm && model.halation(for: target) == 45)
            let second = try #require(await model.applyPreset(stock, to: target)?.value)
            #expect(second.pasted == [target.url] && model.frameControls(target).stock == "other")
            #expect(model.frameControls(target).labBalance == .warm && model.halation(for: target) == 45)

            let missing = UserPreset(name: "Missing", includedParts: [.stock], baseStockID: "user-missing")
            #expect(model.applyPreset(missing, to: target) == nil)
            #expect(model.frameControls(target).stock == "other")
        }
    }

    @Test func appliesAWholeRollWithEachFramesOwnAutoPinAndOneUndoStep() async throws {
        try await withRoll { model, frames in
            let source = frames[0]
            let lens = try LensSettings.default.setting(.distortion, to: 80)
            await model.prepareManualAdjustments(for: source)
            model.recordVisibleAutomatic(for: source, stock: model.stockIndex(for: source), aim: model.printAim(for: source),
                                         settings: model.settings(for: source, stock: model.stockIndex(for: source)))
            model.setManualAdjustments(try ManualAdjustments(exposureEV: 0.5, presence: Presence([.clarity: 15]), lens: lens), for: source)
            let before = frames.map(model.pasteUndoState(for:))
            let undo = UndoManager()
            undo.groupsByEvent = false
            model.manualUndoManager = undo
            let preset = UserPreset(name: "Soft", includedParts: [.light], adjustments: try ManualAdjustments(contrast: -20))
            let report = try #require(await model.applyPresetToRoll(preset)?.value)
            #expect(report.pasted == frames.map(\.url) && report.isUndoable)
            for frame in frames {
                let edit = try #require(model.manualEdits[frame.url])
                #expect(edit.baseline.origin == .auto && edit.baseline.aim == model.printAim(for: frame))
                #expect(edit.baseline.sourceSHA256 == model.manualReadySources[frame.url]?.sha256)
                #expect(edit.adjustments.contrast == -20 && edit.adjustments.exposureEV == 0)
            }
            #expect(model.manualAdjustments(for: source).presence.clarity == 15)
            #expect(model.manualAdjustments(for: source).lens == lens && model.adjustmentsClipboard == nil)
            undo.undo()
            #expect(frames.map(model.pasteUndoState(for:)) == before && !undo.canUndo)
        }
    }

    private func highlightFixture(in stocks: URL) throws -> (SequenceDescriptor, ExposureAnalysis) {
        var printLUT = LUT3D.identity(size: 17)
        printLUT.values = printLUT.values.map { 0.04 + 0.92 * min(max(($0 - 0.375) / 0.5, 0), 1) }
        for (id, lut) in [("toy", LUT3D.identity(size: 2)), ("compressed", printLUT)] {
            let stock = Stock(id: id, displayName: id, status: "synthetic", boxSpeed: 400,
                              densityRange: 1.5, exposurePerUnit: SIMD3(repeating: 0.35),
                              negative: LUT3D.identity(size: 2), print: lut)
            try stock.write(to: stocks.appendingPathComponent(id))
        }
        let side = 128
        let light = (0..<(side * side)).map { pixel in
            let x = pixel % side
            let stops: Float = (x / 2) % 2 == 0 ? 3.5 : 4
            return SIMD3(repeating: 0.18 * exp2(stops + (x % 2 == 0 ? -0.08 : 0.08)))
        }
        let descriptor = SequenceDescriptor(grid: ExposureAnalyzer.Grid(width: side, height: side, step: 1,
            frameWidth: side, frameHeight: side, light: light, all: light,
            unclipped: Array(repeating: 1, count: light.count), weight: Array(repeating: 1, count: light.count)))
        var analysis = ExposureAnalysis(meanStops: 0, validWeight: 1, grayEstimate: [0, 0, 0])
        analysis.histogram = Array(repeating: 0, count: ExposureAnalysis.histogramBins)
        analysis.histogram[10] = 1
        return (descriptor, analysis)
    }

    @Test(arguments: [true, false])
    func stockChangingPastePinsTheNewStocksAutoAim(usePreset: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let (descriptor, analysis) = try highlightFixture(in: fixture.stocks)
            let model = fixture.model(), gate = MeasurementGate()
            for name in AutoDecisionStateTests.names { gate.analyses[name] = analysis }
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            let source = frames[0], target = frames[1], unchanged = frames[2]
            model.stockIndex = try #require(model.films?.stocks.firstIndex { $0.id == "toy" })
            let compressed = try #require(model.films?.stocks.firstIndex { $0.id == "compressed" })
            model.descriptors[target.url] = descriptor
            model.descriptors[unchanged.url] = descriptor
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())
            model.setStock(compressed, for: source)
            model.setStock(compressed, for: unchanged)
            await model.prepareManualAdjustments(for: source)
            model.recordVisibleAutomatic(for: source, stock: compressed, aim: model.printAim(for: source),
                                         settings: model.settings(for: source, stock: compressed))
            model.setManualAdjustments(try ManualAdjustments(exposureEV: 0.5), for: source)
            let before = try #require(await model.settledDecision())
            let oldAim = try #require(before.aims[target.url])
            let savedAim = try #require(before.aims[unchanged.url])
            try #require(savedAim.burn > oldAim.burn)
            #expect(model.manualEdits[target.url] == nil && model.manualEdits[unchanged.url] == nil)
            model.descriptors[unchanged.url] = nil

            let report: PasteReport
            if usePreset {
                let preset = model.makePreset(from: source, name: "Compressed", includedParts: [.stock, .light])
                report = try #require(await model.applyPreset(preset, to: [target, unchanged], batch: true)?.value)
            } else {
                model.copyAdjustments(from: source)
                let clipboard = try #require(model.adjustmentsClipboard)
                report = try #require(await model.paste(clipboard, parts: .all, to: [target, unchanged], batch: true)?.value)
            }

            #expect(report.pasted == [target.url, unchanged.url])
            let edit = try #require(model.manualEdits[target.url])
            let newAim = try #require(await model.settledDecision()?.aims[target.url])
            try #require(newAim.burn > oldAim.burn)
            #expect(edit.baseline.stockID == "compressed" && edit.baseline.origin == .auto)
            #expect(edit.baseline.aim == newAim)
            #expect(model.manualEdits[unchanged.url]?.baseline.aim == savedAim)
            try await model.flushManualSaves()
        }
    }

    @Test func stockChangingPresetKeepsTheSavedAimWhileReopenedRollMeasurementsAreIncomplete() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            try AutoDecisionStateTests.writeToyStock("other", in: fixture.stocks)
            let first = fixture.model(), gate = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: first, through: gate)
            let firstFrames = try #require(first.roll?.frames)
            let stockID = try #require(first.currentStock?.id)
            let newStockID = try #require(first.films?.stocks.first { $0.id != stockID }?.id)
            gate.openAll(firstFrames)
            let kept = try #require(await first.settledDecision())
            await first.decisionSave?.value
            AutoDecisionStateTests.close(first, gate)

            let model = fixture.model(), waiting = MeasurementGate()
            try await AutoDecisionStateTests.open(fixture, in: model, through: waiting)
            defer { AutoDecisionStateTests.close(model, waiting) }
            let frames = try #require(model.roll?.frames), target = frames[1]
            let savedAim = try #require(kept.aims[target.url])
            try #require(model.isBalanced && model.autoDecision?.revision == kept.revision)
            try await waiting.waitUntilWaiting(for: frames.count)
            let preset = UserPreset(name: "Other Stock", includedParts: [.stock, .light], baseStockID: newStockID,
                                    adjustments: try ManualAdjustments(exposureEV: 0.5))
            waiting.release(target.url)
            let report = try #require(await model.applyPreset(preset, to: target)?.value)
            #expect(report.pasted == [target.url])
            try #require(model.analyses.count == 1)
            let partialAim = try #require(RollSmoothing.aims(frames, analyses: model.analyses)[target.url])
            try #require(partialAim.level != savedAim.level)
            let edit = try #require(model.manualEdits[target.url])
            #expect(edit.baseline.stockID == newStockID && edit.baseline.aim == savedAim)
            waiting.openAll(frames)
            let settled = try #require(await model.settledDecision())
            #expect(settled.aims[target.url] == savedAim && model.manualEdits[target.url]?.baseline.aim == savedAim)
            try await model.flushManualSaves()
        }
    }

    @Test(arguments: [true, false])
    func stockChangingPresetOnlyNeedsMeasurementsFromItsOwnCluster(clusterReady: Bool) async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let (descriptor, analysis) = try highlightFixture(in: fixture.stocks)
            let first = fixture.model(), gate = MeasurementGate()
            first.stockIndex = try #require(first.films?.stocks.firstIndex { $0.id == "toy" })
            for name in AutoDecisionStateTests.names { gate.analyses[name] = analysis }
            try await AutoDecisionStateTests.open(fixture, in: first, through: gate)
            let firstFrames = try #require(first.roll?.frames)
            first.descriptors[firstFrames[1].url] = descriptor
            gate.openAll(firstFrames)
            let kept = try #require(await first.settledDecision())
            await first.decisionSave?.value
            AutoDecisionStateTests.close(first, gate)

            let model = fixture.model(), waiting = MeasurementGate()
            model.stockIndex = try #require(model.films?.stocks.firstIndex { $0.id == "toy" })
            for name in AutoDecisionStateTests.names { waiting.analyses[name] = analysis }
            try await AutoDecisionStateTests.open(fixture, in: model, through: waiting)
            defer { AutoDecisionStateTests.close(model, waiting) }
            let frames = try #require(model.roll?.frames), target = frames[1]
            let savedAim = try #require(kept.aims[target.url])
            try #require(model.isBalanced && model.autoDecision?.revision == kept.revision)
            try await waiting.waitUntilWaiting(for: frames.count)
            let clusters = RollSmoothing.clusters(frames, analyses: [:])
            try #require(clusters.map(\.count) == [5, 3])
            let ready = clusterReady ? clusters[0] : [target]
            waiting.openAll(ready)
            for frame in ready { await model.analyze(frame) }
            model.descriptors[target.url] = descriptor

            let preset = UserPreset(name: "Compressed", includedParts: [.stock, .light], baseStockID: "compressed",
                                    adjustments: try ManualAdjustments(exposureEV: 0.5))
            let report = try #require(await model.applyPreset(preset, to: target)?.value)
            #expect(report.pasted == [target.url])
            try #require(model.analyses.count == ready.count && !model.isBalanced)
            let edit = try #require(model.manualEdits[target.url])
            #expect(edit.baseline.stockID == "compressed")

            waiting.openAll(frames)
            let settled = try #require(await model.settledDecision()?.aims[target.url])
            try #require(settled.burn > savedAim.burn)
            #expect(edit.baseline.aim == (clusterReady ? settled : savedAim))
            #expect(model.manualEdits[target.url]?.baseline == edit.baseline)
            try await model.flushManualSaves()
        }
    }

    @Test func presetWithLegacySceneMatchingLabBalanceDecodesToAuto() async throws {
        try await withRoll { model, frames in
            let target = frames[1]
            model.setRollLabBalance(.warm)
            _ = try #require(await model.settledDecision())
            let base = UserPreset(name: "Legacy Roll Mode", includedParts: .filmControls, labBalance: .auto)
            for legacy in ["autoSceneColor", "autoCommonPrint", "autoMaterialPrint"] {
                let encoded = try String(decoding: JSONEncoder().encode(base), as: UTF8.self)
                    .replacingOccurrences(of: "\"labBalance\":\"auto\"", with: "\"labBalance\":\"\(legacy)\"")
                let decoded = try JSONDecoder().decode(UserPreset.self, from: Data(encoded.utf8))
                #expect(decoded.labBalance == .auto)
                let report = try #require(await model.applyPreset(decoded, to: target)?.value)
                #expect(report.pasted == [target.url])
                #expect(model.frameControls(target).labBalance == .auto)
            }
        }
    }

    @Test func pastedFilmControlEditPreservesHybridSceneMatching() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            var a0 = ExposureAnalysis(meanStops: -0.6, validWeight: 1, grayEstimate: [0.18, 0, -0.18])
            a0.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 8 ? 1 : 0 }
            var a1 = ExposureAnalysis(meanStops: 0.6, validWeight: 1, grayEstimate: [0.36, 0, -0.36])
            a1.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 12 ? 1 : 0 }
            gate.analyses[AutoDecisionStateTests.names[0]] = a0
            gate.analyses[AutoDecisionStateTests.names[1]] = a1
            for name in AutoDecisionStateTests.names.dropFirst(2) {
                gate.analyses[name] = ExposureAnalysis(meanStops: 0, validWeight: 1, grayEstimate: [0, 0, 0])
            }
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            func texturedDescriptor(seed: UInt64, tint: SIMD3<Float> = SIMD3(repeating: 1)) -> SequenceDescriptor {
                func lattice(_ i: Int, _ j: Int, _ s: UInt64) -> Float {
                    var h = UInt64(bitPattern: Int64(i)) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(bitPattern: Int64(j)) &* 0xC2B2_AE3D_27D4_EB4F
                        ^ (s &+ 1) &* 0x1656_67B1_9E37_79F9
                    h ^= h >> 33; h &*= 0xFF51_AFD7_ED55_8CCD; h ^= h >> 33; h &*= 0xC4CE_B9FE_1A85_EC53; h ^= h >> 33
                    return Float(h >> 40) / Float(1 << 24) * 2 - 1
                }
                func noise(_ p: SIMD2<Float>, _ s: UInt64) -> Float {
                    let x0 = p.x.rounded(.down), y0 = p.y.rounded(.down), fx = p.x - x0, fy = p.y - y0
                    let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy), i = Int(x0), j = Int(y0)
                    let bottom = lattice(i, j, s) * (1 - sx) + lattice(i + 1, j, s) * sx
                    let top = lattice(i, j + 1, s) * (1 - sx) + lattice(i + 1, j + 1, s) * sx
                    return bottom * (1 - sy) + top * sy
                }
                func value(_ p: SIMD2<Float>) -> Float {
                    noise(p / 12, seed) + 0.7 * noise(p / 5, seed &+ 1) + 0.45 * noise(p / 2, seed &+ 2) + 0.3 * noise(p / 0.7, seed &+ 3)
                }
                let w = 64, h = 43
                var d = SequenceDescriptor(grid: ExposureAnalyzer.grid(pixels: [], width: 0, height: 0))
                d.width = w; d.height = h
                let floor = 0.18 * exp2(ExposureAnalyzer.floorStops)
                for v in 0..<h {
                    for u in 0..<w {
                        var sum = SIMD3<Float>(repeating: 0), logs: [Float] = []
                        for j in 0..<4 {
                            for i in 0..<4 {
                                let p = SIMD2(Float(u) + (Float(i) + 0.5) / 4, Float(v) + (Float(j) + 0.5) / 4)
                                let rgb = 0.18 * exp2(value(p)) * tint
                                sum += rgb
                                logs.append(log2(max((rgb * Rec2020.luma).sum(), floor)))
                            }
                        }
                        let mean = sum / 16, logMean = logs.reduce(0, +) / 16
                        d.rgb += [mean.x, mean.y, mean.z]
                        d.unclipped.append(1)
                        d.detail.append((logs.map { ($0 - logMean) * ($0 - logMean) }.reduce(0, +) / 16).squareRoot())
                    }
                }
                return d
            }
            let warmTint = SIMD3<Float>(exp2(0.27), 1, exp2(-0.27))
            model.descriptors[frames[0].url] = texturedDescriptor(seed: 44, tint: warmTint)
            model.descriptors[frames[1].url] = texturedDescriptor(seed: 44, tint: warmTint)
            for frame in frames.dropFirst(2) {
                model.descriptors[frame.url] = texturedDescriptor(seed: UInt64(frame.id + 70))
            }
            gate.openAll(frames)
            let settled = try #require(await model.settledDecision())
            #expect(settled.record.method == .hybrid)
            // Frames 0 and 1 share cast across the histogram split via Hybrid links.
            #expect(settled.aims[frames[0].url]?.cast == settled.aims[frames[1].url]?.cast)

            // Paste a rating change + Light adjustment onto frame 1: the Auto pin must keep Hybrid matching.
            let target = frames[1]
            let preset = UserPreset(name: "Rated Light", includedParts: [.filmControls, .light],
                                    ratedAt: .oneStopOver, labBalance: .auto,
                                    adjustments: try ManualAdjustments(exposureEV: 0.25))
            let report = try #require(await model.applyPreset(preset, to: target)?.value)
            #expect(report.pasted == [target.url])
            let edit = try #require(model.manualEdits[target.url])
            #expect(edit.baseline.aim.cast == settled.aims[frames[0].url]?.cast)
            try await model.flushManualSaves()
        }
    }

    @Test func batchPasteIncludesRetainedPinControlsAndExcludesRefusedTargets() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            var a0 = ExposureAnalysis(meanStops: -0.6, validWeight: 1, grayEstimate: [0.18, 0, -0.18])
            a0.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 8 ? 1 : 0 }
            var a1 = ExposureAnalysis(meanStops: 0.6, validWeight: 1, grayEstimate: [0.36, 0, -0.36])
            a1.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 12 ? 1 : 0 }
            gate.analyses[AutoDecisionStateTests.names[0]] = a0
            gate.analyses[AutoDecisionStateTests.names[1]] = a1
            for name in AutoDecisionStateTests.names.dropFirst(2) {
                gate.analyses[name] = ExposureAnalysis(meanStops: 0, validWeight: 1, grayEstimate: [0, 0, 0])
            }
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            func texturedDescriptor(seed: UInt64, tint: SIMD3<Float> = SIMD3(repeating: 1)) -> SequenceDescriptor {
                func lattice(_ i: Int, _ j: Int, _ s: UInt64) -> Float {
                    var h = UInt64(bitPattern: Int64(i)) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(bitPattern: Int64(j)) &* 0xC2B2_AE3D_27D4_EB4F
                        ^ (s &+ 1) &* 0x1656_67B1_9E37_79F9
                    h ^= h >> 33; h &*= 0xFF51_AFD7_ED55_8CCD; h ^= h >> 33; h &*= 0xC4CE_B9FE_1A85_EC53; h ^= h >> 33
                    return Float(h >> 40) / Float(1 << 24) * 2 - 1
                }
                func noise(_ p: SIMD2<Float>, _ s: UInt64) -> Float {
                    let x0 = p.x.rounded(.down), y0 = p.y.rounded(.down), fx = p.x - x0, fy = p.y - y0
                    let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy), i = Int(x0), j = Int(y0)
                    let bottom = lattice(i, j, s) * (1 - sx) + lattice(i + 1, j, s) * sx
                    let top = lattice(i, j + 1, s) * (1 - sx) + lattice(i + 1, j + 1, s) * sx
                    return bottom * (1 - sy) + top * sy
                }
                func value(_ p: SIMD2<Float>) -> Float {
                    noise(p / 12, seed) + 0.7 * noise(p / 5, seed &+ 1) + 0.45 * noise(p / 2, seed &+ 2) + 0.3 * noise(p / 0.7, seed &+ 3)
                }
                let w = 64, h = 43
                var d = SequenceDescriptor(grid: ExposureAnalyzer.grid(pixels: [], width: 0, height: 0))
                d.width = w; d.height = h
                let floor = 0.18 * exp2(ExposureAnalyzer.floorStops)
                for v in 0..<h {
                    for u in 0..<w {
                        var sum = SIMD3<Float>(repeating: 0), logs: [Float] = []
                        for j in 0..<4 {
                            for i in 0..<4 {
                                let p = SIMD2(Float(u) + (Float(i) + 0.5) / 4, Float(v) + (Float(j) + 0.5) / 4)
                                let rgb = 0.18 * exp2(value(p)) * tint
                                sum += rgb
                                logs.append(log2(max((rgb * Rec2020.luma).sum(), floor)))
                            }
                        }
                        let mean = sum / 16, logMean = logs.reduce(0, +) / 16
                        d.rgb += [mean.x, mean.y, mean.z]
                        d.unclipped.append(1)
                        d.detail.append((logs.map { ($0 - logMean) * ($0 - logMean) }.reduce(0, +) / 16).squareRoot())
                    }
                }
                return d
            }
            let warmTint = SIMD3<Float>(exp2(0.27), 1, exp2(-0.27))
            model.descriptors[frames[0].url] = texturedDescriptor(seed: 44, tint: warmTint)
            model.descriptors[frames[1].url] = texturedDescriptor(seed: 44, tint: warmTint)
            for frame in frames.dropFirst(2) {
                model.descriptors[frame.url] = texturedDescriptor(seed: UInt64(frame.id + 70))
            }
            gate.openAll(frames)
            _ = try #require(await model.settledDecision())

            // Give frame 0 an existing Auto edit so it keeps its pin while taking the batch's rating change.
            let initialPreset = UserPreset(name: "Initial Light", includedParts: [.light],
                                           adjustments: try ManualAdjustments(exposureEV: 0.1))
            _ = try #require(await model.applyPreset(initialPreset, to: frames[0])?.value)
            let frame0OriginalPin = try #require(model.manualEdits[frames[0].url]?.baseline)

            // Mark frame 2 as having a held edit so the batch refuses it.
            model.heldManualEdits[frames[2].url] = model.manualEdits[frames[0].url]

            // Clear cached links to also exercise the off-main-actor link resolution path on cache miss.
            model.decidedLinks = nil

            let clipboard = AdjustmentsClipboard(source: frames[0].url, sourceName: frames[0].name, origin: .auto,
                                                 adjustments: try ManualAdjustments(exposureEV: 0.25),
                                                 maskNotes: MaskNotes(),
                                                 frameControls: FrameControls(ratedAt: .oneStopOver, labBalance: .auto))
            let report = try #require(await model.paste(clipboard, parts: [.frameControls, .light],
                                                        to: [frames[0], frames[1], frames[2]], batch: true)?.value)
            #expect(report.pasted == [frames[0].url, frames[1].url])
            #expect(report.skipped.map(\.frame) == [frames[2].url])

            // Frame 0 kept its existing Auto pin and received the new rating.
            #expect(model.manualEdits[frames[0].url]?.baseline == frame0OriginalPin)
            #expect(model.frameControls(frames[0]).ratedAt == .oneStopOver)

            // Frame 1's new Auto pin matches the roll's settled Hybrid aim computed with BOTH frames' new ratings.
            let settledAfter = try #require(await model.settledDecision())
            let frame1Edit = try #require(model.manualEdits[frames[1].url])
            #expect(frame1Edit.baseline.aim == settledAfter.aims[frames[1].url])
            try await model.flushManualSaves()
        }
    }

    @Test func firstPasteOntoSceneMatchedFramePreservesMatchedColor() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            var negLUT = LUT3D.identity(size: 17)
            negLUT.values = negLUT.values.map { pow(max(0, min(1, $0)), 0.75) }
            let curved = Stock(id: "curved", displayName: "Curved", status: "synthetic", boxSpeed: 400,
                               densityRange: 1.5, exposurePerUnit: SIMD3(repeating: 0.35),
                               negative: negLUT, print: LUT3D.identity(size: 2))
            try curved.write(to: fixture.stocks.appendingPathComponent("curved"))

            let model = fixture.model(), gate = MeasurementGate()
            var a0 = ExposureAnalysis(meanStops: -0.6, validWeight: 1, grayEstimate: [0.18, 0, -0.18])
            a0.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 8 ? 1 : 0 }
            var a1 = ExposureAnalysis(meanStops: -0.4, validWeight: 1, grayEstimate: [0.36, 0, -0.36])
            a1.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 12 ? 1 : 0 }
            var a2 = ExposureAnalysis(meanStops: 0.6, validWeight: 1, grayEstimate: [0.36, 0, -0.36])
            a2.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 12 ? 1 : 0 }
            gate.analyses[AutoDecisionStateTests.names[0]] = a0
            gate.analyses[AutoDecisionStateTests.names[1]] = a1
            gate.analyses[AutoDecisionStateTests.names[2]] = a2
            for name in AutoDecisionStateTests.names.dropFirst(3) {
                gate.analyses[name] = ExposureAnalysis(meanStops: 0, validWeight: 1, grayEstimate: [0, 0, 0])
            }
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            model.stockIndex = try #require(model.films?.stocks.firstIndex { $0.id == "curved" })
            let frames = try #require(model.roll?.frames)
            let warmTint = SIMD3<Float>(exp2(0.27), 1, exp2(-0.27))
            model.descriptors[frames[0].url] = Self.texturedDescriptor(seed: 11)
            model.descriptors[frames[1].url] = Self.texturedDescriptor(seed: 44, tint: warmTint)
            model.descriptors[frames[2].url] = Self.texturedDescriptor(seed: 44, tint: warmTint)
            for frame in frames.dropFirst(3) {
                model.descriptors[frame.url] = Self.texturedDescriptor(seed: UInt64(frame.id + 70))
            }
            gate.openAll(frames)
            let settled = try #require(await model.settledDecision())

            // Match Scene Color across frames 0 and 1 via the real user action (leaving both without manual edits).
            await model.matchSceneColor([frames[0], frames[1]])?.value
            let matchedAim0 = model.printAim(for: frames[0])
            let matchedAim1 = model.printAim(for: frames[1])
            #expect(model.frameControls(frames[0]).sceneColorMatch != nil)
            #expect(model.frameControls(frames[1]).sceneColorMatch != nil)
            #expect(matchedAim0.cast != settled.aims[frames[0].url]?.cast)
            #expect(matchedAim0.cast == matchedAim1.cast)

            // Path 1: Light-only paste onto a scene-matched frame without an edit preserves its matched cast.
            let lightOnly = UserPreset(name: "Light Only", includedParts: [.light],
                                       adjustments: try ManualAdjustments(exposureEV: 0.25))
            let report0 = try #require(await model.applyPreset(lightOnly, to: frames[0])?.value)
            #expect(report0.pasted == [frames[0].url])
            #expect(model.manualEdits[frames[0].url]?.baseline.aim.cast == matchedAim0.cast)

            // Path 2: Changing linked neighbor frame 2's rating recomputes frame 1's Hybrid level while keeping its valid scene match cast.
            let proposedControls: [URL: FrameControls] = [
                frames[2].url: FrameControls(ratedAt: .oneStopOver),
                frames[1].url: model.frameControls(frames[1]),
            ]
            let changedAim = model.autoAims(applying: proposedControls, pinning: [frames[1].url])
            let recomputed1 = try #require(changedAim[frames[1].url])
            var mergedOverrides = model.overrides
            for (url, own) in proposedControls { mergedOverrides[url] = own.isEmpty ? nil : own }
            let proposedInput = SequenceAims.Input(frames: frames, analyses: model.analyses,
                                                   descriptors: model.descriptors, stock: try #require(model.currentStock),
                                                   controls: model.controls, frameControls: mergedOverrides)
            let expectedHybrid1 = try #require(SequenceAims.resolve(proposedInput, method: .hybrid,
                                                                    parameters: AutoDecisions.parameters(for: .hybrid)).aims[frames[1].url])
            let expectedDetail1 = try #require(SequenceAims.resolve(proposedInput, method: .detail).aims[frames[1].url])
            #expect(recomputed1.level != matchedAim1.level)
            #expect(expectedHybrid1.level != expectedDetail1.level)
            #expect(recomputed1.level == expectedHybrid1.level)
            #expect(recomputed1.cast == matchedAim1.cast)
            try await model.flushManualSaves()
        }
    }

    @Test func grainPastePreservesCulledSurvivorsAutoBaseline() async throws {
        try await AutoDecisionStateTests.withRoll { fixture in
            let model = fixture.model(), gate = MeasurementGate()
            var a0 = ExposureAnalysis(meanStops: -0.6, validWeight: 1, grayEstimate: [0.18, 0, -0.18])
            a0.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 8 ? 1 : 0 }
            var a1 = ExposureAnalysis(meanStops: 0.6, validWeight: 1, grayEstimate: [0.36, 0, -0.36])
            a1.histogram = (0..<ExposureAnalysis.histogramBins).map { $0 == 12 ? 1 : 0 }
            gate.analyses[AutoDecisionStateTests.names[0]] = a0
            gate.analyses[AutoDecisionStateTests.names[1]] = a1
            for name in AutoDecisionStateTests.names.dropFirst(2) {
                gate.analyses[name] = ExposureAnalysis(meanStops: 0, validWeight: 1, grayEstimate: [0, 0, 0])
            }
            try await AutoDecisionStateTests.open(fixture, in: model, through: gate)
            defer { AutoDecisionStateTests.close(model, gate) }
            let frames = try #require(model.roll?.frames)
            func texturedDescriptor(seed: UInt64, tint: SIMD3<Float> = SIMD3(repeating: 1)) -> SequenceDescriptor {
                func lattice(_ i: Int, _ j: Int, _ s: UInt64) -> Float {
                    var h = UInt64(bitPattern: Int64(i)) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(bitPattern: Int64(j)) &* 0xC2B2_AE3D_27D4_EB4F
                        ^ (s &+ 1) &* 0x1656_67B1_9E37_79F9
                    h ^= h >> 33; h &*= 0xFF51_AFD7_ED55_8CCD; h ^= h >> 33; h &*= 0xC4CE_B9FE_1A85_EC53; h ^= h >> 33
                    return Float(h >> 40) / Float(1 << 24) * 2 - 1
                }
                func noise(_ p: SIMD2<Float>, _ s: UInt64) -> Float {
                    let x0 = p.x.rounded(.down), y0 = p.y.rounded(.down), fx = p.x - x0, fy = p.y - y0
                    let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy), i = Int(x0), j = Int(y0)
                    let bottom = lattice(i, j, s) * (1 - sx) + lattice(i + 1, j, s) * sx
                    let top = lattice(i, j + 1, s) * (1 - sx) + lattice(i + 1, j + 1, s) * sx
                    return bottom * (1 - sy) + top * sy
                }
                func value(_ p: SIMD2<Float>) -> Float {
                    noise(p / 12, seed) + 0.7 * noise(p / 5, seed &+ 1) + 0.45 * noise(p / 2, seed &+ 2) + 0.3 * noise(p / 0.7, seed &+ 3)
                }
                let w = 64, h = 43
                var d = SequenceDescriptor(grid: ExposureAnalyzer.grid(pixels: [], width: 0, height: 0))
                d.width = w; d.height = h
                let floor = 0.18 * exp2(ExposureAnalyzer.floorStops)
                for v in 0..<h {
                    for u in 0..<w {
                        var sum = SIMD3<Float>(repeating: 0), logs: [Float] = []
                        for j in 0..<4 {
                            for i in 0..<4 {
                                let p = SIMD2(Float(u) + (Float(i) + 0.5) / 4, Float(v) + (Float(j) + 0.5) / 4)
                                let rgb = 0.18 * exp2(value(p)) * tint
                                sum += rgb
                                logs.append(log2(max((rgb * Rec2020.luma).sum(), floor)))
                            }
                        }
                        let mean = sum / 16, logMean = logs.reduce(0, +) / 16
                        d.rgb += [mean.x, mean.y, mean.z]
                        d.unclipped.append(1)
                        d.detail.append((logs.map { ($0 - logMean) * ($0 - logMean) }.reduce(0, +) / 16).squareRoot())
                    }
                }
                return d
            }
            let warmTint = SIMD3<Float>(exp2(0.27), 1, exp2(-0.27))
            model.descriptors[frames[0].url] = texturedDescriptor(seed: 44, tint: warmTint)
            model.descriptors[frames[1].url] = texturedDescriptor(seed: 44, tint: warmTint)
            for frame in frames.dropFirst(2) {
                model.descriptors[frame.url] = texturedDescriptor(seed: UInt64(frame.id + 70))
            }
            gate.openAll(frames)
            let settled = try #require(await model.settledDecision())
            let survivor = frames[1]
            let preservedAim = try #require(settled.aims[survivor.url])

            // Cull frame 0 while preserving the survivor's settled Auto decision.
            try FileManager.default.removeItem(at: frames[0].url)
            #expect(model.forgetChangedSources())
            #expect(model.isBalanced && model.printAim(for: survivor) == preservedAim)

            // Pasting Light + grain only (no stock, rating, or balance change) must keep the preserved aim.
            let clipboard = AdjustmentsClipboard(source: survivor.url, sourceName: survivor.name, origin: .auto,
                                                 adjustments: try ManualAdjustments(exposureEV: 0.25),
                                                 maskNotes: MaskNotes(),
                                                 frameControls: FrameControls(grain: .off))
            let report = try #require(await model.paste(clipboard, parts: [.filmSettings, .light],
                                                        to: [survivor], batch: false)?.value)
            #expect(report.pasted == [survivor.url])
            #expect(model.manualEdits[survivor.url]?.baseline.aim == preservedAim)
            try await model.flushManualSaves()
        }
    }

    private static func texturedDescriptor(seed: UInt64, tint: SIMD3<Float> = SIMD3(repeating: 1)) -> SequenceDescriptor {
        func lattice(_ i: Int, _ j: Int, _ s: UInt64) -> Float {
            var h = UInt64(bitPattern: Int64(i)) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(bitPattern: Int64(j)) &* 0xC2B2_AE3D_27D4_EB4F
                ^ (s &+ 1) &* 0x1656_67B1_9E37_79F9
            h ^= h >> 33; h &*= 0xFF51_AFD7_ED55_8CCD; h ^= h >> 33; h &*= 0xC4CE_B9FE_1A85_EC53; h ^= h >> 33
            return Float(h >> 40) / Float(1 << 24) * 2 - 1
        }
        func noise(_ p: SIMD2<Float>, _ s: UInt64) -> Float {
            let x0 = p.x.rounded(.down), y0 = p.y.rounded(.down), fx = p.x - x0, fy = p.y - y0
            let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy), i = Int(x0), j = Int(y0)
            let bottom = lattice(i, j, s) * (1 - sx) + lattice(i + 1, j, s) * sx
            let top = lattice(i, j + 1, s) * (1 - sx) + lattice(i + 1, j + 1, s) * sx
            return bottom * (1 - sy) + top * sy
        }
        func value(_ p: SIMD2<Float>) -> Float {
            noise(p / 12, seed) + 0.7 * noise(p / 5, seed &+ 1) + 0.45 * noise(p / 2, seed &+ 2) + 0.3 * noise(p / 0.7, seed &+ 3)
        }
        let w = 64, h = 43
        var d = SequenceDescriptor(grid: ExposureAnalyzer.grid(pixels: [], width: 0, height: 0))
        d.width = w; d.height = h
        let floor = 0.18 * exp2(ExposureAnalyzer.floorStops)
        for v in 0..<h {
            for u in 0..<w {
                var sum = SIMD3<Float>(repeating: 0), logs: [Float] = []
                for j in 0..<4 {
                    for i in 0..<4 {
                        let p = SIMD2(Float(u) + (Float(i) + 0.5) / 4, Float(v) + (Float(j) + 0.5) / 4)
                        let rgb = 0.18 * exp2(value(p)) * tint
                        sum += rgb
                        logs.append(log2(max((rgb * Rec2020.luma).sum(), floor)))
                    }
                }
                let mean = sum / 16, logMean = logs.reduce(0, +) / 16
                d.rgb += [mean.x, mean.y, mean.z]
                d.unclipped.append(1)
                d.detail.append((logs.map { ($0 - logMean) * ($0 - logMean) }.reduce(0, +) / 16).squareRoot())
            }
        }
        return d
    }
}
