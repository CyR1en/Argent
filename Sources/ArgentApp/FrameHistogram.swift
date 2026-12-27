import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

struct FrameHistogram: Sendable, Equatable {
    static let binCount = 128
    static let clippingThreshold = 0.0005
    private static let endReach = 2

    var red: [Float]
    var green: [Float]
    var blue: [Float]
    var luma: [Float] = []
    var shadowsClipped: Double
    var highlightsClipped: Double

    var clipsShadows: Bool { shadowsClipped > Self.clippingThreshold }
    var clipsHighlights: Bool { highlightsClipped > Self.clippingThreshold }

    static func measure(_ image: CGImage, limits: PrintLimits = .display) -> Self? {
        let width = min(256, max(1, image.width))
        let height = max(1, Int((Double(image.height) / Double(max(1, image.width)) * Double(width)).rounded()))
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return measure(rgbx: pixels, limits: limits)
    }

    static func measure(rgbx pixels: [UInt8], limits: PrintLimits = .display) -> Self? {
        let count = pixels.count / 4
        guard count > 0 else { return nil }
        let limits = (0..<3).allSatisfy { limits.white[$0] > limits.black[$0] } ? limits : .display
        let black = SIMD3<Int>(truncatingIfNeeded: limits.black), white = SIMD3<Int>(truncatingIfNeeded: limits.white)
        let parts = count >= 1 << 14 ? 4 : 1
        var codes = [UInt32](repeating: 0, count: parts * 1024)
        var clipped = [Int](repeating: 0, count: parts * 2)
        codes.withUnsafeMutableBufferPointer { codes in
            clipped.withUnsafeMutableBufferPointer { clipped in
                pixels.withUnsafeBufferPointer { pixels in
                    lumaTerms.withUnsafeBufferPointer { terms in
                        let tables = Tables(pixels: pixels.baseAddress!, terms: terms.baseAddress!, codes: codes.baseAddress!,
                                            clipped: clipped.baseAddress!)
                        DispatchQueue.concurrentPerform(iterations: parts) { part in
                            let pixels = tables.pixels, terms = tables.terms, codes = tables.codes + part * 1024
                            var blacks = 0, whites = 0
                            for i in stride(from: count * part / parts * 4, to: count * (part + 1) / parts * 4, by: 4) {
                                let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
                                let sum: Float = terms[r] + terms[256 + g] + terms[512 + b]
                                codes[r] &+= 1
                                codes[256 + g] &+= 1
                                codes[512 + b] &+= 1
                                codes[768 + min(255, Int(sum + 0.5))] &+= 1
                                if r <= black.x || g <= black.y || b <= black.z { blacks += 1 }
                                if r >= white.x || g >= white.y || b >= white.z { whites += 1 }
                            }
                            tables.clipped[2 * part] = blacks
                            tables.clipped[2 * part + 1] = whites
                        }
                    }
                }
            }
        }
        var totals = [UInt64](repeating: 0, count: binCount * 4)
        for (index, n) in codes.enumerated() { totals[index % 1024 / 256 * binCount + bin(UInt8(index % 256))] += UInt64(n) }
        let counts = totals.map { UInt32(min($0, 1 << 24)) }
        let blacks = stride(from: 0, to: clipped.count, by: 2).reduce(0) { $0 + clipped[$1] }
        let whites = stride(from: 1, to: clipped.count, by: 2).reduce(0) { $0 + clipped[$1] }
        let smoothed = (0..<4).map { smooth(counts[$0 * binCount..<($0 + 1) * binCount]) }
        let channels = smoothed.prefix(3)
        let low = bin(limits.black.max()) + endReach + 1, high = bin(limits.white.min()) - endReach - 1
        let interior = low <= high ? channels.map { $0[low...high].max() ?? 0 }.max() ?? 0 : 0
        let scale = interior > 0 ? interior : max(1, channels.flatMap { $0 }.max() ?? 1)
        let heights = smoothed.map { channel in channel.map { min(1, $0 / scale) } }
        return Self(red: heights[0], green: heights[1], blue: heights[2], luma: heights[3],
                    shadowsClipped: Double(blacks) / Double(count), highlightsClipped: Double(whites) / Double(count))
    }

    private struct Tables: @unchecked Sendable {
        let pixels: UnsafePointer<UInt8>
        let terms: UnsafePointer<Float>
        let codes: UnsafeMutablePointer<UInt32>
        let clipped: UnsafeMutablePointer<Int>
    }

    static func bin(_ code: UInt8) -> Int { Int(code) * binCount / 256 }

