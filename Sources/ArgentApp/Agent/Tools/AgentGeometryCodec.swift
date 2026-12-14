import ArgentAgent
import ArgentCore
import ArgentRoll

enum AgentGeometryCodec {
    static func nativeSourceDimensions(for frame: Frame) -> (width: Int, height: Int)? {
        guard let size = FrameNativeSize.measure(frame.baseURL) else { return nil }
        return (size.width, size.height)
    }

    static func validationSourceDimensions(for frame: Frame) -> (width: Int, height: Int) {
        nativeSourceDimensions(for: frame) ?? FrameAspect.sourceDimensions(for: frame)
    }

    static func encode(_ geometry: GeometrySettings) -> AgentValue {
        let crop = geometry.crop, orientation = geometry.orientation, perspective = geometry.perspective
        var fields: AgentObject = [
            "crop": .object([
                "x": .number(Double(crop.x)), "y": .number(Double(crop.y)),
                "width": .number(Double(crop.width)), "height": .number(Double(crop.height)),
            ]),
            "aspect_lock": .string(formatAspectLock(geometry.aspectLock)),
            "quarter_turns": .integer(Int64(orientation.quarterTurns)),
            "flip_horizontal": .bool(orientation.flipHorizontal),
            "flip_vertical": .bool(orientation.flipVertical),
            "straighten": .number(Double(geometry.straighten)),
            "constrain_to_image": .bool(geometry.constrainToImage),
            "perspective": .object([
                "vertical": .number(Double(perspective.vertical)), "horizontal": .number(Double(perspective.horizontal)),
                "aspect": .number(Double(perspective.aspect)), "scale": .number(Double(perspective.scale)),
                "offset_x": .number(Double(perspective.offsetX)), "offset_y": .number(Double(perspective.offsetY)),
            ]),
            "guided_lines": .null,
            "quad": .null,
        ]
        switch geometry.warpMode {
        case .sliders:
            fields["warp_mode"] = .string("sliders")
        case .guided(let lines):
            fields["warp_mode"] = .string("guided")
            fields["guided_lines"] = .array(lines.map { line in
                .object(["axis": .string(line.axis.rawValue), "start": encodePoint(line.start), "end": encodePoint(line.end)])
            })
        case .quad(let quad):
            fields["warp_mode"] = .string("quad")
            fields["quad"] = .object([
                "top_left": encodePoint(quad.topLeft), "top_right": encodePoint(quad.topRight),
                "bottom_right": encodePoint(quad.bottomRight), "bottom_left": encodePoint(quad.bottomLeft),
            ])
        }
        return .object(fields)
    }

    static func outputDimensions(for frame: Frame, geometry: GeometrySettings) -> AgentValue {
        guard let (width, height) = nativeSourceDimensions(for: frame) else { return .null }
        let size = CropSizing(source: .init(width: width, height: height), settings: geometry).pixels
        return encodeDimensions(width: size.width, height: size.height)
    }

    static func formatAspectLock(_ aspect: GeometrySettings.AspectRatio) -> String {
        switch aspect {
        case .original: "original"
        case .free: "free"
        case .custom(let width, let height): "\(width):\(height)"
        }
    }

    static func parseAspectLock(_ string: String) -> GeometrySettings.AspectRatio? {
        switch string {
        case "original": return .original
        case "free": return .free
        default:
            let parts = string.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ part in
                !part.isEmpty && part.first != "0" && part.utf8.allSatisfy { (48...57).contains($0) }
            }), let width = Int(parts[0]), let height = Int(parts[1]), width > 0, height > 0 else { return nil }
            return .custom(width: width, height: height)
        }
    }

    private static func encodeDimensions(width: Int, height: Int) -> AgentValue {
        .object(["width": .integer(Int64(width)), "height": .integer(Int64(height))])
    }

    private static func encodePoint(_ point: MaskPoint) -> AgentValue {
        .object(["x": .number(Double(point.x)), "y": .number(Double(point.y))])
    }
}

struct AgentGeometryPatch {
    private let crop: GeometrySettings.CropRect?
    private let aspectLock: GeometrySettings.AspectRatio?
    private let quarterTurns: Int?
    private let flipHorizontal: Bool?
    private let flipVertical: Bool?
    private let straighten: Float?
    private let constrainToImage: Bool?
    private let perspective: [String: Float]
    private let warp: (mode: GeometrySettings.WarpMode, field: String)?

    init(_ fields: AgentObject) throws {
        let allowed = ["crop", "aspect_lock", "quarter_turns", "flip_horizontal", "flip_vertical", "straighten",
                       "constrain_to_image", "perspective", "guided_lines", "quad"]
        guard !fields.isEmpty else { throw Self.refusal(.invalidArguments) }
        if let key = fields.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw Self.refusal(.invalidArguments, field: key)
        }
        if fields["guided_lines"] != nil, fields["quad"] != nil {
            throw Self.refusal(.invalidArguments, next: "Send either guided_lines or quad, not both.")
        }

