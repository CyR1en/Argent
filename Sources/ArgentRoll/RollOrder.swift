import Foundation

extension RollScanner {
    public static func inRollOrder(_ frames: [Frame]) -> [Frame] {
        frames.sorted { capturedBefore($0.baseURL, at: $0.info.captureDate, $1.baseURL, at: $1.info.captureDate) }
            .enumerated().map { $0.element.renumbered($0.offset) }
    }
}
