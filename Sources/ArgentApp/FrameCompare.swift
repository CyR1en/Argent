import SwiftUI

struct SplitGeometry: Equatable {
    var frame: FrameGeometry

    var area: CGSize {
        get { frame.area }
        set { frame.area = newValue }
    }
    var picture: CGRect {
        get { frame.picture }
        set { frame.picture = newValue }
    }
    var displayScale: CGFloat {
        get { frame.displayScale }
        set { frame.displayScale = newValue }
    }

    init(_ frame: FrameGeometry) { self.frame = frame }

    init(area: CGSize, picture: CGRect, displayScale: CGFloat) {
        frame = FrameGeometry(area: area, picture: picture, displayScale: displayScale)
    }

    static let minimumTagSide: CGFloat = 120
    static let step: CGFloat = 0.05

    var span: ClosedRange<CGFloat> {
        let low = min(max(0, picture.minX), area.width), high = max(low, min(area.width, picture.maxX))
        return low...high
    }

    func dividerX(at position: CGFloat) -> CGFloat {
        let x = min(max(position * area.width, span.lowerBound), span.upperBound)
        return (x * displayScale).rounded() / displayScale
    }

    func neutralWidth(at position: CGFloat) -> CGFloat {
        min(max(dividerX(at: position) - picture.minX, 0), picture.width)
    }

    func position(atX x: CGFloat) -> CGFloat {
        guard area.width > 0 else { return 0.5 }
        return min(max(x, span.lowerBound), span.upperBound) / area.width
    }

    func position(neutralPercent percent: Double) -> CGFloat {
        position(atX: picture.minX + picture.width * CGFloat(min(max(percent, 0), 100)) / 100)
    }

    func position(_ position: CGFloat, steppedBy steps: Int) -> CGFloat {
        self.position(atX: (position + CGFloat(steps) * Self.step) * area.width)
    }

    func tagY(height: CGFloat, belowBar bar: CGFloat) -> CGFloat {
        max(bar, picture.minY + 12) + height / 2
    }

    func hintY(height: CGFloat) -> CGFloat {
        min(area.height, picture.maxY) - 14 - height / 2
    }

    func neutralPercent(at position: CGFloat) -> Int {
        guard picture.width > 0 else { return 0 }
        return Int((neutralWidth(at: position) / picture.width * 100).rounded())
    }

    func tagCenters(at position: CGFloat) -> (neutral: CGFloat?, film: CGFloat?) {
        let divider = dividerX(at: position)
        let left = divider - span.lowerBound, right = span.upperBound - divider
        return (left >= Self.minimumTagSide ? span.lowerBound + left / 2 : nil,
                right >= Self.minimumTagSide ? divider + right / 2 : nil)
    }
}

enum CompareTags: Equatable {
    case none
    case split(film: String)
    case single(String, busy: Bool = false)

    static func shown(splitting: Bool, holdingSpace: Bool, neutralReady: Bool, startingPoint: String?,
                      startingPointReady: Bool, filmName: String) -> CompareTags {
        if holdingSpace || splitting, !neutralReady { return .single("Decoding the neutral RAW…", busy: true) }
        if holdingSpace { return .single("Neutral RAW") }
        if let startingPoint {
            if !startingPointReady { return .single("Rendering the \(startingPoint) starting point…", busy: true) }
            let name = "\(startingPoint) starting point"
            return splitting ? .split(film: name) : .single(name)
        }
        return splitting ? .split(film: filmName) : .none
    }
}

struct SplitDivider: View {
    struct Sides: Equatable {
        var help = "Drag to move the divider between the neutral RAW and film."
        var leading = "Neutral RAW"
        var hint = "Moves the line between the neutral RAW on the left and film on the right."
    }

