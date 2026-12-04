import ArgentRoll
import Foundation

extension RollModel {
    func canMatchSceneColor(_ frames: [Frame]) -> Bool {
        guard frames.count >= 2, isBalanced, canStartDevelop, manualRestoreTask == nil, let roll,
              controls.labBalance.base == .auto, missingRollStockID == nil,
              let stock = currentStock, SceneColorSelection.compatibleStock(stock),
              frames.allSatisfy({ manualLoaded.contains($0.url) && analysis(for: $0) != nil }) else { return false }
        let incompatible = overrides.compactMap { url, own in
            own.stock == nil && own.ratedAt == nil && own.labBalance == nil ? nil : url
        }
        return SceneColorSelection.canMatch(Set(frames.map(\.url)), in: roll.frames, analyses: analyses,
                                            excluding: sceneColorLockedEdits.union(incompatible))
    }

    func canClearSceneColorMatch(_ frames: [Frame]) -> Bool {
        canStartDevelop && frames.contains { frameControls($0).sceneColorMatch != nil }
    }

    @discardableResult
    func matchSceneColor(_ frames: [Frame]) -> Task<Void, Never>? {
        guard canMatchSceneColor(frames), let decision = autoDecision, let stock = currentStock, let films else { return nil }
        let session = manualGeneration, rollControls = controls, digest = stockDigests[stockIndex]
        let sources = measuredFrom
        let evidence = SequenceAims.Input(frames: frames, analyses: analyses, descriptors: descriptors, stock: stock, controls: rollControls)
        return Task {
            do {
                let verified = try await Task.detached(priority: .userInitiated) { () -> [URL: SourceDigests.Verified]? in
                    guard !SceneColorSelection.hasLightingConflict(evidence, aims: decision.aims) else { return nil }
                    return try Dictionary(uniqueKeysWithValues: frames.map { ($0.url, try SourceDigests.shared.digest(of: $0.url)) })
                }.value
                guard manualGeneration == session, controls == rollControls, autoDecision?.revision == decision.revision,
                      stockDigests[safe: stockIndex] == digest, canMatchSceneColor(frames) else { return }
                guard let verified else {
                    message = "These frames show different light in matching areas."
                    announce("Scene color was not matched")
                    return
                }
                guard frames.allSatisfy({ verified[$0.url]?.source == sources[$0.url]
                          && sources[$0.url] == SourceStamp.of($0.url) }) else { return }
                let decoders = Dictionary(uniqueKeysWithValues: frames.map { ($0.url, films.decoderChoices.decoderVersion(for: $0.url)) })
                guard let matches = SceneColorSelection.matches(frames, aims: decision.aims, stockDigest: digest,
                    ratedAt: controls.ratedAt, rawSHA256: verified.mapValues(\.sha256), decoderVersions: decoders) else { return }
                for (url, source) in verified { manualReadySources[url] = source }
                setSceneColor(matches, on: frames, actionName: "Match Scene Color")
                announce("Matched scene color for \(Self.framesTitle(frames.count))")
            } catch {
                guard manualGeneration == session else { return }
                message = "Could not match scene color: \(error.localizedDescription)"
            }
        }
    }

    func clearSceneColorMatch(_ frames: [Frame]) {
        guard canClearSceneColorMatch(frames) else { return }
        setSceneColor([:], on: frames, actionName: "Clear Scene Color Match")
    }

    private func setSceneColor(_ matches: [URL: SceneColorSelection], on frames: [Frame], actionName: String) {
        let changed = frames.filter { frameControls($0).sceneColorMatch != matches[$0.url] }
        guard !changed.isEmpty else { return }
        if case .frame(let url) = halationAdjusting, changed.contains(where: { $0.url == url }) {
            suspendHalationAdjusting(writing: true)
        }
        let light = withClosedManualUndoGroup {
            let light = endGestures(on: changed, resumingLight: false)
            registerPasteUndo(changed.map(pasteUndoState), actionName: actionName, reveal: false)
            var own = overrides
            for frame in changed {
                var controls = frameControls(frame)
                controls.sceneColorMatch = matches[frame.url]
                own[frame.url] = controls.isEmpty ? nil : controls
            }
            let saved = writeOverrides(own)
            for frame in changed { savePasted(frame, choicesSaved: saved) }
            return light
        }
        resumeLightAdjusting(on: light)
    }
}
