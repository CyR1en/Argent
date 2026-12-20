import ArgentCore
import ArgentRoll
import Foundation
import os

struct MeasurementFailure: Equatable {
    let source: SourceStamp?
}

struct AutoFilmSettings {
    let stock: Stock
    let stockDigest: String
    let controls: RollControls
    let overrides: [URL: FrameControls]
    let frameStocks: [URL: Stock]
    let frameStockDigests: [URL: String]

    func recordControls(for frames: [Frame]) -> AutoDecisions.Record.Controls? {
        let method = AutoDecisions.method(for: controls)
        guard AutoDecisions.readsStock(method) else { return nil }
        return AutoDecisions.Record.Controls(stockID: stock.id, stockDigest: stockDigest, roll: controls,
                                             frames: AutoDecisions.ownControls(frames, overrides, method: method),
                                             frameStockDigests: method.usesDetailPrior
                                                ? AutoDecisions.names(frames, frameStockDigests) : nil)
    }
}

extension RollModel {
    nonisolated private static let autoLog = Logger(subsystem: "camera.argent.Argent", category: "auto")

    func isMeasured(_ frame: Frame) -> Bool {
        analyses[frame.url] != nil || measurementFailures[frame.url] != nil
    }

    var isBalancing: Bool {
        roll != nil && currentStock != nil && !isBalanced && !(analyses.isEmpty && measurementFailures.isEmpty)
    }

    var canRebalance: Bool { roll != nil && films != nil && isBalanced && !isDeveloping && !isScanning && !isQuitting }

    func recordFailure(at source: SourceStamp?, for frame: Frame) {
        guard roll?.frames.contains(where: { $0.url == frame.url }) == true, SourceStamp.of(frame.url) == source,
              !isMeasured(frame) else { return }
        measurementFailures[frame.url] = MeasurementFailure(source: source)
        measurementArrived(for: frame.url)
    }

    func measurementArrived(for url: URL) {
        if analyses[url] != nil, autoDecision?.failed.contains(url) == true { decidedAims[url] = nil }
        if isBalanced, decidedAims[url] != nil { return }
        unsettle(updating: url)
    }

    func forgetDecision(for url: URL) {
        if !merging.admissions.isEmpty { merging.admissions = [] }
        decidedAims[url] = nil
        if measurementFailures[url] != nil { measurementFailures[url] = nil }
        descriptors[url] = nil
    }

    func unsettle(updating url: URL? = nil) {
        if isBalanced { isBalanced = false }
        balanceGeneration &+= 1
        balanceTask?.cancel()
        balanceTask = nil
        if let url {
            let aim = currentAim(for: url)
            if printAims[url] != aim { printAims[url] = aim }
        } else {
            refreshAims()
        }
        balanceIfReady()
    }

    func resetAuto() {
        merging.admissions = []
        balanceGeneration &+= 1
        balanceTask?.cancel()
        balanceTask = nil
        autoDecision = nil
        decidedAims = [:]
        decidedLinks = nil
        isBalanced = false
        isDevelopBalancing = false
        measurementFailures = [:]
        descriptors = [:]
    }

    private func currentAim(for url: URL) -> PrintAim? {
        decidedAims[url] ?? analyses[url].map(AutoDecisions.ownAim)
    }

    func refreshAims() {
        var aims: [URL: PrintAim] = [:]
        for frame in roll?.frames ?? [] {
            aims[frame.url] = currentAim(for: frame.url)
        }
        if aims != printAims { printAims = aims }
    }

    func restoreDecision(_ record: AutoDecisions.Record, identities: [URL: AutoDecisions.Identity]) {
        guard let roll, let decision = AutoDecisions.restored(
            record, frames: roll.frames, identities: identities,
            stockDigest: stockDigests.indices.contains(stockIndex) ? stockDigests[stockIndex] : nil,
            controls: controls, frameControls: overrides, frameStockDigests: autoStockDigests(roll.frames)) else { return }
        publish(decision, keeping: decision.record != record)
    }

