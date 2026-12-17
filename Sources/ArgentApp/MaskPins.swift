import ArgentCore
import ArgentRoll
import CoreGraphics
import Observation
import SwiftUI

enum MaskPinAnchor: Equatable, Sendable {
    case space(MaskPoint)
    case fractions(CGPoint)

    func point(in geometry: FrameGeometry) -> CGPoint {
        switch self {
        case .space(let position): geometry.point(for: position)
        case .fractions(let fractions): geometry.point(forSourceNormalized: fractions)
        }
    }
}

enum MaskSeedPinPoint: Equatable, Sendable {
    case found(CGPoint)
    case nothing
    case unknown
}

enum MaskPinPlacement {
    enum Answer: Equatable {
        case anchor(MaskPinAnchor)
        case pending
        case none
    }

    static func anchor(of shape: MaskShape, seed: (SmartSelection) -> MaskSeedPinPoint) -> Answer {
        switch shape {
        case .linear(let g):
            return .anchor(.space(MaskPoint(x: (g.full.x + g.zero.x) / 2, y: (g.full.y + g.zero.y) / 2)))
        case .radial(let g):
            return .anchor(.space(g.center))
        case .brush(let paint):
            let painting = paint.strokes.first { !$0.erase && $0.points.count > 0 } ?? paint.strokes.first { $0.points.count > 0 }
            guard let first = painting?.points.points.first else { return .none }
            return .anchor(.space(first))
        case .smart(let selection):
            guard selection.raster != nil else { return .none }
            switch seed(selection) {
            case .found(let point): return .anchor(.fractions(point))
            case .nothing: return .none
            case .unknown: return .pending
            }
        }
    }

    static func anchor(of mask: Mask, seed: (SmartSelection) -> MaskSeedPinPoint) -> (anchor: MaskPinAnchor, component: Int)? {
        for (index, component) in mask.components.enumerated() {
            switch anchor(of: component.shape, seed: seed) {
            case .anchor(let anchor): return (anchor, index)
            case .pending: return nil
            case .none: continue
            }
        }
        return nil
    }
}

enum MaskSeedPin {
    static let gridLongSide = 96
    static let selected: Float = 0.5
    static let least: Float = 0.02

    static func point(of seed: MaskRaster, complement: Bool, width: Int, height: Int) -> CGPoint? {
        let long = max(width, height), side = gridLongSide
        guard long > 0 else { return nil }
        let gw = width >= height ? side : max(1, Int((Double(side) * Double(width) / Double(long)).rounded()))
        let gh = height > width ? side : max(1, Int((Double(side) * Double(height) / Double(long)).rounded()))
        let values = MaskSeedCoverage.stretched(seed, width: gw, height: gh, complement: complement)
        func centre(_ index: Int) -> CGPoint {
            CGPoint(x: (CGFloat(index % gw) + 0.5) / CGFloat(gw), y: (CGFloat(index / gw) + 0.5) / CGFloat(gh))
        }
        let inside = values.map { $0 >= selected }
        guard inside.contains(true) else {
            guard let best = values.indices.max(by: { values[$0] < values[$1] }), values[best] >= least else { return nil }
            return centre(best)
        }
        let distances = squaredDistances(inside, width: gw, height: gh)
        var sx = 0.0, sy = 0.0, n = 0.0
        for index in inside.indices where inside[index] { sx += Double(index % gw); sy += Double(index / gw); n += 1 }
        let cx = sx / n, cy = sy / n
        var best = 0, bestDistance = -1.0, bestSpread = Double.infinity
        for index in distances.indices where inside[index] {
            let d = distances[index], spread = pow(Double(index % gw) - cx, 2) + pow(Double(index / gw) - cy, 2)
            if d > bestDistance || (d == bestDistance && spread < bestSpread) { best = index; bestDistance = d; bestSpread = spread }
        }
        return centre(best)
    }

    static func squaredDistances(_ inside: [Bool], width: Int, height: Int) -> [Double] {
        let pw = width + 2, ph = height + 2, far = Double(pw * pw + ph * ph)
        var grid = [Double](repeating: 0, count: pw * ph)
        for y in 0..<height { for x in 0..<width where inside[y * width + x] { grid[(y + 1) * pw + x + 1] = far } }
        var column = [Double](repeating: 0, count: ph)
        for x in 0..<pw {
            for y in 0..<ph { column[y] = grid[y * pw + x] }
            let done = transform(column)
            for y in 0..<ph { grid[y * pw + x] = done[y] }
        }
        var row = [Double](repeating: 0, count: pw)
        for y in 0..<ph {
            for x in 0..<pw { row[x] = grid[y * pw + x] }
            let done = transform(row)
            for x in 0..<pw { grid[y * pw + x] = done[x] }
        }
        var out = [Double](repeating: 0, count: width * height)
        for y in 0..<height { for x in 0..<width { out[y * width + x] = grid[(y + 1) * pw + x + 1] } }
        return out
    }

