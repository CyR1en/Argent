import ArgentRoll
import Foundation

extension RollModel {
    enum OpenRollHero: Equatable {
        case dropTargeted, reading, ready
    }

    var openRollHero: OpenRollHero {
        if isDropTargeted { return .dropTargeted }
        if isScanning { return .reading }
        return .ready
    }

    var openRollMessageHint: String? {
        guard message != nil, roll == nil else { return nil }
        return "Choose another folder, or drop one here."
    }

    var rollNoticeMessage: String? {
        roll == nil ? nil : message
    }

    var unreadableNotice: String? {
        guard let unreadable = roll?.unreadable, !unreadable.isEmpty, unreadable != dismissedUnreadable else { return nil }
        return unreadable.count == 1 ? "1 raw file could not be read" : "\(unreadable.count) raw files could not be read"
    }

    func dismissUnreadableNotice() {
        dismissedUnreadable = roll?.unreadable
    }

    var canOpenOfferedCard: Bool { offeredCard != nil && !isDeveloping }

    static func framesText(_ count: Int) -> String {
        count == 1 ? "1 frame" : "\(count) frames"
    }

    static func framesTitle(_ count: Int) -> String {
        count == 1 ? "1 Frame" : "\(count) Frames"
    }
}

#if DEBUG
extension RollModel {
    private static var pendingOpenRollDebug: Set<String>? = ProcessInfo.processInfo.environment["ARGENT_DEBUG_OPEN_ROLL"]
        .map { Set($0.split(separator: ",").map(String.init)) }

    func applyOpenRollDebugStates() {
        guard var pending = Self.pendingOpenRollDebug, !pending.isEmpty else { return }
        if pending.remove("card") != nil {
            cards.append(Card(volume: URL(fileURLWithPath: "/Volumes/UNTITLED", isDirectory: true), name: "Untitled", rawCount: 214))
        }
        if pending.remove("drop") != nil { isDropTargeted = true }
        if pending.remove("read") != nil { holdReadingForDebug() }
        if roll != nil, pending.remove("page") != nil { showWorkspacePage(.rolls) }
        Self.pendingOpenRollDebug = pending
    }
}
#endif
