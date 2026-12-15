import ArgentRoll
import SwiftUI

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

struct LibraryArtwork: View {
    let layout: RollsLayout
    let covers: [CGImage]?
    let frames: Int?
    let slots: Int
    @Binding var hovered: Int?
    let peek: (Int) -> Void

    private static let film = Color(red: 9 / 255, green: 10 / 255, blue: 11 / 255)
    private static let blank = Color(red: 32 / 255, green: 33 / 255, blue: 35 / 255)

    var body: some View {
        let images = covers ?? []
        switch layout {
        case .filmstrips:
            strip(images, edges: AppearanceSettings.shared.showsFilmEdges)
        case .covers:
            mosaic(images)
        }
    }

    private func strip(_ images: [CGImage], edges: Bool) -> some View {
        let samples = LibrarySample.strip(count: images.count, frames: frames, slots: slots)
        return HStack(spacing: 5) {
            ForEach(0..<slots, id: \.self) { slot in
                let sample = samples.indices.contains(slot) ? samples[slot] : nil
                Group {
                    if let sample {
                        negative(images[sample.index], index: sample.index, edges: edges)
                    } else {
                        RoundedRectangle(cornerRadius: edges ? 2 : 4)
                            .fill(edges ? Self.blank : Graphite.placeholder)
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
        .clipShape(.rect(cornerRadius: 6))
        .overlay {
            if images.isEmpty { placeholder }
        }
    }

    private func perforations(_ sample: LibrarySample?) -> some View {
        let ink = sample?.index == hovered ? RollsStyle.accent : Color(red: 0.89, green: 0.63, blue: 0.36)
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
        let shape = RoundedRectangle(cornerRadius: edges ? 2 : 4)
        return photo(image)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(active ? 0.45 : 0.06), lineWidth: 1) }
            .overlay(alignment: .topTrailing) {
                if active {
                    Image(systemName: "eye")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(.black.opacity(0.72), in: .rect(cornerRadius: 7))
                        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.15)) }
                        .contentShape(Rectangle())
                        .onTapGesture { peek(index) }
                        .help("Quick Look (Space)")
                        .accessibilityLabel("Quick Look")
                        .accessibilityAddTraits(.isButton)
                        .padding(6)
                }
            }
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { hovered = index }
                else if hovered == index { hovered = nil }
            }
    }

    private func mosaic(_ images: [CGImage]) -> some View {
        let samples = LibrarySample.mosaic(count: images.count, selected: hovered)
        return GeometryReader { room in
            let gap: CGFloat = 3
            HStack(spacing: gap) {
                if let first = samples.first {
                    photo(images[first])
                        .frame(width: samples.count == 3 ? max(0, room.size.width - gap) * 2 / 3 : nil)
                    if samples.count > 1 {
                        VStack(spacing: gap) {
                            ForEach(samples.dropFirst(), id: \.self) { index in
                                photo(images[index])
                            }
                        }
                    }
                } else {
                    Self.blank.overlay { placeholder }
                }
            }
            .overlay(alignment: .bottom) {
                if hovered != nil, images.count > 1 {
                    scrubBar(count: images.count, selected: samples.first)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let next = LibrarySample.scrub(x: location.x, width: room.size.width, count: images.count)
                    if hovered != next { hovered = next }
                case .ended:
                    hovered = nil
                }
            }
        }
        .background(Self.film)
        .clipShape(.rect(cornerRadius: 9))
    }

    private func scrubBar(count: Int, selected: Int?) -> some View {
        LinearGradient(stops: [.init(color: .clear, location: 0.75), .init(color: .black.opacity(0.5), location: 1)],
                       startPoint: .top, endPoint: .bottom)
            .overlay(alignment: .bottom) {
                HStack(spacing: 4) {
                    ForEach(0..<count, id: \.self) { index in
                        Capsule().fill(.white.opacity(index == selected ? 1 : 0.3))
                    }
                }
                .frame(height: 2.5)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
            .allowsHitTesting(false)
    }

    private func photo(_ image: CGImage) -> some View {
        Self.blank.overlay {
            Image(decorative: image, scale: 1)
                .resizable()
                .scaledToFill()
        }
        .clipped()
    }

    private var placeholder: some View {
        Label(covers == nil ? "Loading previews…" : "No previews available", systemImage: "photo")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.8))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.black.opacity(0.54), in: Capsule())
    }
}