        crop = try fields["crop"].map(Self.parseCrop)
        aspectLock = try fields["aspect_lock"].map { value in
            guard case .string(let raw) = value, let lock = AgentGeometryCodec.parseAspectLock(raw) else {
                throw Self.refusal(.invalidArguments, field: "aspect_lock")
            }
            return lock
        }
        quarterTurns = try fields["quarter_turns"].map { value in
            let turns = try Self.number(value, field: "quarter_turns")
            guard turns.rounded(.towardZero) == turns else { throw Self.refusal(.invalidArguments, field: "quarter_turns") }
            guard (0...3).contains(turns) else { throw Self.refusal(.outOfRange, field: "quarter_turns") }
            return Int(turns)
        }
        flipHorizontal = try Self.boolean("flip_horizontal", in: fields)
        flipVertical = try Self.boolean("flip_vertical", in: fields)
        straighten = try fields["straighten"].map {
            try Self.rangedNumber($0, in: GeometrySettings.straightenRange, field: "straighten")
        }
        constrainToImage = try Self.boolean("constrain_to_image", in: fields)
        perspective = try fields["perspective"].map(Self.parsePerspective) ?? [:]
        if let guided = fields["guided_lines"] {
            warp = (try Self.parseGuided(guided), "guided_lines")
        } else if let quad = fields["quad"] {
            warp = (try Self.parseQuad(quad), "quad")
        } else {
            warp = nil
        }
    }

    func applying(to current: GeometrySettings, for frame: Frame) throws -> GeometrySettings {
        let (width, height) = AgentGeometryCodec.validationSourceDimensions(for: frame)
        func validate(_ geometry: GeometrySettings, applyCrop: Bool) throws {
            do {
                _ = try ResolvedGeometry(geometry, sourceWidth: width, sourceHeight: height, applyCrop: applyCrop)
            } catch {
                throw invalidGeometryRefusal()
            }
        }

        var orientationChanged = false
        var next = current
        if quarterTurns != nil || flipHorizontal != nil || flipVertical != nil {
            let orientation = current.orientation
            let target = GeometrySettings.Orientation(quarterTurns: quarterTurns ?? orientation.quarterTurns,
                                                      flipHorizontal: flipHorizontal ?? orientation.flipHorizontal,
                                                      flipVertical: flipVertical ?? orientation.flipVertical)
            orientationChanged = target != orientation
            if orientationChanged { next = next.settingOrientation(target) }
        }
        if let constrainToImage { next = next.settingConstrainToImage(constrainToImage) }
        if let aspectLock { next = try next.settingAspectLock(aspectLock) }
        let turnsOnly = crop == nil && aspectLock == nil && perspective.isEmpty && warp == nil && straighten != nil
        if let straighten {
            if turnsOnly {
                do {
                    next = try next.straightened(to: straighten, sourceWidth: width, sourceHeight: height)
                } catch {
                    throw invalidGeometryRefusal()
                }
            } else {
                next = try next.settingStraighten(straighten)
            }
        }
        if !perspective.isEmpty {
            let previous = next.perspective
            next = next.settingPerspective(try .init(vertical: perspective["vertical"] ?? previous.vertical,
                horizontal: perspective["horizontal"] ?? previous.horizontal, aspect: perspective["aspect"] ?? previous.aspect,
                scale: perspective["scale"] ?? previous.scale, offsetX: perspective["offset_x"] ?? previous.offsetX,
                offsetY: perspective["offset_y"] ?? previous.offsetY))
        }
        if let warp { next = try next.settingWarpMode(warp.mode) }
        let transformChanged = straighten != nil || !perspective.isEmpty || warp != nil || constrainToImage == true
        if let crop {
            // The rectangle the frame already has is the frame read and sent back, which changes nothing: under a turn it
            // stays the turn's own fit, and the frame the turn began from comes back with the angle. A crop to keep at
            // another angle is sent with that angle.
            next = next.settingCrop(crop)
            if next.constrainToImage {
                let resolved: ResolvedGeometry
                do {
                    resolved = try ResolvedGeometry(next, sourceWidth: width, sourceHeight: height, applyCrop: false)
                } catch {
                    throw invalidGeometryRefusal()
                }
                guard resolved.containsCrop(crop) else {
                    throw Self.refusal(.outOfRange, field: "crop",
                        next: "Keep crop inside the transformed image, omit crop to auto-constrain, or set constrain_to_image to false.")
                }
            }
        } else if !turnsOnly && next.constrainToImage && (transformChanged || orientationChanged) {
            // The crop solver keeps the previous crop when it cannot resolve a warp.
            let resolved: ResolvedGeometry
            do {
                resolved = try ResolvedGeometry(next, sourceWidth: width, sourceHeight: height, applyCrop: false)
            } catch {
                throw invalidGeometryRefusal()
            }
            if transformChanged || !resolved.containsCrop(next.crop) {
                next = next.constrained(sourceWidth: width, sourceHeight: height)
            }
        }
        if !next.isIdentity { try validate(next, applyCrop: true) }
        return next
    }

    private func invalidGeometryRefusal() -> AgentFrameEditRefusal {
        let field: String?
        if let warp { field = warp.field }
        else if !perspective.isEmpty { field = "perspective" }
        else if crop != nil { field = "crop" }
        else { field = nil }
        return Self.refusal(.invalidArguments, field: field,
                            next: "Adjust the geometry values so the warp stays non-degenerate and inside the horizon.")
    }

    private static func parseCrop(_ value: AgentValue) throws -> GeometrySettings.CropRect {
        let key = "crop"
        guard case .object(let fields) = value, fields.count == 4 else { throw refusal(.invalidArguments, field: key) }
        let x = try number(fields["x"], field: key), y = try number(fields["y"], field: key)
        let width = try number(fields["width"], field: key), height = try number(fields["height"], field: key)
        do {
            return try .init(x: Float(x), y: Float(y), width: Float(width), height: Float(height))
        } catch is ManualDevelopmentError {
            throw refusal(.outOfRange, field: key,
                next: "Keep crop within 0 to 1 with width and height at least 0.05 and x + width <= 1, y + height <= 1.")
        }
    }

    private static func parsePerspective(_ value: AgentValue) throws -> [String: Float] {
        let keys = ["vertical", "horizontal", "aspect", "scale", "offset_x", "offset_y"]
        guard case .object(let fields) = value, !fields.isEmpty, fields.keys.allSatisfy(keys.contains) else {
            throw refusal(.invalidArguments, field: "perspective")
        }
        var result: [String: Float] = [:]
        for key in keys {
            guard let value = fields[key] else { continue }
            let range = key == "scale" ? GeometrySettings.Perspective.scaleRange : GeometrySettings.Perspective.range
            result[key] = try rangedNumber(value, in: range, field: "perspective.\(key)")
        }
        return result
    }

    private static func parseGuided(_ value: AgentValue) throws -> GeometrySettings.WarpMode {
        let field = "guided_lines"
        if value == .null { return .sliders }
        let invalid = refusal(.invalidArguments, field: field,
            next: "Send 2 to 4 distinct vertical or horizontal guide lines that define a non-degenerate warp.")
        guard case .array(let lines) = value, GeometrySettings.WarpMode.guideCount.contains(lines.count) else { throw invalid }
        do {
            return .guided(try lines.map { line in
                guard case .object(let fields) = line, fields.count == 3, case .string(let raw) = fields["axis"],
                      let axis = GeometrySettings.GuideLine.Axis(rawValue: raw) else { throw invalid }
                let start = try point(fields["start"], field: field), end = try point(fields["end"], field: field)
                return try GeometrySettings.GuideLine(axis: axis, start: start, end: end)
            })
        } catch is ManualDevelopmentError {
            throw invalid
        }
    }

    private static func parseQuad(_ value: AgentValue) throws -> GeometrySettings.WarpMode {
        let field = "quad"
        if value == .null { return .sliders }
        guard case .object(let fields) = value, fields.count == 4 else { throw refusal(.invalidArguments, field: field) }
        let topLeft = try point(fields["top_left"], field: field), topRight = try point(fields["top_right"], field: field)
        let bottomRight = try point(fields["bottom_right"], field: field), bottomLeft = try point(fields["bottom_left"], field: field)
        do {
            return .quad(try .init(topLeft: topLeft, topRight: topRight, bottomRight: bottomRight, bottomLeft: bottomLeft))
        } catch is ManualDevelopmentError {
            throw refusal(.invalidArguments, field: field,
                          next: "Send four corners ordered clockwise around a convex quadrilateral covering at least 1% of the picture.")
        }
    }

    private static func point(_ value: AgentValue?, field: String) throws -> MaskPoint {
        guard case .object(let fields) = value, fields.count == 2 else { throw refusal(.invalidArguments, field: field) }
        return try MaskPoint(x: rangedNumber(fields["x"], in: MaskSpace.coordinateRange, field: field),
                             y: rangedNumber(fields["y"], in: MaskSpace.coordinateRange, field: field))
    }

    private static func boolean(_ key: String, in fields: AgentObject) throws -> Bool? {
        guard let value = fields[key] else { return nil }
        guard case .bool(let flag) = value else { throw refusal(.invalidArguments, field: key) }
        return flag
    }

    private static func rangedNumber(_ value: AgentValue?, in range: ClosedRange<Float>, field: String) throws -> Float {
        let raw = try number(value, field: field)
        guard (Double(range.lowerBound)...Double(range.upperBound)).contains(raw) else {
            throw refusal(.outOfRange, field: field)
        }
        return Float(raw)
    }

    private static func number(_ value: AgentValue?, field: String) throws -> Double {
        switch value {
        case .integer(let integer): return Double(integer)
        case .number(let number) where number.isFinite: return number
        default: throw refusal(.invalidArguments, field: field)
        }
    }

    private static func refusal(_ code: AgentCode, field: String? = nil, next: String? = nil) -> AgentFrameEditRefusal {
        let path = field.map { "arguments.geometry.\($0)" } ?? "arguments.geometry"
        var fields: AgentObject = ["field": .string(path)]
        fields["next"] = next.map(AgentValue.string)
        return AgentFrameEditRefusal(code: code, fields: fields)
    }
}
