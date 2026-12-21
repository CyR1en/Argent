import ArgentRoll
import SwiftUI

struct LibraryCoverDisplay: Equatable, Sendable {
    let image: CGImage
    let completedSource: RollCoverStore.PreviewSource?
}

struct LibraryCoverPreview<Content: View>: View {
    let cover: RollCoverStore.Cover
    var priority: TaskPriority = .utility
    let content: (LibraryCoverDisplay) -> Content
    @Environment(RollModel.self) private var model
    @State private var result: (source: RollCoverStore.PreviewSource, image: CGImage?)?

    var body: some View {
        let source = cover.source
        let current = result.flatMap { $0.source == source ? $0 : nil }
        content(LibraryCoverDisplay(image: current?.image ?? cover.thumbnail, completedSource: current?.source))
            .task(id: source, priority: priority) {
                guard !Task.isCancelled else { return }
                result = nil
                guard let source else { return }
                let preview = await model.coverStore.preview(for: source)
                guard !Task.isCancelled else { return }
                result = (source, preview)
            }
            .onDisappear { result = nil }
    }
}

struct LibrarySample {
    let index: Int
    let edge: String

    static func strip(count: Int, frames: Int?, slots: Int) -> [LibrarySample] {
        let ordinals = RollCoverStore.spread(max(0, frames ?? 0), RollCoverStore.count)
        return RollCoverStore.spread(count, slots).map { index in
            let edge = ordinals.count == count
                ? String(format: "%02d", ordinals[index] + 1)
                : String(format: "P%02d", index + 1)
            return LibrarySample(index: index, edge: edge)
        }
    }

    static func mosaic(count: Int, selected: Int?) -> [Int] {
        guard count > 0 else { return [] }
        let first = selected.flatMap { (0..<count).contains($0) ? $0 : nil } ?? 0
        let shown = min(count, 3)
        return (0..<shown).map {
            let offset = Int((Double($0 * count) / Double(shown)).rounded())
            return (first + offset) % count
        }
    }

    static func scrub(x: CGFloat, width: CGFloat, count: Int) -> Int? {
        guard count > 0, width > 0 else { return nil }
        let fraction = min(1, max(0, x / width))
        return min(count - 1, Int(fraction * CGFloat(count)))
    }
}

enum LibraryArtworkFraming {
    /// When a portrait image fills a significantly wider landscape slot, anchor toward the upper
    /// third so heads and faces aren't cropped off. Otherwise center-crop.
    nonisolated static func anchor(imageSize: CGSize, slotSize: CGSize) -> UnitPoint {
        guard imageSize.width > 0, imageSize.height > 0, slotSize.width > 0, slotSize.height > 0 else {
            return .center
        }
        let imageAspect = imageSize.width / imageSize.height
        let slotAspect = slotSize.width / slotSize.height
        if imageSize.height > imageSize.width, slotAspect > imageAspect * 1.15 {
            return UnitPoint(x: 0.5, y: 0.24)
        }
        return .center
    }

    /// Computes the draw size and offset inside `slotSize` to aspect-fill `imageSize` with `anchor`.
    nonisolated static func fillRect(imageSize: CGSize, in slotSize: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, slotSize.width > 0, slotSize.height > 0 else {
            return CGRect(origin: .zero, size: slotSize)
        }
        let scale = max(slotSize.width / imageSize.width, slotSize.height / imageSize.height)
        let drawW = imageSize.width * scale
        let drawH = imageSize.height * scale
        let point = anchor(imageSize: imageSize, slotSize: slotSize)
        let x = (slotSize.width - drawW) * point.x
        let y = (slotSize.height - drawH) * point.y
        return CGRect(x: x, y: y, width: drawW, height: drawH)
    }
}

struct LibraryArtwork: View {
    let layout: RollsLayout
    let covers: [RollCoverStore.Cover]?
    let frames: Int?
    let slots: Int
    @Binding var hovered: Int?
    let peek: (Int) -> Void
    var isRowHovered: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isQuickLookHovered = false
    @State private var lastScrubIndex: Int?
    @State private var mosaicSpot = PointerSpot()

    private static let film = Color(red: 9 / 255, green: 10 / 255, blue: 11 / 255)
    private static let filmBlank = Color(red: 28 / 255, green: 29 / 255, blue: 31 / 255)

    var body: some View {
        let images = covers ?? []
        switch layout {
        case .filmstrips:
            strip(images, edges: AppearanceSettings.shared.showsFilmEdges)
        case .covers:
            mosaic(images)
        }
    }