    static func luma(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> UInt8 {
        UInt8(min(255, (0.2126 * Float(r) + 0.7152 * Float(g) + 0.0722 * Float(b)).rounded()))
    }

    private static let lumaTerms: [Float] = (0..<256).map { 0.2126 * Float($0) } + (0..<256).map { 0.7152 * Float($0) }
        + (0..<256).map { 0.0722 * Float($0) }

    private static func smooth(_ bins: ArraySlice<UInt32>) -> [Float] {
        // A closure, not `Float.init`: that would name `Float(bitPattern:)`, the one overload that takes a `UInt32` as it is.
        let bins = bins.map { Float($0) }
        let last = bins.count - 1
        return bins.indices.map { i in
            (bins[max(0, i - 2)] + 4 * bins[max(0, i - 1)] + 6 * bins[i] + 4 * bins[min(last, i + 1)] + bins[min(last, i + 2)]) / 16
        }
    }

    var summary: String {
        func percent(_ share: Double) -> String { share.formatted(.percent.precision(.fractionLength(1))) }
        switch (clipsShadows, clipsHighlights) {
        case (true, true): return "Shadows clipped \(percent(shadowsClipped)), highlights clipped \(percent(highlightsClipped))"
        case (true, false): return "Shadows clipped \(percent(shadowsClipped))"
        case (false, true): return "Highlights clipped \(percent(highlightsClipped))"
        case (false, false): return "No clipping"
        }
    }
}

extension FrameHistogram {
    static let ranges: [(control: ManualAdjustments.Control, range: ClosedRange<Double>)] = [
        (.blacks, 0...0.10), (.shadows, 0.10...0.35), (.exposure, 0.35...0.65), (.highlights, 0.65...0.90), (.whites, 0.90...1),
    ]

    static func range(of control: ManualAdjustments.Control) -> ClosedRange<Double> {
        ranges.first { $0.control == control }?.range ?? 0...1
    }

    static func control(at fraction: Double) -> ManualAdjustments.Control {
        ranges.first { fraction < $0.range.upperBound }?.control ?? .whites
    }

    static func dragged(_ control: ManualAdjustments.Control, from start: Float, by distance: Double) -> Float {
        control.snapped(start + Float(distance) * (control.range.upperBound - control.range.lowerBound) / 2)
    }
}

struct HistogramRangeDrag: Equatable {
    let control: ManualAdjustments.Control
    private var start: Float
    private var origin: Double
    private var lastTravel: Double = 0
    private(set) var value: Float
    private var generation: Int

    @MainActor init(at fraction: Double, on frame: Frame, model: RollModel) {
        control = FrameHistogram.control(at: fraction)
        model.beginLightAdjusting(for: frame)
        start = model.manualAdjustments(for: frame).value(for: control)
        origin = 0
        value = start
        generation = model.lightGestureGeneration
    }

    @MainActor mutating func move(to travel: Double, on frame: Frame, model: RollModel) {
        if generation != model.lightGestureGeneration {
            generation = model.lightGestureGeneration
            start = model.manualAdjustments(for: frame).value(for: control)
            origin = lastTravel
            value = start
        }
        lastTravel = travel
        let moved = FrameHistogram.dragged(control, from: start, by: travel - origin)
        guard moved != value else { return }
        value = moved
        model.moveLight(.light(control), to: moved, for: frame)
    }

    @MainActor func end(on frame: Frame, model: RollModel) {
        model.endLightAdjusting(for: frame)
    }

    @MainActor mutating func release(at travel: Double, hovering zone: ManualAdjustments.Control?, on frame: Frame, model: RollModel) {
        guard model.lightAdjusting == frame.url else { return }
        move(to: travel, on: frame, model: model)
        end(on: frame, model: model)
        model.histogramZone = zone
    }

    @MainActor static func reset(_ control: ManualAdjustments.Control, on frame: Frame, model: RollModel) {
        guard model.manualAdjustments(for: frame).value(for: control) != 0 else { return }
        model.beginLightAdjusting(for: frame)
        model.moveLight(.light(control), to: 0, for: frame)
        model.endLightAdjusting(for: frame)
    }
}

struct InspectorHistogram: View {
    let frame: Frame
    var compact = false
    var controlsLight = true
    @Environment(RollModel.self) private var model
    @State private var drag: HistogramRangeDrag?
    @State private var size = CGSize.zero
    @State private var interrupted = false
    @GestureState private var tracking = false

    private var isLive: Bool {
        controlsLight && model.adjustInspectorFrame?.url == frame.url && model.canAdjust(frame)
    }