    func preserveDecisionAfterRemoving(_ urls: Set<URL>, dropping: Bool = false) -> Bool {
        guard isBalanced, let previous = autoDecision, let roll else { return false }
        let frames = roll.frames.filter { previous.aims[$0.url] != nil && !urls.contains($0.url) }
        let identities = Dictionary(uniqueKeysWithValues: frames.map {
            ($0.url, AutoDecisions.Identity($0, stamp: sourceStamp(for: $0)))
        })
        guard let decision = AutoDecisions.restored(
            previous.record, frames: frames, identities: identities,
            stockDigest: stockDigests.indices.contains(stockIndex) ? stockDigests[stockIndex] : nil,
            controls: controls, frameControls: overrides, frameStockDigests: autoStockDigests(frames)) else { return false }
        if !dropping { for url in urls { measurementFailures[url] = MeasurementFailure(source: nil) } }
        publish(decision, keeping: true)
        return true
    }

    func balanceIfReady() {
        guard !isBalanced, balanceTask == nil, let roll, !roll.frames.isEmpty, let stock = currentStock,
              manualRestoreTask == nil else { return }
        guard analyses.count + measurementFailures.count >= roll.frames.count else { return }
        let frames = balanceFrames(in: roll)
        guard frames.allSatisfy(isMeasured) else { return }
        if admitArrivals(frames) { return }
        let generation = balanceGeneration, film = autoFilmSettings(for: frames, stock: stock)
        balanceTask = Task { [weak self] in
            await self?.balance(frames, film: film, generation: generation)
        }
    }

    private func admitArrivals(_ frames: [Frame]) -> Bool {
        let waiting = merging.admissions
        guard !waiting.isEmpty else { return false }
        merging.admissions = []
        guard let decision = autoDecision else { return false }
        var arrivals: [URL: AutoDecisions.Arrival] = [:]
        for frame in frames where waiting.contains(frame.url) {
            let stamp = measurementFailures[frame.url].map(\.source) ?? measuredFrom[frame.url]
            arrivals[frame.url] = AutoDecisions.Arrival(identity: AutoDecisions.Identity(frame, stamp: stamp ?? nil),
                                                        analysis: analyses[frame.url])
        }
        guard !arrivals.isEmpty, let admitted = AutoDecisions.admitting(
            arrivals, into: decision, frames: frames, frameControls: overrides, frameStockDigests: autoStockDigests(frames)) else { return false }
        Self.autoLog.info("admitted \(arrivals.count) arriving frames at revision \(admitted.revision, privacy: .public)")
        publish(admitted, keeping: true)
        return true
    }

    private func balanceFrames(in roll: Roll) -> [Frame] {
        guard let decision = autoDecision else { return roll.frames }
        let projected = roll.frames.filter {
            !(measurementFailures[$0.url] == MeasurementFailure(source: nil) && decision.aims[$0.url] == nil)
        }
        return projected.isEmpty ? roll.frames : projected
    }

    private func balance(_ frames: [Frame], film: AutoFilmSettings, generation: UInt64) async {
        await prepareAutoDescriptors(for: frames, generation: generation)
        guard generation == balanceGeneration, !Task.isCancelled else { return }
        guard let decision = await resolveAuto(frames, film: film) else { return }
        guard generation == balanceGeneration, !Task.isCancelled else { return }
        balanceTask = nil
        publish(decision, keeping: true)
    }

    func prepareAutoDescriptors(for frames: [Frame], generation: UInt64) async {
        if measureFrame == nil, let films {
            var missing = frames.filter { analyses[$0.url] != nil && descriptors[$0.url] == nil }.makeIterator()
            await withTaskGroup(of: (Frame, SequenceDescriptor?).self) { group in
                for _ in 0..<FilmPreviews.concurrentDecodes {
                    guard let frame = missing.next() else { break }
                    group.addTask { (frame, await films.descriptor(frame, priority: .high)) }
                }
                for await (frame, described) in group {
                    guard generation == balanceGeneration, !Task.isCancelled else {
                        group.cancelAll()
                        return
                    }
                    if let described, SourceStamp.of(frame.url) == measuredFrom[frame.url] { descriptors[frame.url] = described }
                    if let next = missing.next() { group.addTask { (next, await films.descriptor(next, priority: .high)) } }
                }
            }
        }
    }

    struct AutoAimsKey: Equatable {
        let balanceGeneration: UInt64
        let revision: String
        let proposedControls: [URL: FrameControls]
        let pinning: Set<URL>
    }

