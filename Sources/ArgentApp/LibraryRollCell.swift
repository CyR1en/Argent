import ArgentRoll
import SwiftUI

@MainActor enum LibraryRollMenu {
    static func entries(for roll: BookmarkStore.LibraryRoll, model: RollModel,
                        present: @escaping (RollPresentation) -> Void) -> [MenuEntry] {
        let id = roll.id
        let offline = model.unavailableRolls.contains(id)
        let open = model.openLibraryRoll?.id == id
        let previews = model.rollCovers[id]?.isEmpty == false
        return MenuEntry.sections([
            [
                .action("roll.open", open ? "Back to Roll" : offline ? "Check Connection" : "Open") {
                    model.openLibraryRoll(id: id) { present(.offline(id)) }
                },
                .action("roll.preview", "Quick Look", chord: KeyChord(" "), isEnabled: previews) {
                    present(.preview(id, index: 0))
                },
            ],
            [
                .action("roll.info", "Roll Info") { present(.info(id)) },
                .action("roll.showInFinder", "Show in Finder", isEnabled: !offline) { model.showLibraryRollInFinder(id: id) },
                .action("roll.rename", "Rename…") { model.renamingRoll = id },
            ],
            [.action("roll.remove", "Remove from Rolls…", isDestructive: true) { present(.remove(id)) }],
        ])
    }
}