    private static func transform(_ f: [Double]) -> [Double] {
        let n = f.count
        guard n > 0 else { return [] }
        var d = [Double](repeating: 0, count: n), v = [Int](repeating: 0, count: n), z = [Double](repeating: 0, count: n + 1)
        var k = 0
        z[0] = -.infinity; z[1] = .infinity
        for q in 1..<max(1, n) {
            var s = ((f[q] + Double(q * q)) - (f[v[k]] + Double(v[k] * v[k]))) / Double(2 * q - 2 * v[k])
            while s <= z[k] {
                k -= 1
                s = ((f[q] + Double(q * q)) - (f[v[k]] + Double(v[k] * v[k]))) / Double(2 * q - 2 * v[k])
            }
            k += 1
            v[k] = q; z[k] = s; z[k + 1] = .infinity
        }
        k = 0
        for q in 0..<n {
            while z[k + 1] < Double(q) { k += 1 }
            d[q] = Double((q - v[k]) * (q - v[k])) + f[v[k]]
        }
        return d
    }
}

@MainActor @Observable
final class MaskPinSeeds {
    struct Key: Hashable, Sendable {
        let raster: RasterID
        let complement: Bool
        let width: Int
        let height: Int

        init(_ selection: SmartSelection, raster: RasterRef) {
            self.raster = raster.id
            complement = selection.kind == .background
            width = selection.frame?.width ?? raster.width
            height = selection.frame?.height ?? raster.height
        }
    }

    static let kept = 64

    private(set) var points: [Key: CGPoint?] = [:]
    @ObservationIgnored var load: (@Sendable (RasterRef) -> MaskRaster?)?
    @ObservationIgnored private var running: Set<Key> = []
    @ObservationIgnored private(set) var readCount = 0

    func point(for selection: SmartSelection) -> MaskSeedPinPoint {
        guard let raster = selection.raster else { return .nothing }
        guard let found = points[Key(selection, raster: raster)] else { return .unknown }
        return found.map(MaskSeedPinPoint.found) ?? .nothing
    }

    func want(_ selections: [SmartSelection]) {
        guard let load else { return }
        for selection in selections {
            guard let raster = selection.raster else { continue }
            let key = Key(selection, raster: raster)
            guard points[key] == nil, !running.contains(key) else { continue }
            running.insert(key)
            readCount += 1
            Task { [weak self] in
                let found = await Task.detached(priority: .userInitiated) { () -> CGPoint? in
                    guard let seed = load(raster) else { return nil }
                    return MaskSeedPin.point(of: seed, complement: key.complement, width: key.width, height: key.height)
                }.value
                guard let self else { return }
                self.running.remove(key)
                if self.points.count >= Self.kept { self.points.removeAll() }
                self.points[key] = .some(found)
            }
        }
    }