    private func mergedAutoControls(applying proposedControls: [URL: FrameControls],
                                    in frames: [Frame]) -> (controls: [URL: FrameControls], stocks: [URL: Stock]) {
        var mergedControls = overrides
        for (url, own) in proposedControls { mergedControls[url] = own.isEmpty ? nil : own }
        var mergedStocks: [URL: Stock] = [:]
        for frame in frames {
            let own = mergedControls[frame.url] ?? FrameControls()
            let index = stockIndex(own: own)
            if index != stockIndex, let frameStock = films?.stocks[safe: index] {
                mergedStocks[frame.url] = frameStock
            }
        }
        return (mergedControls, mergedStocks)
    }

    private func hybridLinkInput(for frames: [Frame], measured: [URL: ExposureAnalysis],
                                 failed: Set<URL>, stock: Stock,
                                 mergedControls: [URL: FrameControls],
                                 mergedStocks: [URL: Stock]) -> (input: SequenceAims.Input, snapshot: AutoDecisions.Snapshot, fingerprint: String) {
        let input = SequenceAims.Input(frames: frames, analyses: measured, descriptors: descriptors,
                                       stock: stock, controls: controls, frameControls: mergedControls,
                                       frameStocks: mergedStocks)
        let stamps = Dictionary(uniqueKeysWithValues: frames.map { frame in
            (frame.url, measurementFailures[frame.url].map(\.source) ?? measuredFrom[frame.url])
        })
        let snapshot = Self.autoSnapshot(frames: frames, input: input, failed: failed,
                                         stamps: stamps, film: autoFilmSettings(for: frames, stock: stock))
        let fingerprint = AutoDecisions.linksFingerprint(of: snapshot, method: .hybrid)
        return (input, snapshot, fingerprint)
    }

    func prepareAutoLinks() async {
        guard isBalanced, let decision = autoDecision, decision.record.method == .hybrid,
              let roll, let stock = currentStock else { return }
        let frames = roll.frames.filter { decision.aims[$0.url] != nil }
        let measured = analyses.filter { !decision.failed.contains($0.key) }
        guard frames.allSatisfy({ decision.failed.contains($0.url) || (measured[$0.url] != nil && descriptors[$0.url] != nil) }) else {
            return
        }
        let generation = balanceGeneration
        let (_, snapshot, fingerprint) = hybridLinkInput(for: frames, measured: measured, failed: decision.failed,
                                                         stock: stock, mergedControls: overrides,
                                                         mergedStocks: autoFilmSettings(for: frames, stock: stock).frameStocks)
        if decidedLinks?.fingerprint == fingerprint { return }
        let parameters = AutoDecisions.parameters(for: .hybrid)
        let task = Task.detached(priority: .userInitiated) { () -> [SequenceAims.Link]? in
            let links = AutoDecisions.resolveLinks(of: snapshot, method: .hybrid, parameters: parameters)
            return Task.isCancelled ? nil : links
        }
        guard let links = await withTaskCancellationHandler(operation: { await task.value },
                                                            onCancel: { task.cancel() }),
              !Task.isCancelled, generation == balanceGeneration else { return }
        decidedLinks = (fingerprint, links)
    }

    private func sameAutoInputs(as proposed: (controls: [URL: FrameControls], stocks: [URL: Stock]),
                                in frames: [Frame], method: SequenceAims.Method) -> Bool {
        guard AutoDecisions.ownControls(frames, overrides, method: method)
                == AutoDecisions.ownControls(frames, proposed.controls, method: method) else { return false }
        let proposedDigests = Dictionary(uniqueKeysWithValues: frames.compactMap { frame -> (URL, String)? in
            let index = stockIndex(own: proposed.controls[frame.url] ?? FrameControls())
            guard index != stockIndex, let digest = stockDigests[safe: index] else { return nil }
            return (frame.url, digest)
        })
        return autoStockDigests(frames) == proposedDigests
    }

    private func matchedAutoAims(_ resolved: [URL: PrintAim], frames: [Frame],
                                 mergedControls: [URL: FrameControls]) -> [URL: PrintAim] {
        var result: [URL: PrintAim] = [:]
        for frame in frames {
            guard let aim = resolved[frame.url] else { continue }
            result[frame.url] = applyingSceneColorMatch(aim, for: frame, own: mergedControls[frame.url] ?? FrameControls())
        }
        return result
    }

