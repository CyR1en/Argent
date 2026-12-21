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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @FocusState private var focused: Bool
    @State private var overRow = false
    @State private var overMenu = false
    @State private var hovered: Int?
    @State private var rowSpot = PointerSpot()
    @State private var coverPreviews: (revision: UInt64, images: [Int: CGImage]) = (0, [:])

    private static let rowSurfaceHorizontalInset: CGFloat = 12
    private static let rowSurfaceVerticalInset: CGFloat = 8

    private var isHighlighted: Bool { overRow || focused }
    private var offline: Bool { model.unavailableRolls.contains(roll.id) }
    private var covers: [CGImage]? { model.rollCovers[roll.id] }
    private var coverRevision: UInt64 { model.coverStore.revision(for: roll.id) }
    private var displayedCovers: [CGImage]? {
        guard layout == .covers, let base = covers, !base.isEmpty else { return covers }
        let store = model.coverStore, id = roll.id, revision = coverRevision
        let current = coverPreviews.revision == revision ? coverPreviews.images : [:]
        var resolved = base
        for index in LibrarySample.mosaic(count: base.count, selected: hovered) where resolved.indices.contains(index) {
            if let high = current[index] ?? store.cachedPreview(for: id, at: index) {
                resolved[index] = high
            }
        }
        return resolved
    }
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
        .onChange(of: focused) { _, on in
            if !on && !overRow { hovered = nil }
        }
        .onChange(of: layout) {
            hovered = nil
            rowSpot.isInside = false
            if layout != .covers { coverPreviews = (coverRevision, [:]) }
        }
        .onChange(of: metrics.width) {
            hovered = nil
            rowSpot.isInside = false
        }
        .onDisappear {
            rowSpot.isInside = false
            coverPreviews = (coverRevision, [:])
        }
        .task(id: layout == .covers ? "\(roll.id.uuidString)-\(coverRevision)-\(covers?.count ?? 0)-\(hovered ?? -1)" : "strip") {
            let revision = coverRevision
            guard layout == .covers, let base = covers, !base.isEmpty else {
                coverPreviews = (revision, [:])
                return
            }
            let indices = LibrarySample.mosaic(count: base.count, selected: hovered)
            let store = model.coverStore, id = roll.id
            let existing = coverPreviews.revision == revision ? coverPreviews.images : [:]
            let missing = indices.filter { existing[$0] == nil && store.cachedPreview(for: id, at: $0) == nil }
            guard !missing.isEmpty else {
                var kept: [Int: CGImage] = [:]
                for index in indices {
                    if let cached = existing[index] ?? store.cachedPreview(for: id, at: index) { kept[index] = cached }
                }
                coverPreviews = (revision, kept)
                return
            }
            let loaded = await Task.detached(priority: .utility) {
                var images: [Int: CGImage] = [:]
                for index in missing {
                    guard !Task.isCancelled else { break }
                    if let image = store.preview(for: id, at: index) { images[index] = image }
                }
                return images
            }.value
            guard !Task.isCancelled, store.revision(for: id) == revision else { return }
            let latest = coverPreviews.revision == revision ? coverPreviews.images : [:]
            var kept: [Int: CGImage] = [:]
            for index in indices {
                if let image = loaded[index] ?? latest[index] ?? store.cachedPreview(for: id, at: index) {
                    kept[index] = image
                }
            }
            coverPreviews = (revision, kept)
        }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: overRow)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: focused)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: overMenu)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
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
        LibraryArtwork(layout: layout, covers: displayedCovers, frames: roll.framesShown, slots: metrics.slots,
                       hovered: $hovered, peek: peek, isRowHovered: isHighlighted)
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
                        .foregroundStyle(isHighlighted ? Graphite.secondaryText : Graphite.tertiaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    if isOpen { openLabel.fixedSize() }
                    Spacer(minLength: 4)
                    actions
                }
                .frame(height: 16)
                Text(verbatim: roll.displayName)
                    .font(DisplayFace.font(size: metrics.compact ? 18.5 : min(26, max(20, metrics.width * 0.0162)), face: "SemiBold"))
                    .tracking(-0.62)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .foregroundStyle(isHighlighted && Graphite.isDark ? Graphite.shellText : Graphite.text)
                HStack(spacing: 5) {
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
                        .foregroundStyle(offline ? Graphite.selection : Graphite.tertiaryText)
                    }
                }
                .font(DisplayFace.font(size: metrics.smallType).monospacedDigit())
                .lineLimit(1)
                .foregroundStyle(Graphite.secondaryText)
                .padding(.top, 2)
            }
            .frame(width: metrics.meta, alignment: .leading)
            .overlay(alignment: .leading) {
                if isOpen {
                    Capsule().fill(Graphite.selection)
                        .frame(width: 2.5, height: metrics.compact ? 58 : 66)
                        .offset(x: -8)
                }
            }
            artwork
                .frame(height: metrics.stripHeight(edges: AppearanceSettings.shared.showsFilmEdges))
                .scaleEffect(isHighlighted && !reduceMotion ? 1.007 : 1.0)
                .offset(y: isHighlighted && !reduceMotion ? -1 : 0)
                .shadow(
                    color: Color.black.opacity(isHighlighted ? (Graphite.isDark ? 0.42 : 0.14) : (Graphite.isDark ? 0.18 : 0.05)),
                    radius: isHighlighted ? 14 : 4,
                    y: isHighlighted ? 6 : 1.5
                )
                .shadow(
                    color: Color.black.opacity(isHighlighted ? (Graphite.isDark ? 0.30 : 0.08) : 0),
                    radius: isHighlighted ? 3 : 0,
                    y: isHighlighted ? 1.5 : 0
                )
                .animation(reduceMotion ? nil : Graphite.Motion.swell, value: isHighlighted)
        }
        .background { stripSurface }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                // PointerLight sits in the inset-expanded surface, whose origin is outside the row.
                rowSpot.location = CGPoint(x: point.x + Self.rowSurfaceHorizontalInset,
                                           y: point.y + Self.rowSurfaceVerticalInset)
                if !rowSpot.isInside { rowSpot.isInside = true }
            case .ended:
                rowSpot.isInside = false
            }
        }
    }

    private var stripSurface: some View {
        let rowShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return ZStack {
            ZStack {
                rowShape.fill(Graphite.ink(0.045))
                rowShape.fill(
                    LinearGradient(
                        colors: [Color.white.opacity(Graphite.isDark ? 0.055 : 0.45), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
            .shadow(color: Color.black.opacity(Graphite.isDark ? 0.22 : 0.06), radius: 10, y: 4)
            PointerLight(spot: rowSpot, shape: rowShape, reach: 180)
        }
        .padding(.horizontal, -Self.rowSurfaceHorizontalInset)
        .padding(.vertical, -Self.rowSurfaceVerticalInset)
        .opacity(isHighlighted ? 1 : 0)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHighlighted)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var cover: some View {
        VStack(alignment: .leading, spacing: metrics.compact ? 8 : 10) {
            artwork
                .aspectRatio(2.25, contentMode: .fit)
                .shadow(
                    color: Color.black.opacity(Graphite.isDark ? (isHighlighted ? 0.48 : 0.22) : (isHighlighted ? 0.18 : 0.07)),
                    radius: isHighlighted ? 18 : 4,
                    y: isHighlighted ? 8 : 1.5
                )
                .shadow(
                    color: Color.black.opacity(Graphite.isDark ? (isHighlighted ? 0.32 : 0.12) : (isHighlighted ? 0.10 : 0.04)),
                    radius: isHighlighted ? 4 : 1.5,
                    y: isHighlighted ? 2 : 0.5
                )
                .overlay(alignment: .topLeading) {
                    if isOpen || offline {
                        HStack(spacing: 6) {
                            if isOpen { openLabel }
                            if offline {
                                Label("Offline", systemImage: "externaldrive.badge.xmark")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background {
                            if reduceTransparency {
                                Capsule().fill(Color.black.opacity(0.82))
                            } else {
                                Capsule()
                                    .fill(.ultraThinMaterial)
                                    .overlay { Capsule().fill(Color.black.opacity(0.46)) }
                            }
                        }
                        .overlay {
                            Capsule().strokeBorder(Color.white.opacity(contrast == .increased ? 0.45 : 0.18), lineWidth: 0.75)
                        }
                        .shadow(color: Color.black.opacity(0.28), radius: 4, y: 1.5)
                        .padding(9)
                        .allowsHitTesting(false)
                    }
                }
                .scaleEffect(isHighlighted && !reduceMotion ? 1.016 : 1.0)
                .offset(y: isHighlighted && !reduceMotion ? -2 : 0)
                .animation(reduceMotion ? nil : Graphite.Motion.swell, value: isHighlighted)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 6) {
                    Text(verbatim: roll.displayName)
                        .font(DisplayFace.font(size: metrics.compact ? 16.5 : 18.5, face: "SemiBold"))
                        .tracking(-0.4)
                        .foregroundStyle(isHighlighted && Graphite.isDark ? Graphite.shellText : Graphite.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    actions
                }
                Text(verbatim: "\(roll.dateStamp) · \(frameCount)")
                    .font(DisplayFace.font(size: metrics.compact ? 12 : 12.5).monospacedDigit())
                    .foregroundStyle(Graphite.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var openLabel: some View {
        let dotColor: Color = (layout == .covers && !Graphite.isDark) ? .white : Graphite.selection
        return HStack(spacing: 5) {
            Circle().fill(dotColor).frame(width: 6, height: 6)
            Text("Open")
                .font(DisplayFace.font(size: 12, face: "SemiBold"))
                .foregroundStyle(layout == .covers ? Color.white : Graphite.selection)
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
                .foregroundStyle(overMenu || isHighlighted ? Graphite.text : Graphite.tertiaryText)
                .frame(width: 26, height: 26)
                .background(overMenu ? Graphite.ink(0.11) : isHighlighted ? Graphite.ink(0.06) : .clear, in: Circle())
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
