import ArgentRoll
import Foundation

enum AdjustSaveStatus: Equatable {
    case unadjusted
    case saving
    case saved
    case failed(String)
}

enum AdjustActionText {
    static func compare(from origin: AutomaticBaseline.Origin) -> String {
        origin == .original ? "Compare to Original" : "Compare to Auto"
    }
}

extension RollModel {
    func adjustSaveStatus(for frame: Frame) -> AdjustSaveStatus {
        if manualSaveFailed { return .failed(manualSaveMessage ?? "Could not save adjustments.") }
        if maskSeedUnsaved.contains(frame.url) {
            return .failed(maskSeedIssue(for: frame) ?? missingPatchIssue(for: frame)
                           ?? "This frame’s adjustments are not saved: a mask’s selection is missing.")
        }
        if manualSaveMessage != nil { return .saving }
        return hasManualAdjustments(frame) || heldManualEdits[frame.url] != nil ? .saved : .unadjusted
    }

    func adjustPreparation(for frame: Frame) -> String? {
        guard manualIssue(for: frame) == nil, !canAdjust(frame) else { return nil }
        if startingPoint(for: frame) == .original { return "Preparing Original…" }
        return isBalanced || hasManualAdjustments(frame) ? "Preparing Auto…" : "Balancing roll…"
    }
}