    let geometry: SplitGeometry
    var position: CGFloat?
    var reveal: CGFloat = 1
    var standing: Binding<CGFloat>?
    var sides = Sides()
    @Environment(RollModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool
    @State private var isDragging = false
    @State private var isHovered = false
    @State private var lean: CGFloat = 0
    @State private var upright: Task<Void, Never>?

    static let reach: CGFloat = 10
    private static let handle: CGFloat = 26
    private static let mostLean: CGFloat = 0.24
    private static let leanSpeed: CGFloat = 1400

    var body: some View {
        let x = geometry.dividerX(at: position ?? stood)
        let picture = geometry.picture
        let top = max(0, picture.minY), bottom = min(geometry.area.height, picture.maxY)
        let handleY = (top + bottom) / 2
        ZStack {
            Rectangle()
                .fill(Graphite.selection.opacity(contrast == .increased ? 1 : 0.88))
                .frame(width: 1, height: picture.height)
                .shadow(color: .black.opacity(0.35), radius: 1)
                .position(x: x, y: picture.midY)
            handleView
                .scaleEffect(min(1, max(0, reveal) / 0.6))
                .position(x: x, y: handleY)
                .transaction(value: x) { transaction in
                    if isDragging, !reduceMotion { transaction.animation = Graphite.Motion.follow }
                }
        }
        .frame(width: geometry.area.width, height: geometry.area.height)
        .allowsHitTesting(false)
        .overlay(alignment: .topLeading) {
            Rectangle()
                .fill(Color.clear)
                .frame(width: Self.reach * 2, height: max(0, bottom - top))
                .contentShape(Rectangle())
                .position(x: x, y: (top + bottom) / 2)
                .gesture(drag)
                .onHover { isHovered = $0 }
                .pointerStyle(.columnResize)
                .help(sides.help)
                .accessibilityRepresentation {
                    Slider(value: Binding(get: { Double(geometry.neutralPercent(at: stood)) },
                                          set: { stand(at: geometry.position(neutralPercent: $0)) }),
                           in: 0...100, step: 5) {
                        Text("Compare divider")
                    }
                    .accessibilityValue("\(sides.leading) \(geometry.neutralPercent(at: stood)) percent")
                    .accessibilityHint(sides.hint)
                }
                .focusable(interactions: .activate)
                .focused($focused)
                .focusEffectDisabled()
                .onKeyPress(.leftArrow) { move(by: -1); return .handled }
                .onKeyPress(.rightArrow) { move(by: 1); return .handled }
        }
        .onDisappear { upright?.cancel() }
    }

    private var handleView: some View {
        let moves = !reduceMotion
        let grown: CGFloat = !moves ? 1 : isDragging ? 1.36 : isHovered ? 1.18 : 1
        return HStack(spacing: isDragging && moves ? 5.8 : 1) {
            Image(systemName: "chevron.left")
            Image(systemName: "chevron.right")
        }
        .font(.system(size: 8, weight: .semibold))
        .foregroundStyle(Graphite.text)
        .frame(width: Self.handle, height: Self.handle)
        .glassEffect(Glass.regular.interactive(), in: Circle())
        .overlay {
            Circle().strokeBorder(Graphite.selection.opacity(focused || isDragging ? 1 : 0.8),
                                  lineWidth: focused ? Graphite.Metric.focusRing : 1)
        }
        .shadow(color: Graphite.shadow, radius: isDragging && moves ? 7 : 4, y: isDragging && moves ? 2 : 1)
        .scaleEffect(x: grown * (1 + lean), y: grown * (1 - lean / 2))
        .animation(moves ? (isDragging ? Graphite.Motion.grab : isHovered ? Graphite.Motion.swell : Graphite.Motion.release) : nil,
                   value: grown)
        .animation(moves ? Graphite.Motion.swell : nil, value: lean)
        .accessibilityHidden(true)
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(FramePictureSpace.name))
            .onChanged { value in
                isDragging = true
                stand(at: geometry.position(atX: value.location.x))
                lean(with: value.velocity.width)
            }
            .onEnded { value in
                isDragging = false
                stand(at: geometry.position(atX: value.location.x))
                upright?.cancel()
                lean = 0
            }
    }

    private var stood: CGFloat { standing?.wrappedValue ?? model.splitPosition }

    private func stand(at position: CGFloat) {
        if let standing { standing.wrappedValue = position } else { model.splitPosition = position }
    }

    private func lean(with speed: CGFloat) {
        guard !reduceMotion else { return }
        let wanted = min(Self.mostLean, abs(speed) / Self.leanSpeed)
        if abs(wanted - lean) > 0.02 { lean = wanted }
        upright?.cancel()
        upright = Task {
            try? await Task.sleep(for: .milliseconds(90))
            if !Task.isCancelled { lean = 0 }
        }
    }

    private func move(by steps: Int) {
        stand(at: geometry.position(stood, steppedBy: steps))
    }
}

enum FramePictureSpace {
    static let name = "framePicture"
}

struct CompareTagsOverlay: View {
    let tags: CompareTags
    let geometry: SplitGeometry
    let position: CGFloat
    var reveal: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let bar = Graphite.Metric.edge
    private static let height: CGFloat = 26

    var body: some View {
        let top = geometry.tagY(height: Self.height, belowBar: Self.bar)
        ZStack(alignment: .topLeading) {
            switch tags {
            case .none:
                EmptyView()
            case .single(let text, let busy):
                tag(text, busy: busy)
                    .position(x: geometry.area.width / 2, y: top)
                    .transition(.arrives)
            case .split(let film):
                let centers = geometry.tagCenters(at: position)
                let shown = Double(min(1, max(0, (reveal - 0.45) / 0.4)))
                Group {
                    if let neutral = centers.neutral {
                        tag("Neutral RAW").position(x: neutral, y: top)
                    }
                    if let right = centers.film {
                        tag(film).position(x: right, y: top)
                    }
                    OverlayTag(text: "Hold Space for the whole neutral RAW")
                        .fixedSize()
                        .position(x: geometry.area.width / 2, y: geometry.hintY(height: Self.height))
                        .accessibilityHidden(true)
                }
                .opacity(shown)
                .transition(.arrives)
            }
        }
        .frame(width: geometry.area.width, height: geometry.area.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : (tags == .none ? Graphite.Motion.quick : Graphite.Motion.arrive), value: tags)
    }

    @ViewBuilder private func tag(_ text: String, busy: Bool = false) -> some View {
        if busy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
                Text(verbatim: text)
            }
            .font(Graphite.Typeface.small)
            .foregroundStyle(Graphite.text)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .graphiteFloating(cornerRadius: 7)
            .fixedSize()
            .accessibilityElement(children: .combine)
            .accessibilityLabel(text)
        } else {
            OverlayTag(text: text)
                .fixedSize()
                .accessibilityElement(children: .combine)
                .accessibilityLabel(text)
        }
    }
}
