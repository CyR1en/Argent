import ArgentRoll
import SwiftUI

struct NoticeStack: View {
    @Binding var height: CGFloat
    private let knock = AgentKnock.shared
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let sheetRowHeight = SheetFilterBar.height
    static let splitTagsHeight: CGFloat = 40

    var body: some View {
        VStack(spacing: Graphite.Metric.s - 2) {
            staying
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            if let notice = model.clipboardNotice {
                ClipboardNoticeView(notice: notice)
                    .transition(.dropsIn)
            }
        }
        .frame(maxWidth: 560)
        .padding(.horizontal, Graphite.Metric.edge)
        .padding(.top, model.isFrameOpen ? (model.isSplitComparing ? Self.splitTagsHeight : 0) : Self.sheetRowHeight)
        .animation(reduceMotion ? nil : (model.isScanning ? Graphite.Motion.arrive : Graphite.Motion.quick), value: model.isScanning)
        .animation(reduceMotion ? nil : (knock.offer == .shown ? Graphite.Motion.arrive : Graphite.Motion.quick), value: knock.offer)
        .animation(reduceMotion ? nil : (model.unreadableNotice != nil ? Graphite.Motion.arrive : Graphite.Motion.quick),
                   value: model.unreadableNotice)
        .animation(reduceMotion ? nil : (model.missingStockNotice != nil ? Graphite.Motion.arrive : Graphite.Motion.quick),
                   value: model.missingStockNotice)
        .animation(reduceMotion ? nil : Graphite.Motion.arrive, value: model.brokenMergeNotices.map(\.key))
        .animation(reduceMotion ? nil : (model.bracketNotice != nil ? Graphite.Motion.arrive : Graphite.Motion.quick),
                   value: model.bracketNotice?.line)
        .animation(reduceMotion ? nil : (model.clipboardNotice != nil ? Graphite.Motion.arrive : Graphite.Motion.quick),
                   value: model.clipboardNotice?.phase)
        #if DEBUG
        .onAppear { model.applyOpenRollDebugStates() }
        #endif
    }

    private var staying: some View {
        VStack(spacing: Graphite.Metric.s - 2) {
            if model.isScanning {
                Notice(symbol: nil, text: "Reading the roll…") { EmptyView() }
                    .transition(.dropsIn)
            }
            if let card = model.offeredCard {
                CardOfferNotice(card: card)
                    .transition(.dropsIn)
            }
            if knock.offer == .shown {
                AgentKnockNotice()
                    .transition(.dropsIn)
            }
            if let message = model.rollNoticeMessage {
                MessageNotice(message: message)
                    .transition(.dropsIn)
            }
            if let line = model.unreadableNotice {
                UnreadableNotice(line: line)
                    .transition(.dropsIn)
            }
            if let line = model.missingStockNotice {
                MissingStockNotice(line: line)
                    .transition(.dropsIn)
            }
            ForEach(model.brokenMergeNotices, id: \.key) { broken in
                BrokenMergeNotice(broken: broken)
                    .transition(.dropsIn)
            }
            if let offer = model.bracketNotice {
                BracketOfferNotice(line: offer.line, frames: offer.frames)
                    .transition(.dropsIn)
            }
        }
    }
}

struct Notice<Actions: View>: View {
    let symbol: String?
    let text: String
    var secondary: String?
    var truncation: Text.TruncationMode = .tail
    var lineLimit = 1
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: Graphite.Metric.m - 2) {
            Group {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 14, weight: .light))
                        .foregroundStyle(Graphite.secondaryText)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 18)
            .accessibilityHidden(true)
            line
                .font(Graphite.Typeface.label)
                .lineLimit(lineLimit)
                .truncationMode(truncation)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
                .help(text + (secondary.map { " · \($0)" } ?? ""))
            HStack(spacing: Graphite.Metric.xs) { actions }
                .fixedSize()
        }
        .padding(.leading, Graphite.Metric.m)
        .padding(.trailing, Graphite.Metric.xs + 2)
        .frame(minHeight: 38)
        .graphiteFloating(cornerRadius: 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(text + (secondary.map { ", \($0)" } ?? ""))
    }

    private var line: Text {
        guard let secondary else { return Text(verbatim: text).foregroundStyle(Graphite.text) }
        let first = Text(verbatim: text).foregroundStyle(Graphite.text)
        let second = Text(verbatim: " · \(secondary)").foregroundStyle(Graphite.secondaryText)
        return Text("\(first)\(second)")
    }
}

private struct ClipboardNoticeView: View {
    let notice: ClipboardNotice
    @Environment(RollModel.self) private var model
    @State private var isDetailsShown = false
    @State private var isHovered = false