    func settle() async {
        while !running.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

struct MaskPin: Equatable, Identifiable, Sendable {
    let id: UUID
    var point: CGPoint
    var component: Int
    var isSelected = false
    var isHovered = false
    var isEnabled = true
    var isOnHandle = false
    var isPressed = false
}

enum MaskPinVisibility {
    struct Inputs: Equatable {
        var isMasksTabShown = false
        var hasMasks = false
        var isHidden = false
        var standsDown = false
        var isArmed = false
        var isPlacing = false
        var isPointerInArea = false
        var isPinPressed = false
    }

    static func isLive(_ inputs: Inputs) -> Bool {
        inputs.isMasksTabShown && inputs.hasMasks && !inputs.isHidden && !inputs.standsDown && !inputs.isArmed && !inputs.isPlacing
    }

    static func isShown(_ inputs: Inputs) -> Bool {
        isLive(inputs) && (inputs.isPointerInArea || inputs.isPinPressed)
    }
}

enum MaskPinModel {
    static let hitRadius: CGFloat = MaskHandleModel.hitRadius
    static let stackReach: CGFloat = 1
    static let diameter: CGFloat = 14, selectedDiameter: CGFloat = 16

    static func drawingOrder(_ pins: [MaskPin]) -> [MaskPin] {
        pins.filter { !$0.isSelected } + pins.filter(\.isSelected)
    }

    static func hovered(at point: CGPoint, in pins: [MaskPin], area: CGSize) -> UUID? {
        stack(at: point, in: pins, area: area).last?.id
    }

    static func pressed(at point: CGPoint, in pins: [MaskPin], area: CGSize) -> UUID? {
        let stacked = stack(at: point, in: pins, area: area)
        guard stacked.count > 1, let selected = pins.firstIndex(where: \.isSelected), stacked.contains(where: \.isSelected) else {
            return stacked.last?.id
        }
        let around = (1...pins.count).map { pins[(selected + $0) % pins.count] }
        return around.first { pin in stacked.contains { $0.id == pin.id } }?.id
    }

    private static func stack(at point: CGPoint, in pins: [MaskPin], area: CGSize) -> [MaskPin] {
        guard CGRect(origin: .zero, size: area).contains(point) else { return [] }
        let reached = pins.map { ($0, hypot($0.point.x - point.x, $0.point.y - point.y)) }.filter { $0.1 <= hitRadius }
        guard let nearest = reached.map(\.1).min() else { return [] }
        let ids = Set(reached.filter { $0.1 <= nearest + stackReach }.map(\.0.id))
        return drawingOrder(pins).filter { ids.contains($0.id) }
    }

    static func amount(from start: Float, dragged dx: CGFloat) -> Float {
        AdjustmentSliderSpec.maskAmount.scrubbed(from: (start * 100).rounded(), steps: dx) / 100
    }

    static func tag(_ amount: Float) -> String {
        "Amount \(AdjustmentSliderSpec.maskAmount.formatted((amount * 100).rounded()))"
    }
}

struct MaskPinsView: View {
    let frame: Frame
    let geometry: FrameGeometry
    @Environment(RollModel.self) private var model

    var body: some View {
        let editor = model.maskEditor
        let pins = editor.shownPins(on: frame, geometry: geometry)
        ZStack {
            MaskPinDots(pins: pins).equatable()
            if let tag = editor.pinAmountTagPlace(on: frame, geometry: geometry) {
                MaskPinAmountTag(mask: tag.mask)
                    .position(tag.point)
            }
        }
        .frame(width: geometry.area.width, height: geometry.area.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: model.masks(for: frame).compactMap(\.pinnedSelection), initial: true) { _, wanted in
            editor.pinSeeds.want(wanted)
        }
    }
}

extension Mask {
    var pinnedSelection: SmartSelection? {
        var wanted: SmartSelection?
        _ = MaskPinPlacement.anchor(of: self) { selection in
            wanted = selection
            return .unknown
        }
        return wanted
    }
}

private struct MaskPinAmountTag: View {
    let mask: UUID
    @Environment(RollModel.self) private var model

    var body: some View {
        if let text = model.maskEditor.pinAmountTagText(for: mask) {
            OverlayTag(text: text).fixedSize()
        }
    }
}

private struct MaskPinDots: View, Equatable {
    let pins: [MaskPin]

    var body: some View {
        ZStack {
            ForEach(MaskPinModel.drawingOrder(pins)) { pin in
                MaskPinDot(pin: pin).position(pin.point)
            }
        }
    }
}

private struct MaskPinDot: View {
    let pin: MaskPin
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let diameter = (pin.isSelected ? MaskPinModel.selectedDiameter : MaskPinModel.diameter) + (pin.isHovered ? 3 : 0)
        let dark = Color.black.opacity(MaskOnPicture.hairline(increased: contrast == .increased))
        let lifted = pin.isPressed && !reduceMotion
        ZStack {
            Circle().inset(by: 1.1).stroke(dark, lineWidth: 2.25)
            Circle().inset(by: 1.1).stroke(Color.white, lineWidth: pin.isHovered ? 1.5 : 1)
            if pin.isSelected {
                ZStack {
                    Circle().fill(dark).frame(width: 12, height: 12)
                    Circle().fill(Color.white).frame(width: 10, height: 10)
                }
                .transition(.scale(scale: 0.2).combined(with: .opacity))
            }
        }
        .frame(width: diameter, height: diameter)
        .glassEffect(.regular, in: Circle())
        .opacity(pin.isEnabled ? 1 : 0.55)
        .scaleEffect(lifted ? 1.22 : 1)
        .shadow(color: Color.black.opacity(lifted ? 0.3 : 0), radius: 4, y: 2)
        .animation(reduceMotion ? nil : Graphite.Motion.spring(0.28, 0.58), value: diameter)
        .animation(reduceMotion ? nil : Graphite.Motion.spring(0.34, 0.55), value: pin.isSelected)
        .animation(reduceMotion ? nil : (lifted ? Graphite.Motion.spring(0.26, 0.65) : Graphite.Motion.release), value: lifted)
    }
}
