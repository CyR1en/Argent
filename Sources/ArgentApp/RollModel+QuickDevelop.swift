import ArgentCore
import ArgentRoll
import Foundation

struct QuickDevelop: Equatable {
    let id = UUID()
    let frames: [URL]
    var output: OutputSettings
    var folder: DevelopFolder

    static func == (left: Self, right: Self) -> Bool {
        left.frames == right.frames && left.output == right.output && left.folder == right.folder
    }
}

struct QuickDevelopGrain: Equatable {
    var own: OutputSettings.Grain?
    var note: String
}

extension RollModel {
    var developAsksSettings: Bool { workspacePage == .roll }

    func developTitle(_ title: String) -> String { developAsksSettings ? title + "…" : title }

    func askToDevelop(_ frames: [Frame]) {
        guard workspacePage == .roll || workspacePage == .develop, canDevelop(frames) else { return }
        guard developAsksSettings else {
            developNow(frames)
            return
        }
        quickDevelop = QuickDevelop(frames: frames.map(\.url), output: output, folder: developFolder)
    }

    var quickDevelopFrames: [Frame] { quickDevelop.map { framesToDevelop($0.frames) } ?? [] }

    func quickDevelopGrain(for frames: [Frame]) -> QuickDevelopGrain? {
        let own = frames.compactMap { frameControls($0).grain }
        guard let first = own.first else { return nil }
        if frames.count == 1 { return QuickDevelopGrain(own: first, note: "This frame's own grain, from its film settings.") }
        let keep = own.count == frames.count ? "each of these frames keeps its own"
            : own.count == 1 ? "1 of these frames keeps its own" : "\(own.count) of these frames keep their own"
        return QuickDevelopGrain(own: nil, note: "Sets the roll's grain; \(keep).")
    }

    var canConfirmQuickDevelop: Bool {
        guard let asked = quickDevelop else { return false }
        return isDevelopEntryAvailable(confirming: asked.id) && canPrepareDevelop && asked.folder.destination != nil
            && !asked.frames.isEmpty && quickDevelopFrames.count == asked.frames.count
    }

    func confirmQuickDevelop(id: UUID? = nil) {
        guard let asked = quickDevelop, id == nil || asked.id == id, canConfirmQuickDevelop else { return }
        let frames = quickDevelopFrames
        quickDevelop = nil
        if asked.output != output { output = asked.output }
        developFolder = asked.folder
        developNow(frames)
    }

    func cancelQuickDevelop(id: UUID? = nil) {
        guard let asked = quickDevelop, id == nil || asked.id == id else { return }
        quickDevelop = nil
    }

    private func developNow(_ frames: [Frame]) {
        if frames.count > 1 { developFrames(frames) } else { frames.first.map(developFrame) }
    }
}