    var body: some View {
        let lit = isLive ? drag?.control ?? model.histogramZone : nil
        FrameHistogramView(histogram: model.frameHistogramFrame == frame.url ? model.frameHistogram : nil,
                           compact: compact, zone: lit.map { control in
                               let values = model.printedLight.flatMap { $0.frame == frame.url ? $0.values : nil }
                                   ?? model.manualAdjustments(for: frame)
                               let value = AdjustmentSliderSpec.light(control).formatted(drag?.value ?? values.value(for: control))
                               return FrameHistogramView.Zone(range: FrameHistogram.range(of: control),
                                                              title: "\(control.title) \(value)\(control == .exposure ? " EV" : "")")
                           },
                           help: isLive ? "Drag a tonal range left or right to change it. Double-click to reset it." : nil)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                guard drag == nil, !interrupted else { return }
                switch phase {
                case .active(let point):
                    let zone = zone(at: point)
                    if model.histogramZone != zone { model.histogramZone = zone }
                case .ended: model.histogramZone = nil
                }
            }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .local)
                .updating($tracking) { _, tracking, _ in tracking = true }
                .onChanged(move)
                .onEnded { gesture in
                    if var last = drag, isLive, size.width > 0 {
                        last.release(at: gesture.translation.width / size.width, hovering: zone(at: gesture.location), on: frame, model: model)
                        drag = nil
                    } else {
                        end()
                    }
                    interrupted = false
                })
            .onTapGesture(count: 2, coordinateSpace: .local) { point in
                guard isLive, size.width > 0 else { return }
                HistogramRangeDrag.reset(FrameHistogram.control(at: point.x / size.width), on: frame, model: model)
            }
            .onChange(of: isLive) { _, live in if !live { interrupt() } }
            .onChange(of: model.inspectorNavigation) { _, _ in interrupt() }
            .onChange(of: tracking) { _, active in
                // A canceled recognizer resets its gesture state without delivering a release.
                if !active {
                    if drag != nil { interrupt() }
                    interrupted = false
                }
            }
            .onDisappear { interrupt() }
    }

    private func zone(at point: CGPoint) -> ManualAdjustments.Control? {
        isLive && CGRect(origin: .zero, size: size).contains(point) ? FrameHistogram.control(at: point.x / size.width) : nil
    }

    private func move(_ gesture: DragGesture.Value) {
        guard isLive, size.width > 0 else { interrupt(); return }
        guard !interrupted else { return }
        if drag != nil, model.lightAdjusting != frame.url { interrupt(); return }
        var now = drag ?? HistogramRangeDrag(at: gesture.startLocation.x / size.width, on: frame, model: model)
        if drag == nil { model.histogramZone = now.control }
        now.move(to: gesture.translation.width / size.width, on: frame, model: model)
        if now != drag { drag = now }
    }

    private func interrupt() {
        if drag != nil || tracking { interrupted = true }
        end()
        model.histogramZone = nil
    }

    private func end() {
        guard let ended = drag else { return }
        drag = nil
        if model.lightAdjusting == frame.url { ended.end(on: frame, model: model) }
    }
}

struct FrameHistogramView: View {
    let histogram: FrameHistogram?
    var compact = false
    var zone: Zone?
    var help: String?
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    struct Zone: Equatable {
        var range: ClosedRange<Double>
        var title: String
    }

    static let plotHeight: CGFloat = 91
    static let height: CGFloat = plotHeight + StepWedge.thickness
    static let radius: CGFloat = 9
    private static let mark: CGFloat = 6
    private static let markTop: CGFloat = 7
    private static let markSide: CGFloat = 8

