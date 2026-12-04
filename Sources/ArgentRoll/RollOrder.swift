import Foundation

extension RollScanner {
    /// `frames` in a roll's order, as `scan` orders them (`capturedBefore`, each frame at its base's time and file), and
    /// numbered again from 0: what an open roll is after frames arrive in it without the folder being read again
    /// (`RollModel.replaceFrames`).
    public static func inRollOrder(_ frames: [Frame]) -> [Frame] {
        frames.sorted { capturedBefore($0.baseURL, at: $0.info.captureDate, $1.baseURL, at: $1.info.captureDate) }
            .enumerated().map { $0.element.renumbered($0.offset) }
    }
}
