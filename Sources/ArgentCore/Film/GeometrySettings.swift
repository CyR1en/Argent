import Foundation

/// Crop, rotate and warp: where the developed picture is cut from the upright, lens-corrected frame (`GeometryStage`).
///
/// Everything is stated on the *oriented canvas*: the frame after its quarter turns and flips (`Orientation`), before the warp and
/// the straighten. Normalized canvas coordinates run `[0, 1]` from its top left, +x right and +y down. The stage runs after the film
/// model, so a crop never changes a pixel's tone, only which pixels are shown; masks and removals stay in the source `MaskSpace`.
///
/// Values are validated where they are made, as `LensSettings` are; a renderer never repairs one. Each value writes only what differs
/// from its default, and `ManualAdjustments` writes none of it while the frame has no geometry, so recipes without it keep their bytes.
public struct GeometrySettings: Sendable, Equatable, Hashable, Codable {
    // MARK: Crop

    /// The kept part of the oriented canvas, normalized to `[0, 1]` from its top left.
    public struct CropRect: Sendable, Equatable, Hashable, Codable {
        public static let full = try! CropRect(x: 0, y: 0, width: 1, height: 1)
        /// The narrowest crop, as a share of the canvas side.
        public static let minimumExtent: Float = 0.05
        public static let minimumPixels = 16
        /// How far past an edge float rounding may leave a crop before it is refused; within it the crop is clamped to the edge.
        static let tolerance: Float = 1e-5

        public private(set) var x: Float
        public private(set) var y: Float
        public private(set) var width: Float
        public private(set) var height: Float

        public init(x: Float = 0, y: Float = 0, width: Float = 1, height: Float = 1) throws {
            guard [x, y, width, height].allSatisfy(\.isFinite) else {
                throw ManualDevelopmentError.invalidGeometry("A crop requires finite values.")
            }
            guard width >= Self.minimumExtent, height >= Self.minimumExtent else {
                throw ManualDevelopmentError.invalidGeometry("A crop is at least 5% of the picture on each side.")
            }
            guard x >= -Self.tolerance, y >= -Self.tolerance, x + width <= 1 + Self.tolerance, y + height <= 1 + Self.tolerance else {
                throw ManualDevelopmentError.invalidGeometry("A crop lies inside the picture.")
            }
            // Rounding within the tolerance lands on the edge; `+ 0` makes a negative zero positive.
            self.x = min(max(x, 0), 1 - Self.minimumExtent) + 0
            self.y = min(max(y, 0), 1 - Self.minimumExtent) + 0
            self.width = max(Self.minimumExtent, min(width, 1 - self.x))
            self.height = max(Self.minimumExtent, min(height, 1 - self.y))
        }

        public var isFull: Bool { self == Self.full }
        public var midX: Float { x + width / 2 }
        public var midY: Float { y + height / 2 }

        /// The exact output size in the oriented canvas. The sampler needs at least 16
        /// pixels on each side, or the whole side when the source itself is smaller.
        public func pixelSize(canvasWidth: Int, canvasHeight: Int) -> (width: Int, height: Int) {
            func side(_ extent: Float, _ length: Int) -> Int {
                min(length, max(Self.minimumPixels, Int((Double(length) * Double(extent)).rounded())))
            }
            return (side(width, canvasWidth), side(height, canvasHeight))
        }

        /// A fitted turn can move and shrink a frame, while preserving its proportions.
        fileprivate func isFittedTurn(of reference: Self) -> Bool {
            let sx = width / reference.width, sy = height / reference.height
            return max(sx, sy) <= 1 + Self.tolerance && abs(sx - sy) < Self.tolerance
        }

