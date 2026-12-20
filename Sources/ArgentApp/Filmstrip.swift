import ArgentCore
import ArgentRoll
import SwiftUI

struct FilmstripDock: View {
    @Environment(RollModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            GeometryReader { geometry in
                if geometry.size.width > 0 {
                    Filmstrip(room: geometry.size.width, frames: model.shownFrames, selection: model.selection)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if let frame = model.shownFrame {
                FlagToggle(frame: frame)
                    .fixedSize()
            }
        }
        .frame(height: 40)
    }
}

struct FilmstripWindow: Equatable {
    var count: Int
    var slots: Int

    static let thumbnail: CGFloat = 48
    static let gap: CGFloat = 4
    static let inset: CGFloat = 3
    static var pitch: CGFloat { thumbnail + gap }

    static func slots(fitting width: CGFloat) -> Int {
        max(1, Int(((width - 2 * inset + gap) / pitch).rounded(.down)))
    }

    var width: CGFloat {
        let shown = CGFloat(max(1, min(slots, count)))
        return shown * Self.pitch - Self.gap + 2 * Self.inset
    }

    var contentWidth: CGFloat { CGFloat(max(1, count)) * Self.pitch - Self.gap + 2 * Self.inset }

    func shownWidth(in room: CGFloat) -> CGFloat { min(max(room, 0), contentWidth) }

    func first(showing selected: Int, from first: Int?) -> Int {
        let last = max(0, count - slots)
        guard count > 0 else { return 0 }
        let selected = min(max(selected, 0), count - 1)
        guard let first else { return min(max(selected - (slots - 1) / 2, 0), last) }
        let margin = slots >= 5 ? 1 : 0
        var target = min(max(first, 0), last)
        if selected < target + margin { target = selected - margin }
        if selected > target + slots - 1 - margin { target = selected - slots + 1 + margin }
        return min(max(target, 0), last)
    }

    func scrollOffset(showing selected: Int, from offset: CGFloat?, in room: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        let selected = min(max(selected, 0), count - 1)
        let shown = shownWidth(in: room)
        let limit = max(0, contentWidth - shown)
        let current = offset.map { Int(($0 / Self.pitch).rounded()) }
        let first = first(showing: selected, from: current)
        var target = CGFloat(first) * Self.pitch
        if let offset, first == current {
            let leading = CGFloat(selected) * Self.pitch
            let trailing = leading + Self.thumbnail + 2 * Self.inset
            target = offset
            if leading < offset { target = leading }
            else if trailing > offset + shown { target = trailing - shown }
        }
        return min(max(target, 0), limit)
    }

    static func index(of selected: Frame.ID?, in frames: [Frame]) -> Int? {
        guard let selected, !frames.isEmpty else { return nil }
        if let index = frames.firstIndex(where: { $0.id == selected }) { return index }
        return frames.firstIndex(where: { $0.id > selected }) ?? frames.count - 1
    }
}

private struct Filmstrip: View {
    let room: CGFloat
    let frames: [Frame]
    let selection: Frame.ID?
    let window: FilmstripWindow
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var position: ScrollPosition
    @State private var offset: CGFloat

    init(room: CGFloat, frames: [Frame], selection: Frame.ID?) {
        self.room = room
        self.frames = frames
        self.selection = selection
        let window = FilmstripWindow(count: frames.count, slots: FilmstripWindow.slots(fitting: room))
        self.window = window
        let index = FilmstripWindow.index(of: selection, in: frames) ?? 0
        let start = window.scrollOffset(showing: index, from: nil, in: room)
        _position = State(initialValue: ScrollPosition(x: start))
        _offset = State(initialValue: start)
    }