    func resolveAutoAims(applying proposedControls: [URL: FrameControls],
                         pinning targets: Set<URL>) async -> (key: AutoAimsKey, aims: [URL: PrintAim])? {
        guard !targets.isEmpty, isBalanced,
              let decision = autoDecision, let roll, let stock = currentStock else { return nil }
        let key = AutoAimsKey(balanceGeneration: balanceGeneration, revision: decision.revision,
                              proposedControls: proposedControls, pinning: targets)
        let frames = roll.frames.filter { decision.aims[$0.url] != nil }
        let measured = analyses.filter { !decision.failed.contains($0.key) }
        let ready = RollSmoothing.clusters(frames, analyses: measured).filter { cluster in
            cluster.allSatisfy { decision.failed.contains($0.url) || measured[$0.url] != nil }
        }
        let samples = Dictionary(uniqueKeysWithValues: ready.joined().compactMap { frame in
            targets.contains(frame.url) ? descriptors[frame.url].map { (frame.url, $0) } : nil
        })
        guard !samples.isEmpty else { return (key, [:]) }
        let merged = mergedAutoControls(applying: proposedControls, in: frames)
        if sameAutoInputs(as: merged, in: frames, method: decision.record.method) {
            return (key, matchedAutoAims(decision.aims.filter { samples[$0.key] != nil },
                                         frames: frames, mergedControls: merged.controls))
        }
        let sampleKeys = Set(samples.keys)
        if decision.record.method == .hybrid,
           frames.allSatisfy({ decision.failed.contains($0.url) || measured[$0.url] != nil }) {
            let (input, snapshot, fingerprint) = hybridLinkInput(for: frames, measured: measured, failed: decision.failed,
                                                                 stock: stock, mergedControls: merged.controls,
                                                                 mergedStocks: merged.stocks)
            let parameters = AutoDecisions.parameters(for: .hybrid)
            let cached = decidedLinks?.fingerprint == fingerprint ? decidedLinks?.links : nil
            let allDescribed = cached != nil || frames.allSatisfy { decision.failed.contains($0.url) || descriptors[$0.url] != nil }
            if allDescribed {
                let task = Task.detached(priority: .userInitiated) { () -> ([URL: PrintAim], [SequenceAims.Link])? in
                    let links = cached ?? AutoDecisions.resolveLinks(of: snapshot, method: .hybrid, parameters: parameters)
                    if Task.isCancelled { return nil }
                    let resolved = SequenceAims.resolve(input, links: links, method: .hybrid, parameters: parameters)
                        .aims.filter { sampleKeys.contains($0.key) }
                    return Task.isCancelled ? nil : (resolved, links)
                }
                guard let (aims, links) = await withTaskCancellationHandler(operation: { await task.value },
                                                                            onCancel: { task.cancel() }),
                      !Task.isCancelled, balanceGeneration == key.balanceGeneration,
                      autoDecision?.revision == key.revision else { return nil }
                if cached == nil { decidedLinks = (fingerprint, links) }
                return (key, matchedAutoAims(aims, frames: frames, mergedControls: merged.controls))
            }
        }
        let input = SequenceAims.Input(frames: frames, analyses: measured, descriptors: samples,
                                       stock: stock, controls: controls,
                                       frameControls: merged.controls, frameStocks: merged.stocks)
        let resolved = SequenceAims.resolve(input, method: .detail).aims.filter { sampleKeys.contains($0.key) }
        return (key, matchedAutoAims(resolved, frames: frames, mergedControls: merged.controls))
    }

    func autoAims(applying proposedControls: [URL: FrameControls], pinning targets: Set<URL>? = nil) -> [URL: PrintAim] {
        let pinning = targets ?? Set(proposedControls.keys)
        guard !pinning.isEmpty, isBalanced,
              let decision = autoDecision, let roll, let stock = currentStock else { return [:] }
        let frames = roll.frames.filter { decision.aims[$0.url] != nil }
        let measured = analyses.filter { !decision.failed.contains($0.key) }
        let ready = RollSmoothing.clusters(frames, analyses: measured).filter { cluster in
            cluster.allSatisfy { decision.failed.contains($0.url) || measured[$0.url] != nil }
        }
        let samples = Dictionary(uniqueKeysWithValues: ready.joined().compactMap { frame in
            pinning.contains(frame.url) ? descriptors[frame.url].map { (frame.url, $0) } : nil
        })
        guard !samples.isEmpty else { return [:] }
        let merged = mergedAutoControls(applying: proposedControls, in: frames)
        if sameAutoInputs(as: merged, in: frames, method: decision.record.method) {
            return matchedAutoAims(decision.aims.filter { samples[$0.key] != nil },
                                   frames: frames, mergedControls: merged.controls)
        }
        if decision.record.method == .hybrid,
           frames.allSatisfy({ decision.failed.contains($0.url) || measured[$0.url] != nil }) {
            let (input, _, fingerprint) = hybridLinkInput(for: frames, measured: measured, failed: decision.failed,
                                                          stock: stock, mergedControls: merged.controls,
                                                          mergedStocks: merged.stocks)
            let parameters = AutoDecisions.parameters(for: .hybrid)
            if let kept = decidedLinks, kept.fingerprint == fingerprint {
                let resolved = SequenceAims.resolve(input, links: kept.links, method: .hybrid, parameters: parameters)
                    .aims.filter { samples[$0.key] != nil }
                return matchedAutoAims(resolved, frames: frames, mergedControls: merged.controls)
            }
        }
        let input = SequenceAims.Input(frames: frames, analyses: measured,
                                       descriptors: samples, stock: stock, controls: controls,
                                       frameControls: merged.controls, frameStocks: merged.stocks)
        let resolved = SequenceAims.resolve(input, method: .detail).aims.filter { samples[$0.key] != nil }
        return matchedAutoAims(resolved, frames: frames, mergedControls: merged.controls)
    }