        private enum CodingKeys: String, CodingKey { case x, y, width, height }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(x: c.decodeIfPresent(Float.self, forKey: .x) ?? 0, y: c.decodeIfPresent(Float.self, forKey: .y) ?? 0,
                          width: c.decodeIfPresent(Float.self, forKey: .width) ?? 1,
                          height: c.decodeIfPresent(Float.self, forKey: .height) ?? 1)
        }
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            if x != 0 { try c.encode(x, forKey: .x) }
            if y != 0 { try c.encode(y, forKey: .y) }
            if width != 1 { try c.encode(width, forKey: .width) }
            if height != 1 { try c.encode(height, forKey: .height) }
        }
    }

    /// The shape a crop keeps while it is drawn: editing intent only, which no pixel depends on.
    public enum AspectRatio: Sendable, Equatable, Hashable, Codable {
        /// The oriented canvas's own shape, `W_o : H_o`.
        case original
        case free
        /// Width to height, each above zero (checked where a `GeometrySettings` takes it).
        case custom(width: Int, height: Int)

        public static let square = AspectRatio.custom(width: 1, height: 1)
        public static let fourByFive = AspectRatio.custom(width: 4, height: 5)
        public static let fiveBySeven = AspectRatio.custom(width: 5, height: 7)
        public static let threeByFour = AspectRatio.custom(width: 3, height: 4)
        public static let twoByThree = AspectRatio.custom(width: 2, height: 3)
        public static let sixteenByNine = AspectRatio.custom(width: 16, height: 9)
        public static let xpan = AspectRatio.custom(width: 65, height: 24)
        public static let presets: [AspectRatio] = [.square, .fourByFive, .fiveBySeven, .threeByFour, .twoByThree, .sixteenByNine, .xpan]

        /// Portrait for landscape (`X`). `original` and `free` have no orientation of their own and stay as they are.
        public var swapped: AspectRatio {
            guard case .custom(let width, let height) = self else { return self }
            return .custom(width: height, height: width)
        }

        public var isValid: Bool {
            guard case .custom(let width, let height) = self else { return true }
            return width > 0 && height > 0
        }

        /// Width over height on a canvas of `canvasWidth × canvasHeight` pixels; `nil` for `free`.
        public func ratio(canvasWidth: Int, canvasHeight: Int) -> Double? {
            switch self {
            case .original: Double(max(canvasWidth, 1)) / Double(max(canvasHeight, 1))
            case .free: nil
            case .custom(let width, let height): Double(width) / Double(height)
            }
        }

        private enum CodingKeys: String, CodingKey { case original, free, custom }
        private enum CustomKeys: String, CodingKey { case width, height }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            guard c.allKeys.count == 1, let key = c.allKeys.first else {
                throw ManualDevelopmentError.invalidGeometry("An aspect ratio is one of original, free or custom.")
            }
            switch key {
            case .original: self = .original
            case .free: self = .free
            case .custom:
                let values = try c.nestedContainer(keyedBy: CustomKeys.self, forKey: .custom)
                self = .custom(width: try values.decode(Int.self, forKey: .width), height: try values.decode(Int.self, forKey: .height))
                guard isValid else { throw ManualDevelopmentError.invalidGeometry("A custom aspect ratio has both sides above zero.") }
            }
        }
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .original: _ = c.nestedContainer(keyedBy: CustomKeys.self, forKey: .original)
            case .free: _ = c.nestedContainer(keyedBy: CustomKeys.self, forKey: .free)
            case .custom(let width, let height):
                var values = c.nestedContainer(keyedBy: CustomKeys.self, forKey: .custom)
                try values.encode(width, forKey: .width)
                try values.encode(height, forKey: .height)
            }
        }
    }

    // MARK: Orientation

    /// The frame's quarter turns and flips: the source turned `quarterTurns` times clockwise, then mirrored as it is then seen.
    /// Both flips together are a half turn, so that pair is written as one: each of the eight orientations has at most two names
    /// (a vertical flip is also a horizontal flip and a half turn) and the identity has one.
    public struct Orientation: Sendable, Equatable, Hashable, Codable {
        public static let identity = Orientation()
        public private(set) var quarterTurns: Int
        public private(set) var flipHorizontal: Bool
        public private(set) var flipVertical: Bool

        public init(quarterTurns: Int = 0, flipHorizontal: Bool = false, flipVertical: Bool = false) {
            var turns = ((quarterTurns % 4) + 4) % 4
            var h = flipHorizontal, v = flipVertical
            if h && v { turns = (turns + 2) % 4; h = false; v = false }
            self.quarterTurns = turns
            self.flipHorizontal = h
            self.flipVertical = v
        }

        /// Whether the canvas is the source on its side: `W_o = H`, `H_o = W`.
        public var swapsAxes: Bool { quarterTurns % 2 == 1 }
        /// Whether the picture is mirrored.
        public var isMirrored: Bool { flipHorizontal != flipVertical }

        /// The picture as seen, turned a quarter clockwise. A turn carries a flip across: a mirror left to right, turned, is a mirror
        /// top to bottom.
        public func rotatedClockwise() -> Orientation {
            Orientation(quarterTurns: quarterTurns + 1, flipHorizontal: flipVertical, flipVertical: flipHorizontal)
        }
        public func rotatedCounterClockwise() -> Orientation {
            Orientation(quarterTurns: quarterTurns + 3, flipHorizontal: flipVertical, flipVertical: flipHorizontal)
        }
        /// The picture as seen, mirrored left to right.
        public func flippedHorizontally() -> Orientation {
            Orientation(quarterTurns: quarterTurns, flipHorizontal: !flipHorizontal, flipVertical: flipVertical)
        }
        /// The picture as seen, mirrored top to bottom.
        public func flippedVertically() -> Orientation {
            Orientation(quarterTurns: quarterTurns, flipHorizontal: flipHorizontal, flipVertical: !flipVertical)
        }

        /// The orientation's linear map on centred coordinates (+y down), as `(xx, xy, yx, yy)`: `x' = xx·x + xy·y`, `y' = yx·x + yy·y`.
        /// On normalized centred coordinates it maps the unit square onto itself.
        var linear: (xx: Int, xy: Int, yx: Int, yy: Int) {
            // A clockwise quarter turn on y-down coordinates: (x, y) -> (-y, x).
            var m = (xx: 1, xy: 0, yx: 0, yy: 1)
            for _ in 0..<quarterTurns { m = (xx: -m.yx, xy: -m.yy, yx: m.xx, yy: m.xy) }
            if flipHorizontal { m = (xx: -m.xx, xy: -m.xy, yx: m.yx, yy: m.yy) }
            if flipVertical { m = (xx: m.xx, xy: m.xy, yx: -m.yx, yy: -m.yy) }
            return m
        }

        private enum CodingKeys: String, CodingKey { case quarterTurns, flipHorizontal, flipVertical }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let turns = try c.decodeIfPresent(Int.self, forKey: .quarterTurns) ?? 0
            guard (0...3).contains(turns) else { throw ManualDevelopmentError.invalidGeometry("Quarter turns are 0 to 3.") }
            self.init(quarterTurns: turns, flipHorizontal: try c.decodeIfPresent(Bool.self, forKey: .flipHorizontal) ?? false,
                      flipVertical: try c.decodeIfPresent(Bool.self, forKey: .flipVertical) ?? false)
        }
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            if quarterTurns != 0 { try c.encode(quarterTurns, forKey: .quarterTurns) }
            if flipHorizontal { try c.encode(true, forKey: .flipHorizontal) }
            if flipVertical { try c.encode(true, forKey: .flipVertical) }
        }
    }

    // MARK: Warp

    /// Lightroom's Transform sliders: a virtual camera's pitch and yaw (`vertical`, `horizontal`), then an anamorphic `aspect`, a
    /// uniform `scale` and an offset, in the oriented canvas (`GeometrySolver`).
    public struct Perspective: Sendable, Equatable, Hashable, Codable {
        public static let identity = try! Perspective()
        public static let range: ClosedRange<Float> = -100...100
        public static let scaleRange: ClosedRange<Float> = 50...200

        public private(set) var vertical: Float
        public private(set) var horizontal: Float
        public private(set) var aspect: Float
        public private(set) var scale: Float
        public private(set) var offsetX: Float
        public private(set) var offsetY: Float

        public init(vertical: Float = 0, horizontal: Float = 0, aspect: Float = 0, scale: Float = 100,
                    offsetX: Float = 0, offsetY: Float = 0) throws {
            guard [vertical, horizontal, aspect, offsetX, offsetY].allSatisfy({ $0.isFinite && Self.range.contains($0) }) else {
                throw ManualDevelopmentError.invalidGeometry("Vertical, Horizontal, Aspect and the offsets are -100 to 100.")
            }
            guard scale.isFinite, Self.scaleRange.contains(scale) else {
                throw ManualDevelopmentError.invalidGeometry("Scale is 50 to 200.")
            }
            self.vertical = vertical + 0
            self.horizontal = horizontal + 0
            self.aspect = aspect + 0
            self.scale = scale
            self.offsetX = offsetX + 0
            self.offsetY = offsetY + 0
        }

        /// Whether the sliders after the keystone (`aspect`, `scale`, the offsets) are at their defaults.
        public var hasIdentityRefinement: Bool { aspect == 0 && scale == 100 && offsetX == 0 && offsetY == 0 }

        private enum CodingKeys: String, CodingKey { case vertical, horizontal, aspect, scale, offsetX, offsetY }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(vertical: c.decodeIfPresent(Float.self, forKey: .vertical) ?? 0,
                          horizontal: c.decodeIfPresent(Float.self, forKey: .horizontal) ?? 0,
                          aspect: c.decodeIfPresent(Float.self, forKey: .aspect) ?? 0,
                          scale: c.decodeIfPresent(Float.self, forKey: .scale) ?? 100,
                          offsetX: c.decodeIfPresent(Float.self, forKey: .offsetX) ?? 0,
                          offsetY: c.decodeIfPresent(Float.self, forKey: .offsetY) ?? 0)
        }
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            if vertical != 0 { try c.encode(vertical, forKey: .vertical) }
            if horizontal != 0 { try c.encode(horizontal, forKey: .horizontal) }
            if aspect != 0 { try c.encode(aspect, forKey: .aspect) }
            if scale != 100 { try c.encode(scale, forKey: .scale) }
            if offsetX != 0 { try c.encode(offsetX, forKey: .offsetX) }
            if offsetY != 0 { try c.encode(offsetY, forKey: .offsetY) }
        }
    }

    /// A line drawn along an edge that should be vertical or horizontal (Guided Upright), its ends in normalized oriented-canvas
    /// coordinates. Ends may lie outside the picture, within `MaskSpace.coordinateRange`.
    public struct GuideLine: Sendable, Equatable, Hashable, Codable {
        public enum Axis: String, Sendable, Codable, CaseIterable { case vertical, horizontal }
        public static let minimumLength: Float = 1e-3

        public let axis: Axis
        public let start: MaskPoint
        public let end: MaskPoint

        public init(axis: Axis, start: MaskPoint, end: MaskPoint) throws {
            let range = MaskSpace.coordinateRange
            guard [start.x, start.y, end.x, end.y].allSatisfy({ $0.isFinite && range.contains($0) }) else {
                throw ManualDevelopmentError.invalidGeometry("A guide's ends are finite and near the picture.")
            }
            guard hypot(end.x - start.x, end.y - start.y) >= Self.minimumLength else {
                throw ManualDevelopmentError.invalidGeometry("A guide has two distinct ends.")
            }
            self.axis = axis
            self.start = MaskPoint(x: start.x + 0, y: start.y + 0)
            self.end = MaskPoint(x: end.x + 0, y: end.y + 0)
        }

        private enum CodingKeys: String, CodingKey { case axis, start, end }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(axis: c.decode(Axis.self, forKey: .axis), start: c.decode(MaskPoint.self, forKey: .start),
                          end: c.decode(MaskPoint.self, forKey: .end))
        }
    }

    /// Four points of the oriented canvas, in normalized coordinates, that the warp takes to the canvas's four corners (`topLeft` to
    /// the top left, and so on). They go round clockwise as seen (+y down) and enclose a strictly convex quadrilateral.
    public struct CornerQuad: Sendable, Equatable, Hashable, Codable {
        public static let minimumArea: Float = 0.01
        public let topLeft: MaskPoint
        public let topRight: MaskPoint
        public let bottomRight: MaskPoint
        public let bottomLeft: MaskPoint

        public init(topLeft: MaskPoint, topRight: MaskPoint, bottomRight: MaskPoint, bottomLeft: MaskPoint) throws {
            let corners = [topLeft, topRight, bottomRight, bottomLeft]
            let range = MaskSpace.coordinateRange
            guard corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite && range.contains($0.x) && range.contains($0.y) }) else {
                throw ManualDevelopmentError.invalidGeometry("A quad's corners are finite and near the picture.")
            }
            // Every turn the same way, clockwise as seen on y-down coordinates (a positive cross product), so the labels cannot
            // mirror the picture.
            var area: Double = 0
            for i in 0..<4 {
                let a = corners[i], b = corners[(i + 1) % 4], c = corners[(i + 2) % 4]
                let turn = Double(b.x - a.x) * Double(c.y - b.y) - Double(b.y - a.y) * Double(c.x - b.x)
                guard turn > 1e-9 else {
                    throw ManualDevelopmentError.invalidGeometry("A quad's corners go clockwise round a convex shape.")
                }
                area += Double(a.x) * Double(b.y) - Double(b.x) * Double(a.y)
            }
            guard area / 2 >= Double(Self.minimumArea) else {
                throw ManualDevelopmentError.invalidGeometry("A quad covers at least 1% of the picture.")
            }
            self.topLeft = MaskPoint(x: topLeft.x + 0, y: topLeft.y + 0)
            self.topRight = MaskPoint(x: topRight.x + 0, y: topRight.y + 0)
            self.bottomRight = MaskPoint(x: bottomRight.x + 0, y: bottomRight.y + 0)
            self.bottomLeft = MaskPoint(x: bottomLeft.x + 0, y: bottomLeft.y + 0)
        }

        public var corners: [MaskPoint] { [topLeft, topRight, bottomRight, bottomLeft] }

        private enum CodingKeys: String, CodingKey { case topLeft, topRight, bottomRight, bottomLeft }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(topLeft: c.decode(MaskPoint.self, forKey: .topLeft), topRight: c.decode(MaskPoint.self, forKey: .topRight),
                          bottomRight: c.decode(MaskPoint.self, forKey: .bottomRight),
                          bottomLeft: c.decode(MaskPoint.self, forKey: .bottomLeft))
        }
    }

    /// How the warp is made: the sliders alone, or a solved homography that `Perspective`'s aspect, scale and offsets refine.
    public enum WarpMode: Sendable, Equatable, Hashable, Codable {
        case sliders
        /// Two to four guides (checked where a `GeometrySettings` takes them).
        case guided([GuideLine])
        case quad(CornerQuad)

        public static let guideCount: ClosedRange<Int> = 2...4

        private enum CodingKeys: String, CodingKey { case sliders, guided, quad }
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            guard c.allKeys.count == 1, let key = c.allKeys.first else {
                throw ManualDevelopmentError.invalidGeometry("A warp is one of sliders, guided or quad.")
            }
            switch key {
            case .sliders: self = .sliders
            case .guided:
                let lines = try c.decode([GuideLine].self, forKey: .guided)
                guard Self.guideCount.contains(lines.count) else {
                    throw ManualDevelopmentError.invalidGeometry("Guided Upright takes 2 to 4 guides.")
                }
                self = .guided(lines)
            case .quad: self = .quad(try c.decode(CornerQuad.self, forKey: .quad))
            }
        }
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .sliders: try c.encode([String: Int](), forKey: .sliders)
            case .guided(let lines): try c.encode(lines, forKey: .guided)
            case .quad(let quad): try c.encode(quad, forKey: .quad)
            }
        }
    }

    // MARK: Controls

    /// The Crop tab's sliders.
    public enum Control: String, CaseIterable, Sendable {
        case straighten
        case vertical, horizontal, aspect, scale
        case offsetX = "offset-x", offsetY = "offset-y"

        public var title: String {
            switch self {
            case .straighten: "Straighten"
            case .vertical: "Vertical"
            case .horizontal: "Horizontal"
            case .aspect: "Aspect"
            case .scale: "Scale"
            case .offsetX: "X Offset"
            case .offsetY: "Y Offset"
            }
        }
        public var range: ClosedRange<Float> {
            switch self {
            case .straighten: GeometrySettings.straightenRange
            case .scale: Perspective.scaleRange
            case .vertical, .horizontal, .aspect, .offsetX, .offsetY: Perspective.range
            }
        }
        public var step: Float { self == .straighten ? 0.01 : 1 }
        public var defaultValue: Float { GeometrySettings.identity.value(for: self) }
    }

    // MARK: The settings

    public static let identity = GeometrySettings()
    public static let straightenRange: ClosedRange<Float> = -45...45

    public private(set) var crop: CropRect
    /// The framing before Straighten borrowed room at the edges. Only kept while the fit differs from it, which under a
    /// warp it can at level too.
    /// A manual trim can land on exactly the same rectangle as an automatic fit, so the rectangle alone
    /// cannot tell us what to restore when the angle comes back.
    public private(set) var straightenReference: CropRect?
    public private(set) var aspectLock: AspectRatio
    public private(set) var orientation: Orientation
    /// Degrees, clockwise as seen.
    public private(set) var straighten: Float
    public private(set) var perspective: Perspective
    public private(set) var warpMode: WarpMode
    /// Whether a rotation or a warp brings the crop back inside the picture (`constrainedCrop`). Editing intent only.
    public private(set) var constrainToImage: Bool

    private init() {
        crop = .full; aspectLock = .original; orientation = .identity; straighten = 0; perspective = .identity
        warpMode = .sliders; constrainToImage = true
    }

    public init(crop: CropRect = .full, aspectLock: AspectRatio = .original, orientation: Orientation = .identity,
                straighten: Float = 0, perspective: Perspective = .identity, warpMode: WarpMode = .sliders,
                constrainToImage: Bool = true) throws {
        guard aspectLock.isValid else {
            throw ManualDevelopmentError.invalidGeometry("A custom aspect ratio has both sides above zero.")
        }
        guard straighten.isFinite, Self.straightenRange.contains(straighten) else {
            throw ManualDevelopmentError.invalidGeometry("Straighten is -45° to 45°.")
        }
        if case .guided(let lines) = warpMode, !WarpMode.guideCount.contains(lines.count) {
            throw ManualDevelopmentError.invalidGeometry("Guided Upright takes 2 to 4 guides.")
        }
        self.crop = crop
        self.aspectLock = aspectLock
        self.orientation = orientation
        self.straighten = straighten + 0
        self.perspective = perspective
        self.warpMode = warpMode
        self.constrainToImage = constrainToImage
    }

    /// Whether the stage has nothing to do: the whole canvas, upright, unwarped. The aspect lock and Constrain to Image are intent
    /// for the next edit and change no pixel.
    public var isIdentity: Bool {
        crop == .full && orientation == .identity && straighten == 0 && perspective == .identity && warpMode == .sliders
    }

    /// Whether every output pixel is a source pixel: a crop, quarter turns and flips, nothing resampled.
    public var isExactPixelMap: Bool { straighten == 0 && perspective == .identity && warpMode == .sliders }

    /// These settings with the intent no pixel depends on (the aspect lock, Constrain to Image) at its defaults: what a render's
    /// identity keys on, as `LensSettings.ignoringInactiveHue` is.
    public var ignoringInactiveState: GeometrySettings {
        var copy = self
        copy.straightenReference = nil
        copy.aspectLock = .original
        copy.constrainToImage = true
        return copy
    }

    public func value(for control: Control) -> Float {
        switch control {
        case .straighten: straighten
        case .vertical: perspective.vertical
        case .horizontal: perspective.horizontal
        case .aspect: perspective.aspect
        case .scale: perspective.scale
        case .offsetX: perspective.offsetX
        case .offsetY: perspective.offsetY
        }
    }

    public func setting(_ control: Control, to value: Float) throws -> GeometrySettings {
        let p = perspective
        switch control {
        case .straighten: return try settingStraighten(value)
        case .vertical:
            return settingPerspective(try Perspective(vertical: value, horizontal: p.horizontal, aspect: p.aspect, scale: p.scale,
                                                      offsetX: p.offsetX, offsetY: p.offsetY))
        case .horizontal:
            return settingPerspective(try Perspective(vertical: p.vertical, horizontal: value, aspect: p.aspect, scale: p.scale,
                                                      offsetX: p.offsetX, offsetY: p.offsetY))
        case .aspect:
            return settingPerspective(try Perspective(vertical: p.vertical, horizontal: p.horizontal, aspect: value, scale: p.scale,
                                                      offsetX: p.offsetX, offsetY: p.offsetY))
        case .scale:
            return settingPerspective(try Perspective(vertical: p.vertical, horizontal: p.horizontal, aspect: p.aspect, scale: value,
                                                      offsetX: p.offsetX, offsetY: p.offsetY))
        case .offsetX:
            return settingPerspective(try Perspective(vertical: p.vertical, horizontal: p.horizontal, aspect: p.aspect, scale: p.scale,
                                                      offsetX: value, offsetY: p.offsetY))
        case .offsetY:
            return settingPerspective(try Perspective(vertical: p.vertical, horizontal: p.horizontal, aspect: p.aspect, scale: p.scale,
                                                      offsetX: p.offsetX, offsetY: value))
        }
    }

    public func settingCrop(_ crop: CropRect) -> GeometrySettings {
        var copy = self
        if crop != self.crop { copy.straightenReference = nil }
        copy.crop = crop
        return copy
    }

    /// A crop asked for by its rectangle, as an agent's is: the framing itself, even where it is the rectangle a turn had
    /// already fitted. Straighten taken back then keeps it, where `settingCrop` with the same rectangle would leave the
    /// larger frame the turn began from to come back.
    public func settingRequestedCrop(_ crop: CropRect) -> GeometrySettings {
        var copy = settingCrop(crop)
        copy.straightenReference = nil
        return copy
    }

    public func settingAspectLock(_ aspectLock: AspectRatio) throws -> GeometrySettings {
        guard aspectLock.isValid else {
            throw ManualDevelopmentError.invalidGeometry("A custom aspect ratio has both sides above zero.")
        }
        var copy = self
        copy.aspectLock = aspectLock
        return copy
    }

    public func settingStraighten(_ degrees: Float) throws -> GeometrySettings {
        guard degrees.isFinite, Self.straightenRange.contains(degrees) else {
            throw ManualDevelopmentError.invalidGeometry("Straighten is -45° to 45°.")
        }
        var copy = self
        if degrees != straighten { copy.straightenReference = nil }
        copy.straighten = degrees + 0
        return copy
    }

    /// An interactive turn fits the requested framing afresh at every angle, including across gestures
    /// and saved edits. A covered rectangle stays pixel-for-pixel unchanged. A new crop or warp becomes
    /// the starting point of the next turn.
    public func straightened(to degrees: Float, sourceWidth: Int, sourceHeight: Int) throws -> GeometrySettings {
        var next = try settingStraighten(degrees)
        guard constrainToImage else { return next }
        let requested = straightenReference ?? crop
        next.crop = requested
        next.straightenReference = nil
        let canvas = try ResolvedGeometry(next, sourceWidth: sourceWidth, sourceHeight: sourceHeight, applyCrop: false)
        guard !canvas.containsCrop(requested) else { return next }
        // The actual framing is authoritative, including a free crop or an older edit whose lock
        // describes the next resize and differs from the current rectangle.
        var fit = next
        fit.aspectLock = .free
        next.crop = try GeometrySolver.constrainedCrop(fit, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        // At the minimum extent the general solver can clamp one axis independently.
        // A turn must never silently replace the requested proportions.
        guard next.crop.isFittedTurn(of: requested) else {
            throw ManualDevelopmentError.invalidGeometry("This shape won’t fit at that angle. Use a smaller angle or a wider crop.")
        }
        guard canvas.containsCrop(next.crop) else {
            throw ManualDevelopmentError.invalidGeometry("No crop fits at this angle. Reduce the angle or the perspective correction.")
        }
        // Kept at level too: a warp can leave the request uncovered there, and the next turn fits the request, not this fit.
        next.straightenReference = requested
        return next
    }

    public func settingPerspective(_ perspective: Perspective) -> GeometrySettings {
        var copy = self
        if perspective != self.perspective { copy.straightenReference = nil }
        copy.perspective = perspective
        return copy
    }

    public func settingWarpMode(_ warpMode: WarpMode) throws -> GeometrySettings {
        if case .guided(let lines) = warpMode, !WarpMode.guideCount.contains(lines.count) {
            throw ManualDevelopmentError.invalidGeometry("Guided Upright takes 2 to 4 guides.")
        }
        var copy = self
        if warpMode != self.warpMode { copy.straightenReference = nil }
        copy.warpMode = warpMode
        return copy
    }

    public func settingConstrainToImage(_ constrain: Bool) -> GeometrySettings {
        var copy = self
        if !constrain { copy.straightenReference = nil }
        copy.constrainToImage = constrain
        return copy
    }

    /// These settings turned or flipped to `orientation`, with what is stated on the canvas carried along so the picture is turned
    /// or flipped as a whole: the crop, a quad's corners and the guides move with it, and a mirror reverses the straighten. The
    /// Transform sliders keep their values and act on the new canvas's axes.
    public func settingOrientation(_ orientation: Orientation) -> GeometrySettings {
        let delta = Self.normalizedChange(from: self.orientation, to: orientation)
        var copy = self
        copy.orientation = orientation
        guard delta.xx != 1 || delta.xy != 0 || delta.yx != 0 || delta.yy != 1 else { return copy }
        func map(_ p: MaskPoint) -> MaskPoint {
            let x = Double(p.x) - 0.5, y = Double(p.y) - 0.5
            return MaskPoint(x: Float(Double(delta.xx) * x + Double(delta.xy) * y + 0.5) + 0,
                             y: Float(Double(delta.yx) * x + Double(delta.yy) * y + 0.5) + 0)
        }
        let swaps = delta.xy != 0
        func turned(_ rect: CropRect) -> CropRect {
            let width = swaps ? rect.height : rect.width, height = swaps ? rect.width : rect.height
            let a = map(MaskPoint(x: rect.x, y: rect.y)), b = map(MaskPoint(x: rect.x + rect.width, y: rect.y + rect.height))
            return (try? CropRect(x: min(max(min(a.x, b.x), 0), 1 - width), y: min(max(min(a.y, b.y), 0), 1 - height),
                                  width: width, height: height)) ?? rect
        }
        copy.crop = turned(crop)
        copy.straightenReference = straightenReference.map(turned)
        if swaps { copy.aspectLock = aspectLock.swapped }
        let mirrored = delta.xx * delta.yy - delta.xy * delta.yx < 0
        if mirrored { copy.straighten = -straighten + 0 }
        switch warpMode {
        case .sliders: break
        case .guided(let lines):
            copy.warpMode = .guided(lines.map { line in
                let swaps = delta.xy != 0
                let axis: GuideLine.Axis = swaps ? (line.axis == .vertical ? .horizontal : .vertical) : line.axis
                return (try? GuideLine(axis: axis, start: map(line.start), end: map(line.end))) ?? line
            })
        case .quad(let quad):
            // Each corner goes to the canvas corner its old corner turned into.
            let canvas: [MaskPoint] = [MaskPoint(x: 0, y: 0), MaskPoint(x: 1, y: 0), MaskPoint(x: 1, y: 1), MaskPoint(x: 0, y: 1)]
            var moved = quad.corners
            for (index, corner) in quad.corners.enumerated() {
                let target = map(canvas[index])
                guard let slot = canvas.firstIndex(where: { abs($0.x - target.x) < 1e-3 && abs($0.y - target.y) < 1e-3 }) else { continue }
                moved[slot] = map(corner)
            }
            if let turned = try? CornerQuad(topLeft: moved[0], topRight: moved[1], bottomRight: moved[2], bottomLeft: moved[3]) {
                copy.warpMode = .quad(turned)
            }
        }
        return copy
    }

    /// The map on normalized centred canvas coordinates from `old`'s canvas to `new`'s: `new ∘ old⁻¹`.
    static func normalizedChange(from old: Orientation, to new: Orientation) -> (xx: Int, xy: Int, yx: Int, yy: Int) {
        let a = new.linear, b = old.linear
        // `b` is orthogonal with entries in {-1, 0, 1}: its inverse is its transpose.
        let bi = (xx: b.xx, xy: b.yx, yx: b.xy, yy: b.yy)
        return (xx: a.xx * bi.xx + a.xy * bi.yx, xy: a.xx * bi.xy + a.xy * bi.yy,
                yx: a.yx * bi.xx + a.yy * bi.yx, yy: a.yx * bi.xy + a.yy * bi.yy)
    }

    /// The largest crop of the locked shape (the crop's own shape when the lock is Free) that lies inside the turned and warped
    /// picture and inside the canvas, no larger than the crop now, as near the crop's centre as it can be (`GeometrySolver`).
    /// The crop as it is when the warp cannot be resolved.
    public func constrainedCrop(sourceWidth: Int, sourceHeight: Int) -> CropRect {
        (try? GeometrySolver.constrainedCrop(self, sourceWidth: sourceWidth, sourceHeight: sourceHeight)) ?? crop
    }

    /// These settings with `constrainedCrop` when Constrain to Image is on, and as they are when it is off.
    public func constrained(sourceWidth: Int, sourceHeight: Int) -> GeometrySettings {
        constrainToImage ? settingCrop(constrainedCrop(sourceWidth: sourceWidth, sourceHeight: sourceHeight)) : self
    }

    // MARK: Coding

    private enum CodingKeys: String, CodingKey {
        case crop, aspectLock, orientation, straighten, perspective, warpMode, constrainToImage, straightenReference
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(crop: c.decodeIfPresent(CropRect.self, forKey: .crop) ?? .full,
                      aspectLock: c.decodeIfPresent(AspectRatio.self, forKey: .aspectLock) ?? .original,
                      orientation: c.decodeIfPresent(Orientation.self, forKey: .orientation) ?? .identity,
                      straighten: c.decodeIfPresent(Float.self, forKey: .straighten) ?? 0,
                      perspective: c.decodeIfPresent(Perspective.self, forKey: .perspective) ?? .identity,
                      warpMode: c.decodeIfPresent(WarpMode.self, forKey: .warpMode) ?? .sliders,
                      constrainToImage: c.decodeIfPresent(Bool.self, forKey: .constrainToImage) ?? true)
        if constrainToImage, let reference = try c.decodeIfPresent(CropRect.self, forKey: .straightenReference) {
            guard crop.isFittedTurn(of: reference) else {
                throw ManualDevelopmentError.invalidGeometry("The saved straighten frame doesn’t match the crop.")
            }
            if reference != crop { straightenReference = reference }
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if crop != .full { try c.encode(crop, forKey: .crop) }
        try c.encodeIfPresent(straightenReference, forKey: .straightenReference)
        if aspectLock != .original { try c.encode(aspectLock, forKey: .aspectLock) }
        if orientation != .identity { try c.encode(orientation, forKey: .orientation) }
        if straighten != 0 { try c.encode(straighten, forKey: .straighten) }
        if perspective != .identity { try c.encode(perspective, forKey: .perspective) }
        if warpMode != .sliders { try c.encode(warpMode, forKey: .warpMode) }
        if !constrainToImage { try c.encode(false, forKey: .constrainToImage) }
    }
}