    private func strip(_ images: [RollCoverStore.Cover], edges: Bool) -> some View {
        let samples = LibrarySample.strip(count: images.count, frames: frames, slots: slots)
        let frameShape = RoundedRectangle(cornerRadius: edges ? 2.5 : 5, style: .continuous)
        let stripShape = RoundedRectangle(cornerRadius: edges ? 8 : 6, style: .continuous)
        return HStack(spacing: 5) {
            ForEach(0..<slots, id: \.self) { slot in
                let sample = samples.indices.contains(slot) ? samples[slot] : nil
                Group {
                    if let sample {
                        negative(images[sample.index].thumbnail, index: sample.index, edges: edges)
                    } else {
                        frameShape
                            .fill(edges ? Self.filmBlank : Graphite.placeholder)
                    }
                }
                .padding(.vertical, edges ? 15 : 0)
                .background {
                    if edges { perforations(sample) }
                }
            }
        }
        .padding(.horizontal, edges ? 7 : 0)
        .background(edges ? Self.film : Color.clear)
        .clipShape(stripShape)
        .overlay {
            if images.isEmpty { placeholder }
        }
        .overlay {
            stripShape
                .strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.ink(0.06),
                              lineWidth: contrast == .increased ? 1 : 0.75)
                .allowsHitTesting(false)
        }
    }

    private func perforations(_ sample: LibrarySample?) -> some View {
        let active = sample != nil && sample?.index == hovered
        let ink = active
            ? (Graphite.isDark ? Graphite.selection : Color(red: 1.0, green: 0.80, blue: 0.54))
            : Color(red: 0.89, green: 0.63, blue: 0.36)
        return Canvas { context, size in
            let pitch = size.width / 8
            let holeWidth = min(8, pitch * 0.38)
            var holes = Path()
            for i in 0..<8 {
                let x = (CGFloat(i) + 0.5) * pitch - holeWidth / 2
                holes.addRoundedRect(in: CGRect(x: x, y: 5, width: holeWidth, height: 5),
                                     cornerSize: CGSize(width: 1.25, height: 1.25))
                if i >= 2 || sample == nil {
                    holes.addRoundedRect(in: CGRect(x: x, y: size.height - 10, width: holeWidth, height: 5),
                                         cornerSize: CGSize(width: 1.25, height: 1.25))
                }
            }
            context.fill(holes, with: .color(Color(red: 39 / 255, green: 42 / 255, blue: 44 / 255)))
            if let sample {
                let text = Text(verbatim: "▸ \(sample.edge)")
                    .font(.system(size: 8, weight: .medium, design: .monospaced))
                    .foregroundStyle(ink)
                context.draw(text, at: CGPoint(x: pitch, y: size.height - 7.5))
            }
        }
    }

    private func negative(_ image: CGImage, index: Int, edges: Bool) -> some View {
        let active = hovered == index
        let shape = RoundedRectangle(cornerRadius: edges ? 2.5 : 5, style: .continuous)
        return photo(image, blankFill: edges ? Self.filmBlank : Graphite.placeholder,
                     zoom: active && !reduceMotion ? 1.04 : 1.0)
            .clipShape(shape)
            .brightness(active ? 0.045 : isRowHovered ? 0.015 : 0)
            .overlay {
                shape.strokeBorder(
                    contrast == .increased ? Graphite.strongBorder : .white.opacity(0.06),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
            }
            .overlay(alignment: .topTrailing) {
                if active {
                    QuickLookPillButton { peek(index) }
                        .padding(6)
                        .transition(.opacity.combined(with: .offset(x: 0, y: -4)))
                }
            }
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hovered = index }
                else if hovered == index { hovered = nil }
            }
            .animation(reduceMotion ? nil : Graphite.Motion.swell, value: active)
            .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isRowHovered)
    }

    private func mosaic(_ images: [RollCoverStore.Cover]) -> some View {
        let activeIndex = hovered ?? (isQuickLookHovered ? lastScrubIndex : nil)
        let samples = LibrarySample.mosaic(count: images.count, selected: activeIndex)
        let cardShape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        return GeometryReader { room in
            let gap: CGFloat = 2
            HStack(spacing: gap) {
                if let first = samples.first {
                    mosaicTile(images[first], sampleIndex: first)
                        .frame(width: samples.count == 3 ? max(0, room.size.width - gap) * 2 / 3 : nil)
                    if samples.count > 1 {
                        VStack(spacing: gap) {
                            ForEach(1..<samples.count, id: \.self) { position in
                                let sampleIndex = samples[position]
                                mosaicTile(images[sampleIndex], sampleIndex: sampleIndex)
                            }
                        }
                    }
                } else {
                    Graphite.placeholder
                        .overlay { placeholder }
                }
            }
            .animation(reduceMotion ? nil : Graphite.Motion.quick, value: samples)
            .overlay(alignment: .bottom) {
                if activeIndex != nil, images.count > 1 {
                    scrubBar(count: images.count, selected: samples.first)
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                mosaicSpot.follow(phase)
                switch phase {
                case .active(let location):
                    // Keep the top-trailing Quick Look pill zone from snapping scrub to the final image.
                    let inQuickLookZone = isQuickLookHovered
                        || (location.x >= room.size.width - 42 && location.y <= 42)
                    guard !inQuickLookZone else { return }
                    let next = LibrarySample.scrub(x: location.x, width: room.size.width, count: images.count)
                    if hovered != next { hovered = next }
                    if let next { lastScrubIndex = next }
                case .ended:
                    if !isQuickLookHovered {
                        hovered = nil
                        lastScrubIndex = nil
                    }
                }
            }
        }
        .background(Graphite.workspace)
        .clipShape(cardShape)
        .overlay {
            ZStack {
                PointerLight(spot: mosaicSpot, shape: cardShape, reach: 150)
                LinearGradient(
                    colors: [Color.white.opacity(Graphite.isDark ? 0.10 : 0.22), .clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .mask { cardShape.strokeBorder(lineWidth: 1) }
                .opacity(isRowHovered ? 1 : 0)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .overlay(alignment: .topTrailing) {
            if isRowHovered, !images.isEmpty {
                QuickLookPillButton(onHoverChange: { inside in
                    isQuickLookHovered = inside
                    if !inside {
                        if hovered == nil { lastScrubIndex = nil }
                        if !isRowHovered { hovered = nil }
                    }
                }) {
                    peek(activeIndex ?? 0)
                }
                .padding(8)
                .transition(.opacity)
            }
        }
        .onChange(of: isRowHovered) { _, inside in
            if !inside {
                isQuickLookHovered = false
                lastScrubIndex = nil
                hovered = nil
            }
        }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: activeIndex != nil)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isRowHovered)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: images.isEmpty)
    }

    private func mosaicTile(_ cover: RollCoverStore.Cover, sampleIndex: Int) -> some View {
        ZStack {
            LibraryCoverPreview(cover: cover) { display in
                photo(display.image, blankFill: Graphite.placeholder,
                      zoom: isRowHovered && !reduceMotion ? 1.025 : 1.0)
            }
            .id(sampleIndex)
            .transition(.opacity)
        }
        .clipped()
        .brightness(isRowHovered ? 0.025 : 0)
        .animation(reduceMotion ? nil : Graphite.Motion.swell, value: isRowHovered)
    }

    private func scrubBar(count: Int, selected: Int?) -> some View {
        LinearGradient(stops: [.init(color: .clear, location: 0.58), .init(color: .black.opacity(0.52), location: 1)],
                       startPoint: .top, endPoint: .bottom)
            .overlay(alignment: .bottom) {
                HStack(spacing: 4) {
                    ForEach(0..<count, id: \.self) { index in
                        Capsule().fill(.white.opacity(index == selected ? 1 : 0.36))
                    }
                }
                .frame(height: 3)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
            }
            .allowsHitTesting(false)
    }

    private func photo(_ image: CGImage, blankFill: Color, zoom: CGFloat = 1) -> some View {
        GeometryReader { proxy in
            let rect = LibraryArtworkFraming.fillRect(
                imageSize: CGSize(width: image.width, height: image.height),
                in: proxy.size
            )
            blankFill.overlay(alignment: .topLeading) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
            }
            .scaleEffect(zoom)
        }
        .clipped()
    }

    private var placeholder: some View {
        Label(covers == nil ? "Loading previews…" : "No previews available", systemImage: "photo")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background {
                if reduceTransparency {
                    Capsule().fill(Color.black.opacity(0.72))
                } else {
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .overlay { Capsule().fill(Color.black.opacity(0.42)) }
                }
            }
            .overlay {
                Capsule().strokeBorder(Color.white.opacity(contrast == .increased ? 0.45 : 0.16), lineWidth: 0.75)
            }
            .shadow(color: Color.black.opacity(0.24), radius: 3, y: 1)
    }
}