    private func autoInputs(_ frames: [Frame], film: AutoFilmSettings) -> (input: SequenceAims.Input, failed: Set<URL>, stamps: [URL: SourceStamp?]) {
        let failed = Set(measurementFailures.keys)
        let input = SequenceAims.Input(frames: frames, analyses: analyses.filter { !failed.contains($0.key) },
                                       descriptors: descriptors, stock: film.stock, controls: film.controls,
                                       frameControls: film.overrides, frameStocks: film.frameStocks)
        let stamps = Dictionary(uniqueKeysWithValues: frames.map { frame in
            (frame.url, measurementFailures[frame.url].map(\.source) ?? measuredFrom[frame.url])
        })
        return (input, failed, stamps)
    }

    private nonisolated static func autoSnapshot(frames: [Frame], input: SequenceAims.Input, failed: Set<URL>,
                                                 stamps: [URL: SourceStamp?], film: AutoFilmSettings) -> AutoDecisions.Snapshot {
        let identities = Dictionary(uniqueKeysWithValues: frames.map { frame in
            (frame.url, AutoDecisions.Identity(frame, stamp: stamps[frame.url] ?? nil))
        })
        return AutoDecisions.Snapshot(input: input, stockDigest: film.stockDigest,
                                      identities: identities, failed: failed,
                                      frameStockDigests: film.frameStockDigests)
    }

    private func resolveAuto(_ frames: [Frame], film: AutoFilmSettings) async -> AutoDecisions.Decision? {
        let (input, failed, stamps) = autoInputs(frames, film: film)
        let cached = decidedLinks
        let task = Task.detached(priority: .userInitiated) { () -> (AutoDecisions.Decision, String, [SequenceAims.Link])? in
            let snapshot = Self.autoSnapshot(frames: frames, input: input, failed: failed, stamps: stamps, film: film)
            let fingerprint = AutoDecisions.linksFingerprint(of: snapshot)
            let links = cached?.fingerprint == fingerprint ? cached!.links : AutoDecisions.resolveLinks(of: snapshot)
            if Task.isCancelled { return nil }
            return (AutoDecisions.decide(snapshot, links: links), fingerprint, links)
        }
        guard let (decision, fingerprint, links) = await withTaskCancellationHandler(operation: { await task.value },
                                                                                    onCancel: { task.cancel() }),
              !Task.isCancelled else { return nil }
        decidedLinks = (fingerprint, links)
        return decision
    }

    private func publish(_ decision: AutoDecisions.Decision, keeping: Bool) {
        let moved = autoDecision?.revision != decision.revision
        autoDecision = decision
        decidedAims = decision.aims
        isBalanced = true
        refreshAims()
        if moved, developPhase == .done { developPhase = .idle }
        observeAutoDecision?(decision)
        if keeping, let folder = roll?.folder { keep(decision.record, for: folder) }
    }