    var body: some View {
        VStack(spacing: 0) {
            Canvas { context, size in
                draw(in: &context, size: size)
            }
            .frame(height: compact ? 64 : Self.plotHeight)
            .overlay { GeometryReader { proxy in band(in: proxy.size) }.allowsHitTesting(false) }
            .overlay(alignment: .top) { marks }
            StepWedge()
                .frame(height: StepWedge.thickness)
        }
        .frame(maxWidth: .infinity)
        // The edge is drawn over the well, so what is plotted stops inside it.
        .clipShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous).inset(by: 1))
        .background {
            RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
                .fill(Graphite.well.shadow(.inner(color: .black.opacity(0.22), radius: 1.5, y: 1)))
        }
        .overlay {
            RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
                .strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.ink(0.07), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: zone?.range)
        .accessibilityElement()
        .accessibilityLabel("Histogram")
        .accessibilityValue(histogram?.summary ?? "Not measured")
        .help([help, histogram?.summary ?? (help == nil ? "Histogram" : nil)].compactMap { $0 }.joined(separator: " "))
    }

    private var marks: some View {
        HStack(spacing: 0) {
            mark(clips: histogram?.clipsShadows == true)
            Spacer(minLength: 0)
            mark(clips: histogram?.clipsHighlights == true)
        }
        .padding(.horizontal, Self.markSide)
        .padding(.top, Self.markTop)
        .opacity(zone == nil ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func mark(clips: Bool) -> some View {
        Circle()
            .fill(clips ? Graphite.text : .clear)
            .overlay { Circle().strokeBorder(Graphite.ink(contrast == .increased ? 0.7 : 0.5), lineWidth: 1) }
            .frame(width: Self.mark, height: Self.mark)
    }

    @ViewBuilder private func band(in size: CGSize) -> some View {
        if let zone {
            let start = zone.range.lowerBound * size.width, end = zone.range.upperBound * size.width
            let labelAlignment: Alignment = zone.range.lowerBound >= 0.5 ? .trailing : zone.range.upperBound <= 0.5 ? .leading : .center
            Rectangle()
                .fill(LinearGradient(colors: [Graphite.ink(0.11), Graphite.ink(0.03)], startPoint: .top, endPoint: .bottom))
                .overlay(alignment: .leading) { Graphite.ink(0.3).frame(width: 1) }
                .overlay(alignment: .trailing) { Graphite.ink(0.3).frame(width: 1) }
                .frame(width: max(0, end - start), height: size.height)
                .offset(x: start)
                .transition(.opacity)
            Text(verbatim: zone.title)
                .font(Graphite.Typeface.caption.monospacedDigit())
                .foregroundStyle(Graphite.text)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Graphite.well.opacity(0.9))
                    RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Graphite.ink(0.14), lineWidth: 0.5)
                }
                .frame(maxWidth: .infinity, alignment: labelAlignment)
                .padding(.horizontal, Self.markSide)
                .padding(.top, 6)
                .accessibilityHidden(true)
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let baseline = size.height
        let top = Self.markTop + Self.mark + 3
        let plot = CGRect(x: 0, y: top, width: size.width, height: baseline - top)
        let increased = contrast == .increased
        let isDark = Graphite.isDark

        for quarter in 1...3 {
            let x = (size.width * CGFloat(quarter) / 4).rounded()
            context.fill(Path(CGRect(x: x, y: 0, width: 1, height: baseline)), with: .color(Graphite.ink(increased ? 0.12 : 0.055)))
        }
        guard let histogram else { return }

        let series: [([Float], Color)] = [
            (histogram.red, Self.channelColor(0)),
            (histogram.green, Self.channelColor(1)),
            (histogram.blue, Self.channelColor(2)),
            (histogram.luma, isDark ? Color.white.opacity(increased ? 0.8 : 0.62) : Color.black.opacity(increased ? 0.55 : 0.34)),
        ].filter { $0.0.count > 1 }
        var layer = context
        if isDark { layer.blendMode = .screen }
        var fills = layer
        fills.opacity = isDark ? 0.5 : 0.4
        for (values, color) in series {
            fills.fill(Self.path(values, in: plot, baseline: baseline, closed: true), with: .color(color))
        }
        var lines = layer
        lines.clip(to: Path(CGRect(x: 0, y: 0, width: size.width, height: baseline - 1)))
        for (values, color) in series {
            lines.stroke(Self.path(values, in: plot, baseline: baseline, closed: false), with: .color(color),
                         style: StrokeStyle(lineWidth: 1, lineJoin: .round))
        }
    }

    nonisolated static func channelColor(_ channel: Int) -> Color {
        let colors: [(Double, Double, Double)] = [(0.898, 0.282, 0.302), (0.247, 0.682, 0.329), (0.294, 0.518, 0.941)]
        let (r, g, b) = colors[channel]
        return Color(.sRGB, red: r, green: g, blue: b)
    }

    nonisolated static func path(_ values: [Float], in plot: CGRect, baseline: CGFloat, closed: Bool) -> Path {
        Path { path in
            guard values.count > 1 else { return }
            let step = plot.width / CGFloat(values.count - 1)
            let points = values.enumerated().map { i, value in
                CGPoint(x: plot.minX + CGFloat(i) * step, y: baseline - CGFloat(value) * (baseline - plot.minY))
            }
            if closed {
                path.move(to: CGPoint(x: points[0].x, y: baseline))
                path.addLine(to: points[0])
            } else {
                path.move(to: points[0])
            }
            for i in 1..<points.count {
                let mid = CGPoint(x: (points[i - 1].x + points[i].x) / 2, y: (points[i - 1].y + points[i].y) / 2)
                path.addQuadCurve(to: mid, control: points[i - 1])
            }
            path.addLine(to: points[points.count - 1])
            if closed {
                path.addLine(to: CGPoint(x: points[points.count - 1].x, y: baseline))
                path.closeSubpath()
            }
        }
    }
}