    var body: some View {
        let offer = model.mergeNoticeOffer
        Notice(symbol: notice.symbol, text: notice.text, truncation: .middle) {
            if offer?.separates != nil {
                Button("Separate") { model.separateFromNotice() }
                    .buttonStyle(.graphite(.quiet, size: .small))
                    .help("Make the merged frame’s RAW files frames of their own again")
            }
            ForEach(notice.actions, id: \.self) { action in
                switch action {
                case .undo:
                    Button("Undo") { model.undoPasteFromNotice() }
                        .buttonStyle(.graphite(.quiet, size: .small))
                        .help("Undo the paste. Command-Z.")
                case .details:
                    Button("Details") { isDetailsShown.toggle() }
                        .buttonStyle(.graphite(.quiet, size: .small))
                        .help(notice.detailsHelp)
                        .popover(isPresented: $isDetailsShown, arrowEdge: .bottom) {
                            ClipboardNoticeDetails(title: notice.detailsTitle, lines: notice.details, entries: notice.detailEntries)
                        }
                case .close:
                    if notice.isWaiting {
                        CloseButton(help: "Stop this paste") { model.stopPaste() }
                    } else if notice.kind == .working, offer?.stopsMerge == true {
                        CloseButton(help: "Stop merging") { model.stopMerging() }
                    } else if notice.kind == .working {
                        EmptyView()
                    } else {
                        CloseButton(help: "Hide this") { model.dismissClipboardNotice() }
                    }
                }
            }
        }
        .onHover { isHovered = $0 }
        .onChange(of: isHovered || isDetailsShown) { _, holds in model.holdClipboardNotice(holds) }
    }
}

private struct ClipboardNoticeDetails: View {
    let title: String
    let lines: [String]
    let entries: [ClipboardNotice.Detail]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: title)
                    .font(Graphite.Typeface.sectionTitle)
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .font(Graphite.Typeface.label)
                }
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: entry.title)
                            .font(Graphite.Typeface.label)
                            .fontWeight(.medium)
                        ForEach(Array(entry.secondaryLines.enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line)
                                .font(Graphite.Typeface.small)
                                .foregroundStyle(Graphite.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .frame(maxHeight: 320)
        .fixedSize(horizontal: false, vertical: true)
        .padding(16)
        .frame(width: 440)
        .foregroundStyle(Graphite.text)
    }
}

extension ClipboardNotice {
    enum Action: Hashable {
        case undo, details, close
    }

    var actions: [Action] {
        (offersUndo ? [.undo] : []) + (plainDetails.isEmpty ? [] : [.details]) + [.close]
    }

    var symbol: String? {
        switch kind {
        case .copied: "doc.on.doc"
        case .pasting: nil
        case .pasted(_, let skipped): skipped > 0 ? "exclamationmark.triangle" : "doc.on.clipboard"
        case .failed: "exclamationmark.triangle"
        case .working: nil
        case .done(let symbol): symbol
        }
    }

    var isWaiting: Bool {
        if case .pasting = kind { return true }
        return false
    }

    var phase: Kind {
        if case .pasting = kind { return .pasting(done: 0, of: 0) }
        return kind
    }
}

private struct UnreadableNotice: View {
    let line: String
    @Environment(RollModel.self) private var model
    @State private var isDetailsShown = false

    var body: some View {
        Notice(symbol: "exclamationmark.triangle", text: line) {
            Button("Details") { isDetailsShown.toggle() }
                .buttonStyle(.graphite(.quiet, size: .small))
                .help("The files that could not be read, and why they are left out")
                .popover(isPresented: $isDetailsShown, arrowEdge: .bottom) { IssueDetails() }
            CloseButton(help: "Hide this for these files") { model.dismissUnreadableNotice() }
        }
    }
}

private struct MissingStockNotice: View {
    let line: String
    @Environment(RollModel.self) private var model
    @State private var isDetailsShown = false

    var body: some View {
        Notice(symbol: "exclamationmark.triangle", text: line) {
            Button("Details") { isDetailsShown.toggle() }
                .buttonStyle(.graphite(.quiet, size: .small))
                .help("Which stocks are missing and how this roll is being previewed")
                .popover(isPresented: $isDetailsShown, arrowEdge: .bottom) { IssueDetails() }
            CloseButton(help: "Hide this notice") { model.isMissingStockNoticeDismissed = true }
        }
    }
}

private struct BracketOfferNotice: View {
    let line: String
    let frames: String
    @Environment(RollModel.self) private var model

    var body: some View {
        Notice(symbol: "rectangle.stack", text: line, secondary: frames) {
            Button("Not now") { model.declineBrackets() }
                .buttonStyle(.graphite(.quiet, size: .small))
                .help("Hide this for these brackets. Roll > Merge Brackets… still merges them.")
            let refusal = model.mergeBracketsRefusal
            Button("Merge…") { model.beginMergeBrackets() }
                .buttonStyle(.graphite(.secondary, size: .small))
                .disabled(refusal != nil)
                .help(refusal ?? "Merge each bracket into one frame. The RAW files stay in the roll.")
        }
    }
}

private struct BrokenMergeNotice: View {
    let broken: BrokenMerge
    @Environment(RollModel.self) private var model
    @State private var isDetailsShown = false

    var body: some View {
        Notice(symbol: "exclamationmark.triangle", text: broken.line, truncation: .middle) {
            Button("Details") { isDetailsShown.toggle() }
                .buttonStyle(.graphite(.quiet, size: .small))
                .help("Why the merged frame cannot be shown, and what brings it back")
                .popover(isPresented: $isDetailsShown, arrowEdge: .bottom) {
                    ClipboardNoticeDetails(title: broken.name, lines: RollModel.brokenMergeDetails(broken), entries: [])
                }
            CloseButton(help: "Hide this") { model.dismissBrokenMerge(broken) }
        }
    }
}

extension BrokenMerge {
    var key: String { RollModel.brokenMergeKey(self) }
}