    private func keep(_ record: AutoDecisions.Record, for folder: URL) {
        let store = decisions, previous = decisionSave
        decisionSave = Task.detached(priority: .utility) {
            await previous?.value
            do {
                if try !store.save(record, for: folder) {
                    Self.autoLog.notice("left a decision file this build cannot read for \(folder.lastPathComponent, privacy: .public)")
                }
            } catch {
                Self.autoLog.error("decision not kept: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func settledDecision(priority: Operation.QueuePriority = .high) async -> AutoDecisions.Decision? {
        let session = manualGeneration
        while !Task.isCancelled, session == manualGeneration, roll != nil {
            balanceIfReady()
            if isBalanced, let autoDecision { return autoDecision }
            if let balancing = balanceTask {
                await balancing.value
                continue
            }
            if let restoration = manualRestoreTask {
                await restoration.value
                continue
            }
            guard currentStock != nil, let unmeasured = roll?.frames.filter({ !isMeasured($0) }), !unmeasured.isEmpty
            else { return nil }
            await withTaskGroup(of: Void.self) { group in
                for frame in unmeasured { group.addTask { await self.analyze(frame, priority: priority) } }
            }
            if roll?.frames.contains(where: { !isMeasured($0) }) == true {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return nil
    }

    func settledDecision(for film: AutoFilmSettings) async -> AutoDecisions.Decision? {
        guard let settled = await settledDecision(), !Task.isCancelled, let roll else { return nil }
        let frames = roll.frames.filter { settled.aims[$0.url] != nil }
        if settled.record.controls == film.recordControls(for: frames) { return settled }
        return await resolveAuto(frames, film: film)
    }

    func rebalanceRoll() {
        guard canRebalance else { return }
        merging.admissions = []
        measurementFailures = [:]
        unsettle()
        analyzeRoll()
    }

    func autoControlsChanged() {
        let method = AutoDecisions.method(for: controls)
        guard AutoDecisions.readsStock(method) else { return }
        guard isBalanced else {
            if !merging.admissions.isEmpty {
                merging.admissions = []
                unsettle()
            } else if balanceTask != nil {
                unsettle()
            }
            return
        }
        guard let decision = autoDecision, let roll, let stock = currentStock else { return }
        let frames = roll.frames.filter { decision.aims[$0.url] != nil }
        let film = autoFilmSettings(for: frames, stock: stock)
        let now = film.recordControls(for: frames)
        guard decision.record.controls != now else { return }
        let perFrameOnly = decision.record.controls?.stockDigest == film.stockDigest
            && decision.record.controls?.roll == film.controls
        let hasDescriptors = measureFrame != nil || frames.allSatisfy { analyses[$0.url] == nil || descriptors[$0.url] != nil }
        if method.usesDetailPrior, manualRestoreTask == nil, !frames.isEmpty, frames.allSatisfy(isMeasured),
           hasDescriptors {
            if method == .detail, perFrameOnly || frames.count <= 64 {
                let (input, failed, stamps) = autoInputs(frames, film: film)
                let snapshot = Self.autoSnapshot(frames: frames, input: input, failed: failed, stamps: stamps, film: film)
                publish(AutoDecisions.decide(snapshot), keeping: true)
                return
            }
            if method == .hybrid, frames.count <= 64 {
                let (input, failed, stamps) = autoInputs(frames, film: film)
                let snapshot = Self.autoSnapshot(frames: frames, input: input, failed: failed, stamps: stamps, film: film)
                if let kept = decidedLinks, kept.fingerprint == AutoDecisions.linksFingerprint(of: snapshot) {
                    publish(AutoDecisions.decide(snapshot, links: kept.links), keeping: true)
                    return
                }
            }
        }
        unsettle()
    }

    func autoFilmSettings(for frames: [Frame], stock: Stock) -> AutoFilmSettings {
        let frameStockDigests = autoStockDigests(frames)
        let frameStocks = Dictionary(uniqueKeysWithValues: frames.compactMap { frame in
            frameStockDigests[frame.url].flatMap { _ in self.stock(for: frame).map { (frame.url, $0) } }
        })
        return AutoFilmSettings(stock: stock, stockDigest: stockDigests[stockIndex], controls: controls,
                                overrides: overrides, frameStocks: frameStocks, frameStockDigests: frameStockDigests)
    }

    var sceneColorLockedEdits: Set<URL> {
        Set(manualEdits.keys).union(heldManualEdits.keys).union(manualErrors.keys).union(manualPreparationErrors.keys)
    }

    private func autoStockDigests(_ frames: [Frame]) -> [URL: String] {
        Dictionary(uniqueKeysWithValues: frames.compactMap { frame in
            let index = stockIndex(for: frame)
            return index == stockIndex ? nil : (frame.url, stockDigests[index])
        })
    }
}