struct LibraryRollCell: View {
    let roll: BookmarkStore.LibraryRoll
    let layout: RollsLayout
    let metrics: RollsMetrics
    let isOpen: Bool
    let searchFocused: Bool
    let present: (RollPresentation) -> Void
    @Environment(RollModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool
    @State private var overRow = false
    @State private var overMenu = false
    @State private var hovered: Int?

    private var offline: Bool { model.unavailableRolls.contains(roll.id) }
    private var covers: [CGImage]? { model.rollCovers[roll.id] }
    private var frameCount: String { roll.framesShown.map(RollModel.framesText) ?? "Not read yet" }
    private var canPreview: Bool { covers?.isEmpty == false }
    private var canAct: Bool { !model.isSheetShown && !model.isImportSourceShown && model.renamingRoll == nil }

    private func openRoll() {
        model.openLibraryRoll(id: roll.id) { present(.offline(roll.id)) }
    }

    var body: some View {
        Group {
            switch layout {
            case .filmstrips: strip
            case .covers: cover
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { openRoll() }
        .onHover { inside in
            overRow = inside
            if !inside { hovered = nil }
        }
        .onChange(of: layout) { hovered = nil }
        .onChange(of: metrics.width) { hovered = nil }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: 10).strokeBorder(RollsStyle.accent, lineWidth: 2)
                    .padding(-6)
                    .allowsHitTesting(false)
            }
        }
        .onKeyPress(.return) {
            guard canAct else { return .ignored }
            openRoll()
            return .handled
        }
        .onKeyPress(.space) {
            guard canAct, canPreview else { return .ignored }
            peek(hovered ?? 0)
            return .handled
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
            guard canAct, layout == .covers, let count = covers?.count, count > 1 else { return .ignored }
            hovered = ((hovered ?? 0) + count + (key.key == .leftArrow ? -1 : 1)) % count
            return .handled
        }
        .background {
            if overRow && !focused && !searchFocused && canPreview && canAct {
                Button("Quick Look") { peek(hovered ?? 0) }
                    .keyboardShortcut(.space, modifiers: [])
                    .hidden()
            }
        }
        .contextMenu(entries: menu)
        .help(offline ? RollModel.unavailableText(roll) + ". Click to try again." : roll.path)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(roll.displayName)
        .accessibilityValue([roll.dateStamp, frameCount, roll.sourceDescription, isOpen ? "Open" : nil, offline ? "Offline" : nil]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(isOpen ? "Goes back to the roll" : offline ? "Checks the connection" : "Opens the roll")
        .accessibilityAction { openRoll() }
        .accessibilityActions {
            ForEach(menu().filter { !$0.isDivider && $0.isEnabled && $0.id != "roll.open" }) { entry in
                Button(entry.title) { entry.choose() }
            }
        }
    }

    private var artwork: some View {
        LibraryArtwork(layout: layout, covers: covers, frames: roll.framesShown, slots: metrics.slots,
                       hovered: $hovered, peek: peek)
            .saturation(offline ? 0.42 : 1)
            .opacity(offline ? 0.63 : 1)
    }

    private var strip: some View {
        HStack(spacing: metrics.gutter) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: metrics.compact ? 7 : 11) {
                    Text(verbatim: roll.dateStamp.uppercased())
                        .font(.system(size: metrics.compact ? 10 : metrics.wide ? 12 : 11, weight: .medium, design: .monospaced))
                        .tracking(0.7)
                        .foregroundStyle(Graphite.tertiaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    if isOpen { openLabel.fixedSize() }
                }
                .frame(height: 16)
                .padding(.trailing, 24)
                Text(verbatim: roll.displayName)
                    .font(DisplayFace.font(size: metrics.compact ? 18.5 : min(26, max(20, metrics.width * 0.0162)), face: "SemiBold"))
                    .tracking(-0.62)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .foregroundStyle(Graphite.text)
                    .padding(.trailing, 15)
                HStack(spacing: metrics.compact ? 6 : 8) {
                    Text(verbatim: frameCount)
                        .fixedSize()
                    if offline || AppearanceSettings.shared.showsRollSources {
                        dot
                        HStack(spacing: 4) {
                            Image(systemName: offline ? "externaldrive.badge.xmark" : roll.origin == .imported ? "sdcard" : "link")
                                .font(.system(size: metrics.compact ? 10 : 12))
                            Text(verbatim: offline ? "Offline" : roll.sourceLabel)
                                .truncationMode(.middle)
                        }
                        .foregroundStyle(offline ? RollsStyle.accent : Graphite.tertiaryText)
                    }
                }
                .font(DisplayFace.font(size: metrics.smallType).monospacedDigit())
                .lineLimit(1)
                .foregroundStyle(Graphite.secondaryText)
                .padding(.top, 2)
            }
            .frame(width: metrics.meta, alignment: .leading)
            .overlay(alignment: .topTrailing) { actions.offset(x: 6, y: -6) }
            .overlay(alignment: .leading) {
                if isOpen {
                    Capsule().fill(RollsStyle.accent)
                        .frame(width: 2, height: metrics.compact ? 58 : 66)
                        .offset(x: metrics.compact ? -10 : -15)
                }
            }
            artwork.frame(height: metrics.stripHeight(edges: AppearanceSettings.shared.showsFilmEdges))
        }
    }

    private var cover: some View {
        VStack(alignment: .leading, spacing: metrics.compact ? 9 : 12) {
            artwork
                .aspectRatio(2.25, contentMode: .fit)
                .overlay {
                    if isOpen {
                        RoundedRectangle(cornerRadius: 12).stroke(RollsStyle.accent, lineWidth: contrast == .increased ? 3 : 1.5)
                            .padding(-3)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if isOpen || offline {
                        HStack(spacing: 6) {
                            if isOpen { openLabel }
                            if offline { Label("Offline", systemImage: "externaldrive.badge.xmark") }
                        }
                        .foregroundStyle(.white)
                        .font(Graphite.Typeface.small)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(.black.opacity(0.78), in: .rect(cornerRadius: 6))
                        .padding(11)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: roll.displayName)
                    .font(DisplayFace.font(size: metrics.compact ? 17.5 : 20, face: "SemiBold"))
                    .tracking(-0.5)
                    .foregroundStyle(Graphite.text)
                    .padding(.trailing, 30)
                HStack(spacing: 8) {
                    Text(verbatim: roll.dateStamp)
                    dot
                    Text(verbatim: frameCount)
                }
                .font(DisplayFace.font(size: metrics.compact ? 12 : 13).monospacedDigit())
                .foregroundStyle(Graphite.secondaryText)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topTrailing) { actions.offset(y: -2) }
        }
    }

    private var openLabel: some View {
        HStack(spacing: 5) {
            Circle().fill(RollsStyle.accent).frame(width: 6, height: 6)
            Text("Open")
                .font(DisplayFace.font(size: 12, face: "SemiBold"))
                .foregroundStyle(layout == .covers ? Color.white : RollsStyle.accent)
        }
    }

    private var dot: some View {
        Circle().fill(Graphite.tertiaryText.opacity(0.8)).frame(width: 2.5, height: 2.5)
    }

    private func menu() -> [MenuEntry] {
        LibraryRollMenu.entries(for: roll, model: model, present: present)
    }

    private var actions: some View {
        Menu {
            MenuEntries(make: menu)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(overMenu || overRow ? Graphite.text : Graphite.tertiaryText)
                .frame(width: 28, height: 28)
                .background(overMenu ? Graphite.ink(0.09) : .clear, in: Circle())
                .contentShape(Rectangle())
        }
        .graphiteMenu()
        .accessibilityLabel("Actions for \(roll.displayName)")
        .help("Roll actions")
        .onHover { overMenu = $0 }
    }

    private func peek(_ index: Int) {
        present(.preview(roll.id, index: index))
    }
}