private struct QuickLookPillButton: View {
    var onHoverChange: ((Bool) -> Void)?
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "eye")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
        }
        .buttonStyle(QuickLookPillButtonStyle(
            isHovered: isHovered,
            reduceTransparency: reduceTransparency,
            contrast: contrast
        ))
        .onHover { inside in
            isHovered = inside
            onHoverChange?(inside)
        }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isHovered)
        .help("Quick Look (Space)")
        .accessibilityLabel("Quick Look")
    }
}

private struct QuickLookPillButtonStyle: ButtonStyle {
    let isHovered: Bool
    let reduceTransparency: Bool
    let contrast: ColorSchemeContrast

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        configuration.label
            .background {
                if reduceTransparency || contrast == .increased {
                    shape.fill(Color.black.opacity(0.76))
                } else {
                    shape.fill(.ultraThinMaterial)
                        .overlay { shape.fill(Color.black.opacity(0.38)) }
                }
            }
            .overlay {
                shape.fill(Color.white.opacity(configuration.isPressed ? 0.14 : isHovered ? 0.08 : 0))
            }
            .overlay {
                shape.strokeBorder(Color.white.opacity(contrast == .increased ? 0.55 : isHovered ? 0.34 : 0.22),
                                   lineWidth: contrast == .increased ? 1.25 : 0.75)
            }
            .shadow(color: Color.black.opacity(isHovered ? 0.42 : 0.30), radius: isHovered ? 5 : 3, y: 1.5)
            .contentShape(shape)
            .focusEffectDisabled()
            .pressSpring(configuration.isPressed, depth: 0.92)
    }
}