    var body: some View {
        let hasStocks = model.films != nil
        ScrollView(.horizontal) {
            LazyHStack(spacing: FilmstripWindow.gap) {
                ForEach(Array(frames.enumerated()), id: \.element.id) { index, frame in
                    FilmstripThumbnail(frame: frame, stock: hasStocks ? model.workspaceStockIndex(for: frame) : nil, number: index + 1, position: "\(index + 1) of \(frames.count)",
                                       isOpen: frame.id == selection)
                }
            }
            .padding(.horizontal, FilmstripWindow.inset)
            .frame(height: FilmstripWindow.thumbnail * 2 / 3 + 2 * FilmstripWindow.inset)
            .overlay(alignment: .topLeading) {
                if let open = frames.firstIndex(where: { $0.id == selection }) {
                    RoundedRectangle(cornerRadius: Metrics.cornerRadius + 2, style: .continuous)
                        .strokeBorder(Graphite.dockAccent, lineWidth: 1.5)
                        .frame(width: FilmstripWindow.thumbnail + 4, height: FilmstripWindow.thumbnail * 2 / 3 + 4)
                        .offset(x: FilmstripWindow.inset + CGFloat(open) * FilmstripWindow.pitch - 2, y: FilmstripWindow.inset - 2)
                        .animation(reduceMotion ? nil : Graphite.Motion.glide, value: open)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .scrollIndicators(.never)
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, x in offset = x }
        .frame(width: window.shownWidth(in: room))
        .mask { edgeFade(window) }
        .opacity(frames.isEmpty ? 0 : 1)
        .onChange(of: selection) { follow(animated: true) }
        .onChange(of: room) { follow(animated: false) }
        .onChange(of: frames.map(\.id)) { follow(animated: false) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Filmstrip")
    }

    private func edgeFade(_ window: FilmstripWindow) -> some View {
        let fade: CGFloat = 8
        let shown = window.shownWidth(in: room)
        let leading = offset > 1, trailing = offset < window.contentWidth - shown - 1
        return HStack(spacing: 0) {
            LinearGradient(colors: [leading ? .clear : .black, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: fade)
            Color.black
            LinearGradient(colors: [.black, trailing ? .clear : .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: fade)
        }
    }

    private func follow(animated: Bool) {
        guard let selected = FilmstripWindow.index(of: selection, in: frames) else { return }
        let target = window.scrollOffset(showing: selected, from: offset, in: room)
        guard abs(target - offset) > 0.5 else { return }
        let animation = animated && !reduceMotion ? Graphite.Motion.spring(0.38, 0.9) : nil
        withAnimation(animation) { position.scrollTo(x: target) }
    }
}

private struct FilmstripThumbnail: View {
    let frame: Frame
    let stock: Int?
    let number: Int
    let position: String
    let isOpen: Bool
    @Environment(RollModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isMenuShown = false
    @State private var menuAnchor = ContextMenuAnchor()

    private func open() {
        let shown = model.shownFrames
        if let from = shown.firstIndex(where: { $0.id == model.selection }),
           let to = shown.firstIndex(where: { $0.id == frame.id }) {
            model.moveSelection(by: to - from)
        } else {
            model.selection = frame.id
        }
    }

    private var ringColor: Color {
        if isMenuShown { return Graphite.dockAccent }
        return contrast == .increased ? Graphite.strongBorder : Graphite.secondaryText.opacity(0.6)
    }

    private var picture: some View {
        FrameCell(frame: frame, width: FilmstripWindow.thumbnail, stock: stock, priority: .low)
            .overlay(alignment: .bottomLeading) {
                Text(verbatim: String(format: "%02d", number))
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1)
                    .background(Color.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 2))
                    .padding(2)
                    .accessibilityHidden(true)
            }
    }

    @ViewBuilder private func mergedMark(insets: (horizontal: CGFloat, vertical: CGFloat)) -> some View {
        if frame.isMerged {
            MergedFrameTile()
                .padding(.trailing, 3 + insets.horizontal)
                .padding(.top, 3 + insets.vertical)
        }
    }

    private func accessibilityText(hasOwn: Bool, isFlagged: Bool) -> String {
        var text = "\(frame.name), \(position)"
        if let merge = frame.merge { text += ", merged frame of \(merge.members.count)" }
        text += model.hasManualAdjustments(frame) ? ", manually adjusted" : hasOwn ? ", own settings" : ""
        return text + (isFlagged ? ", flagged" : "")
    }

    private func thumbnail(hasOwn: Bool, isFlagged: Bool) -> some View {
        let insets = FrameAspect.wellInsets(aspectRatio: FrameAspect.ratio(for: frame, geometry: model.manualAdjustments(for: frame).geometry),
                                           wellWidth: FilmstripWindow.thumbnail)
        let ring = RoundedRectangle(cornerRadius: Metrics.cornerRadius + 2, style: .continuous)
        return picture
            .overlay(alignment: .bottomTrailing) {
                if hasOwn {
                    Circle().fill(Graphite.dockAccent)
                        .frame(width: 4, height: 4)
                        .overlay { Circle().strokeBorder(Color.black.opacity(0.45), lineWidth: 1).padding(-1) }
                        .padding(3)
                }
            }
            .overlay(alignment: .topLeading) {
                if isFlagged {
                    FlagBadge(side: 9)
                        .padding(.leading, 3 + insets.horizontal)
                        .padding(.top, 3 + insets.vertical)
                        .transition(.lands)
                }
            }
            .overlay(alignment: .topTrailing) { mergedMark(insets: insets) }
            .overlay {
                ring.strokeBorder(ringColor, lineWidth: 1)
                    .padding(-2)
                    .opacity(!isOpen && (isHovered || isMenuShown) ? 1 : 0)
            }
    }

    var body: some View {
        let isFlagged = model.isFlagged(frame), hasOwn = model.hasFrameEdits(frame)
        Button { open() } label: {
            thumbnail(hasOwn: hasOwn, isFlagged: isFlagged)
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : Graphite.Motion.land, value: isFlagged)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .overlay {
            ContextMenuArea(entries: { FrameMenu.entries(for: frame, on: .filmstrip, model: model) },
                            isOpen: { isMenuShown = $0 }, anchor: menuAnchor)
        }
        .onHover { isHovered = $0 }
        .help(frame.name)
        .accessibilityLabel(accessibilityText(hasOwn: hasOwn, isFlagged: isFlagged))
        .accessibilityAddTraits(isOpen ? [.isSelected, .isImage] : .isImage)
        .accessibilityHint(isOpen ? "" : "Opens this frame.")
        .accessibilityAction(named: isFlagged ? "Unflag" : "Flag") { model.toggleFlag(frame) }
        .accessibilityAction(named: "Copy Adjustments") { model.copyAdjustmentsByAction(from: frame) }
        .accessibilityAction(named: "Paste Adjustments") { model.pasteAdjustmentsByAction(to: frame) }
        .accessibilityAction(.showMenu) { menuAnchor.open() }
    }
}

private struct FlagToggle: View {
    let frame: Frame
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isFlagged = model.isFlagged(frame)
        Button { model.toggleFlag(frame) } label: {
            Image(systemName: isFlagged ? "flag.fill" : "flag")
                .font(.system(size: 14, weight: .light))
                .foregroundStyle(isFlagged ? Graphite.dockAccent : Graphite.text)
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .symbolEffect(.bounce, options: .nonRepeating, value: reduceMotion ? false : isFlagged)
                .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isFlagged)
                .id(frame.id)
                .frame(width: 14)
        }
        .buttonStyle(.graphite(.quiet, size: .small))
        .disabled(!model.canFlag(frame))
        .help(isFlagged ? "Unflag this frame. F." : "Flag this frame, to develop it with the flagged frames. F.")
        .accessibilityLabel(isFlagged ? "Unflag" : "Flag")
    }
}
