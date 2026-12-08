import AppKit
import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation
import Observation
import simd

enum CropGridMode: Int, CaseIterable, Sendable {
    case thirds, golden, diagonal, alignment, off

    var title: String {
        switch self {
        case .thirds: "Rule of Thirds"
        case .golden: "Golden Ratio"
        case .diagonal: "Diagonal"
        case .alignment: "Alignment Grid"
        case .off: "Off"
        }
    }

    var next: CropGridMode { Self.allCases[(rawValue + 1) % Self.allCases.count] }
}

enum CropTool: Equatable, Sendable {
    case crop, level, guided, quad

    /// The face of Crop's page that has the tool's button (`CropFace`); none for the crop itself, which is under both.
    var face: CropFace? {
        switch self {
        case .crop: nil
        case .level: .crop
        case .guided, .quad: .perspective
        }
    }
}

/// The two faces of Crop's page, behind one switch: the crop, with its turns and its straighten, and the perspective under it.
enum CropFace: Hashable, Sendable { case crop, perspective }

enum CropHandle: Equatable, Hashable, Sendable {
    case topLeft, topRight, bottomRight, bottomLeft, top, right, bottom, left, interior, rotate
    case guideStart(Int), guideEnd(Int), quadCorner(Int)
}

@MainActor @Observable
final class CropEditor {
    var gridMode: CropGridMode = .thirds
    var activeTool: CropTool = .crop
    var isDragging = false
    var activeHandle: CropHandle?
    var straightenAnglePill: Float?
    var levelLine: (start: CGPoint, end: CGPoint)?
    var pendingFirstGuide: GeometrySettings.GuideLine?
    var draftGuide: (start: MaskPoint, end: MaskPoint)?
    var loupePoint: CGPoint?
    var selectedGuide: Int?
    var validationMessage: String?
    @ObservationIgnored weak var canvas: CropCanvasView?

    func cycleGrid() { gridMode = gridMode.next }

    func reset() {
        activeTool = .crop
        isDragging = false
        activeHandle = nil
        straightenAnglePill = nil
        levelLine = nil
        pendingFirstGuide = nil
        draftGuide = nil
        loupePoint = nil
        selectedGuide = nil
        validationMessage = nil
    }
}

enum CropInteraction {
    static let handleHitRadius: CGFloat = 14
    static let edgeHitThickness: CGFloat = 12
    static let outerRotateBand: CGFloat = 34

    private static let minimumExtent = Double(GeometrySettings.CropRect.minimumExtent)
    private static let polygonTolerance = 1e-6

    /// Whether `crop` is `fit`, a crop the solver gave (`GeometrySettings.constrainedCrop`): the whole canvas exactly where `fit`
    /// is, so a trim of a pixel is still a crop, and otherwise within a tenth of a percent of the canvas's side, six pixels of a
    /// 6000-pixel frame, where the same fit solved again lands from another start or on another size of the same frame.
    static func isFit(_ crop: GeometrySettings.CropRect, _ fit: GeometrySettings.CropRect) -> Bool {
        guard !fit.isFull else { return crop.isFull }
        return max(abs(crop.x - fit.x), abs(crop.y - fit.y), abs(crop.width - fit.width), abs(crop.height - fit.height)) < 1e-3
    }

    /// `next`, which is `previous` with its turn or its warp changed and its crop as it was, with the crop that change leaves
    /// while Constrain to Image is on. A crop that was all of the canvas `previous`'s picture left, the whole canvas fitted
    /// inside it as a turn leaves a frame no one cropped, is fitted again from the whole canvas, so it grows back as the turn
    /// comes back and clearing a turn leaves no crop behind; a crop of the person's only comes inside, no larger than it was
    /// (`GeometrySettings.constrained`).
    static func constrained(_ next: GeometrySettings, after previous: GeometrySettings,
                            sourceWidth: Int, sourceHeight: Int) -> GeometrySettings {
        guard next.constrainToImage else { return next }
        let fit = previous.settingCrop(.full).constrainedCrop(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
        return (isFit(previous.crop, fit) ? next.settingCrop(.full) : next).constrained(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }

    static func cropRectInArea(_ crop: GeometrySettings.CropRect, picture: CGRect) -> CGRect {
        CGRect(x: picture.minX + CGFloat(crop.x) * picture.width, y: picture.minY + CGFloat(crop.y) * picture.height,
               width: CGFloat(crop.width) * picture.width, height: CGFloat(crop.height) * picture.height)
    }

    static func hitTest(point: CGPoint, picture: CGRect, settings: GeometrySettings, tool: CropTool,
                        pendingFirstGuide: GeometrySettings.GuideLine? = nil, resolved: ResolvedGeometry? = nil) -> CropHandle? {
        guard tool != .level else { return nil }
        func near(_ target: CGPoint) -> Bool { hypot(point.x - target.x, point.y - target.y) <= handleHitRadius }
        func inPicture(_ target: MaskPoint) -> CGPoint {
            CGPoint(x: picture.minX + CGFloat(target.x) * picture.width, y: picture.minY + CGFloat(target.y) * picture.height)
        }
        if tool == .quad, case .quad(let quad) = settings.warpMode {
            for (index, corner) in quad.corners.enumerated() where near(inPicture(corner)) { return .quadCorner(index) }
            return nil
        }
        if tool == .guided {
            let guides: [GeometrySettings.GuideLine]
            if case .guided(let lines) = settings.warpMode { guides = lines }
            else { guides = pendingFirstGuide.map { [$0] } ?? [] }
            for (index, guide) in guides.enumerated() {
                if let start = displayGuidePoint(guide.start, resolved: resolved), near(inPicture(start)) { return .guideStart(index) }
                if let end = displayGuidePoint(guide.end, resolved: resolved), near(inPicture(end)) { return .guideEnd(index) }
            }
        }
        let crop = cropRectInArea(settings.crop, picture: picture)
        if near(CGPoint(x: crop.minX, y: crop.minY)) { return .topLeft }
        if near(CGPoint(x: crop.maxX, y: crop.minY)) { return .topRight }
        if near(CGPoint(x: crop.maxX, y: crop.maxY)) { return .bottomRight }
        if near(CGPoint(x: crop.minX, y: crop.maxY)) { return .bottomLeft }
        if (crop.minX...crop.maxX).contains(point.x), abs(point.y - crop.minY) <= edgeHitThickness { return .top }
        if (crop.minY...crop.maxY).contains(point.y), abs(point.x - crop.maxX) <= edgeHitThickness { return .right }
        if (crop.minX...crop.maxX).contains(point.x), abs(point.y - crop.maxY) <= edgeHitThickness { return .bottom }
        if (crop.minY...crop.maxY).contains(point.y), abs(point.x - crop.minX) <= edgeHitThickness { return .left }
        if crop.contains(point) { return .interior }
        if crop.insetBy(dx: -outerRotateBand, dy: -outerRotateBand).contains(point)
            || picture.insetBy(dx: -outerRotateBand, dy: -outerRotateBand).contains(point) { return .rotate }
        return nil
    }

    static func isQuadToolActive(tool: CropTool, settings: GeometrySettings) -> Bool {
        guard tool == .quad, case .quad = settings.warpMode else { return false }
        return true
    }

    static func displayGuidePoint(_ point: MaskPoint, resolved: ResolvedGeometry?) -> MaskPoint? {
        guard let resolved else { return point }
        return resolved.orientedToCanvas(point)
    }

    static func defaultQuad() -> GeometrySettings.CornerQuad {
        try! GeometrySettings.CornerQuad(topLeft: MaskPoint(x: 0, y: 0), topRight: MaskPoint(x: 1, y: 0),
                                         bottomRight: MaskPoint(x: 1, y: 1), bottomLeft: MaskPoint(x: 0, y: 1))
    }

    static func isRect(_ rect: GeometrySettings.CropRect, insidePolygon polygon: [SIMD2<Double>]) -> Bool {
        guard polygon.count >= 3 else { return true }
        let x = Double(rect.x), y = Double(rect.y), right = x + Double(rect.width), bottom = y + Double(rect.height)
        let corners = [SIMD2(x, y), SIMD2(right, y), SIMD2(right, bottom), SIMD2(x, bottom)]
        let direction = winding(of: polygon)
        return polygon.indices.allSatisfy { index in
            let start = polygon[index], edge = polygon[(index + 1) % polygon.count] - start
            return corners.allSatisfy { direction * cross(edge, $0 - start) >= -polygonTolerance }
        }
    }

    static func resizedCrop(from startCrop: GeometrySettings.CropRect, handle: CropHandle, deltaNormalized: CGSize,
                            aspectRatio: Double?, symmetric: Bool, canvasWidth: Int, canvasHeight: Int,
                            constrainPolygon: [SIMD2<Double>]? = nil,
                            constrainCoverage: ((GeometrySettings.CropRect) -> ResolvedGeometry.CropCoverage)? = nil) -> GeometrySettings.CropRect {
        let (horizontal, vertical): (Double, Double)
        switch handle {
        case .topLeft: (horizontal, vertical) = (-1, -1)
        case .topRight: (horizontal, vertical) = (1, -1)
        case .bottomRight: (horizontal, vertical) = (1, 1)
        case .bottomLeft: (horizontal, vertical) = (-1, 1)
        case .top: (horizontal, vertical) = (0, -1)
        case .right: (horizontal, vertical) = (1, 0)
        case .bottom: (horizontal, vertical) = (0, 1)
        case .left: (horizontal, vertical) = (-1, 0)
        default: return startCrop
        }
        let x = Double(startCrop.x), y = Double(startCrop.y)
        let startWidth = Double(startCrop.width), startHeight = Double(startCrop.height)
        let midX = x + startWidth / 2, midY = y + startHeight / 2
        let multiplier = symmetric ? 2.0 : 1.0
        let widthDelta = horizontal * Double(deltaNormalized.width) * multiplier
        let heightDelta = vertical * Double(deltaNormalized.height) * multiplier
        func limit(origin: Double, extent: Double, direction: Double) -> Double {
            if symmetric || direction == 0 {
                let center = origin + extent / 2
                return 2 * min(center, 1 - center)
            }
            return direction > 0 ? 1 - origin : origin + extent
        }
        let maxWidth = limit(origin: x, extent: startWidth, direction: horizontal)
        let maxHeight = limit(origin: y, extent: startHeight, direction: vertical)
        var width = startWidth + widthDelta, height = startHeight + heightDelta
        if let aspectRatio {
            guard let ratio = normalizedRatio(aspectRatio, canvasWidth: canvasWidth, canvasHeight: canvasHeight) else { return startCrop }
            let minHeight = max(minimumExtent, minimumExtent / ratio)
            let upperHeight = min(maxHeight, maxWidth / ratio)
            guard upperHeight + 1e-7 >= minHeight else { return startCrop }
            if vertical == 0 || horizontal != 0 && abs(widthDelta) >= abs(heightDelta * ratio) { height = width / ratio }
            height = min(max(height, minHeight), max(upperHeight, minHeight))
            width = height * ratio
        } else {
            width = min(max(width, minimumExtent), max(maxWidth, minimumExtent))
            height = min(max(height, minimumExtent), max(maxHeight, minimumExtent))
        }
        let nextX = symmetric || horizontal == 0 ? midX - width / 2 : horizontal > 0 ? x : x + startWidth - width
        let nextY = symmetric || vertical == 0 ? midY - height / 2 : vertical > 0 ? y : y + startHeight - height
        guard let candidate = makeCrop(x: nextX, y: nextY, width: width, height: height) else { return startCrop }
        guard let isAllowed = constraintCheck(from: startCrop, isPan: false, constrainCoverage: constrainCoverage,
                                              constrainPolygon: constrainPolygon) else {
            return candidate
        }
        return contact(from: startCrop, to: candidate, isAllowed: isAllowed)
    }

    static func pannedCrop(from startCrop: GeometrySettings.CropRect, deltaNormalized: CGSize,
                           constrainPolygon: [SIMD2<Double>]? = nil,
                           constrainCoverage: ((GeometrySettings.CropRect) -> ResolvedGeometry.CropCoverage)? = nil) -> GeometrySettings.CropRect {
        let width = Double(startCrop.width), height = Double(startCrop.height)
        func translated(_ origin: Float, by delta: CGFloat, extent: Float) -> Double {
            let position = Float(min(max(Double(origin) + Double(delta), 0), 1 - Double(extent)))
            return Double(1 - position < extent ? position.nextDown : position)
        }
        let x = translated(startCrop.x, by: deltaNormalized.width, extent: startCrop.width)
        let y = translated(startCrop.y, by: deltaNormalized.height, extent: startCrop.height)
        guard let candidate = makeCrop(x: x, y: y, width: width, height: height) else { return startCrop }
        guard let isAllowed = constraintCheck(from: startCrop, isPan: true, constrainCoverage: constrainCoverage,
                                              constrainPolygon: constrainPolygon),
              !isAllowed(candidate) else { return candidate }
        let edge = contact(from: startCrop, to: candidate, isAllowed: isAllowed)
        let alongX = makeCrop(x: x, y: Double(edge.y), width: width, height: height) ?? edge
        let alongY = makeCrop(x: Double(edge.x), y: y, width: width, height: height) ?? edge
        let slidX = contact(from: edge, to: alongX, isAllowed: isAllowed)
        let slidY = contact(from: edge, to: alongY, isAllowed: isAllowed)
        return abs(slidX.x - edge.x) >= abs(slidY.y - edge.y) ? slidX : slidY
    }

    static func straightenDelta(startPoint: CGPoint, currentPoint: CGPoint, center: CGPoint) -> Float {
        let start = atan2(startPoint.y - center.y, startPoint.x - center.x)
        let current = atan2(currentPoint.y - center.y, currentPoint.x - center.x)
        let degrees = (current - start) * 180 / .pi
        if degrees > 180 { return Float(degrees - 360) }
        if degrees < -180 { return Float(degrees + 360) }
        return Float(degrees)
    }

    static func levelAngle(from start: CGPoint, to end: CGPoint, canvasAspect: CGFloat) -> Float? {
        let dx = (end.x - start.x) * canvasAspect, dy = end.y - start.y
        guard hypot(dx, dy) >= 0.01 else { return nil }
        let degrees = atan2(dy, dx) * 180 / .pi
        return Float((degrees / 90).rounded() * 90 - degrees)
    }

    static func guideAxis(from start: MaskPoint, to end: MaskPoint, canvasAspect: CGFloat) -> GeometrySettings.GuideLine.Axis {
        abs(Double(end.x - start.x) * Double(canvasAspect)) < abs(Double(end.y - start.y)) ? .vertical : .horizontal
    }

    static func fittedCrop(for aspectRatio: Double?, around crop: GeometrySettings.CropRect, canvasWidth: Int, canvasHeight: Int,
                           constrainPolygon: [SIMD2<Double>]? = nil) -> GeometrySettings.CropRect {
        let width = Double(crop.width), height = Double(crop.height)
        guard let ratio = normalizedRatio(aspectRatio, canvasWidth: canvasWidth, canvasHeight: canvasHeight) ??
                (aspectRatio == nil ? width / height : nil) else { return crop }
        let minimumHeight = max(minimumExtent, minimumExtent / ratio)
        let maximumHeight = max(minimumHeight, min(width / ratio, height))
        let center = SIMD2(Double(crop.x) + width / 2, Double(crop.y) + height / 2)
        func fit(height: Double, inside polygon: [SIMD2<Double>]) -> GeometrySettings.CropRect? {
            let size = SIMD2(height * ratio, height)
            let half = size / 2
            let clamped = SIMD2(min(max(center.x, half.x), 1 - half.x), min(max(center.y, half.y), 1 - half.y))
            if let proposed = makeCrop(x: clamped.x - half.x, y: clamped.y - half.y, width: size.x, height: size.y),
               isRect(proposed, insidePolygon: polygon) { return proposed }
            let region = centerRegion(halfSize: half, inside: polygon)
            guard let closest = nearestBoundaryPoint(to: center, in: region) else { return nil }
            return makeCrop(x: closest.x - half.x, y: closest.y - half.y, width: size.x, height: size.y)
        }
        guard let polygon = constrainPolygon, polygon.count >= 3 else { return fit(height: maximumHeight, inside: []) ?? crop }
        if let largest = fit(height: maximumHeight, inside: polygon) { return largest }
        guard var best = fit(height: minimumHeight, inside: polygon) else { return crop }
        var low = minimumHeight, high = maximumHeight
        for _ in 0..<32 {
            let mid = (low + high) / 2
            if let fitted = fit(height: mid, inside: polygon) {
                best = fitted
                low = mid
            } else {
                high = mid
            }
        }
        return best
    }

    private static func normalizedRatio(_ ratio: Double?, canvasWidth: Int, canvasHeight: Int) -> Double? {
        guard let ratio, canvasWidth > 0, canvasHeight > 0 else { return nil }
        let normalized = ratio * (Double(canvasHeight) / Double(canvasWidth))
        guard Float(normalized) >= GeometrySettings.CropRect.minimumExtent,
              Float(1 / normalized) >= GeometrySettings.CropRect.minimumExtent else { return nil }
        return min(max(normalized, minimumExtent), 1 / minimumExtent)
    }

    private static func makeCrop(x: Double, y: Double, width: Double, height: Double) -> GeometrySettings.CropRect? {
        try? GeometrySettings.CropRect(x: Float(x), y: Float(y), width: Float(width), height: Float(height))
    }

    private static func constraintCheck(from startCrop: GeometrySettings.CropRect, isPan: Bool,
                                        constrainCoverage: ((GeometrySettings.CropRect) -> ResolvedGeometry.CropCoverage)?,
                                        constrainPolygon: [SIMD2<Double>]?) -> ((GeometrySettings.CropRect) -> Bool)? {
        if let constrainCoverage {
            let start = constrainCoverage(startCrop)
            if start.isCovered {
                return { constrainCoverage($0).isCovered }
            }
            let startLeft = Double(startCrop.x), startRight = min(1, startLeft + Double(startCrop.width))
            let startTop = Double(startCrop.y), startBottom = min(1, startTop + Double(startCrop.height))
            let eps = 1e-9
            return { rect in
                let candidate = constrainCoverage(rect)
                if candidate.isCovered { return true }
                guard candidate.maximum.isFinite else { return false }
                let geoS = candidate.geometric.sourceSides, startGeoS = start.geometric.sourceSides
                let sampS = candidate.sampling.sourceSides, startSampS = start.sampling.sourceSides
                for i in 0..<4 {
                    if geoS[i] > startGeoS[i] + eps { return false }
                    if sampS[i] > startSampS[i] + eps { return false }
                }
                if isPan { return true }
                let left = Double(rect.x), right = min(1, left + Double(rect.width))
                let top = Double(rect.y), bottom = min(1, top + Double(rect.height))
                let movedOutward = [left < startLeft - eps, right > startRight + eps,
                                    top < startTop - eps, bottom > startBottom + eps]
                let geoE = candidate.geometric.cropEdges, startGeoE = start.geometric.cropEdges
                let sampE = candidate.sampling.cropEdges, startSampE = start.sampling.cropEdges
                for i in 0..<4 where movedOutward[i] {
                    if geoE[i] == 0 && sampE[i] == 0 { continue }
                    let worsened = geoE[i] > startGeoE[i] + eps || sampE[i] > startSampE[i] + eps
                    let improved = geoE[i] < startGeoE[i] - eps || sampE[i] < startSampE[i] - eps
                    if worsened || !improved { return false }
                }
                return true
            }
        }
        guard let polygon = constrainPolygon, polygon.count >= 3 else { return nil }
        let startOverflow = polygonOverflow(startCrop, polygon: polygon)
        if startOverflow <= polygonTolerance { return { isRect($0, insidePolygon: polygon) } }
        return { polygonOverflow($0, polygon: polygon) <= startOverflow + polygonTolerance }
    }

    private static func polygonOverflow(_ rect: GeometrySettings.CropRect, polygon: [SIMD2<Double>]) -> Double {
        let x = Double(rect.x), y = Double(rect.y), right = x + Double(rect.width), bottom = y + Double(rect.height)
        let corners = [SIMD2(x, y), SIMD2(right, y), SIMD2(right, bottom), SIMD2(x, bottom)]
        let direction = winding(of: polygon)
        var worst = 0.0
        for index in polygon.indices {
            let start = polygon[index], edge = polygon[(index + 1) % polygon.count] - start
            let length = simd.length(edge)
            guard length > 1e-12 else { continue }
            for corner in corners {
                let signedInward = direction * cross(edge, corner - start) / length
                worst = max(worst, -signedInward)
            }
        }
        return worst
    }

    private static func contact(from start: GeometrySettings.CropRect, to end: GeometrySettings.CropRect,
                                isAllowed: (GeometrySettings.CropRect) -> Bool) -> GeometrySettings.CropRect {
        if isAllowed(end) { return end }
        var low = 0.0, high = 1.0
        var best = start
        for _ in 0..<32 {
            let t = (low + high) / 2
            func mix(_ a: Float, _ b: Float) -> Double { Double(a) + (Double(b) - Double(a)) * t }
            if let candidate = makeCrop(x: mix(start.x, end.x), y: mix(start.y, end.y),
                                        width: mix(start.width, end.width), height: mix(start.height, end.height)),
               isAllowed(candidate) {
                best = candidate
                low = t
            } else {
                high = t
            }
        }
        return best
    }

    private static func cross(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { a.x * b.y - a.y * b.x }

    private static func winding(of polygon: [SIMD2<Double>]) -> Double {
        let area = polygon.indices.reduce(0.0) { $0 + cross(polygon[$1], polygon[($1 + 1) % polygon.count]) }
        return area < 0 ? -1 : 1
    }

    private static func centerRegion(halfSize half: SIMD2<Double>, inside polygon: [SIMD2<Double>]) -> [SIMD2<Double>] {
        // Inset each half-plane by the crop's half-extent along its normal, leaving the valid crop centers.
        var region = [half, SIMD2(1 - half.x, half.y), 1 - half, SIMD2(half.x, 1 - half.y)]
        let direction = winding(of: polygon)
        for index in polygon.indices {
            guard var previous = region.last else { break }
            let start = polygon[index], edge = polygon[(index + 1) % polygon.count] - start
            let inset = abs(edge.y) * half.x + abs(edge.x) * half.y
            func margin(_ point: SIMD2<Double>) -> Double { direction * cross(edge, point - start) - inset }
            var previousMargin = margin(previous)
            let unclipped = region
            region.removeAll(keepingCapacity: true)
            for point in unclipped {
                let currentMargin = margin(point)
                if (currentMargin >= 0) != (previousMargin >= 0) {
                    region.append(previous + (point - previous) * (previousMargin / (previousMargin - currentMargin)))
                }
                if currentMargin >= 0 { region.append(point) }
                previous = point
                previousMargin = currentMargin
            }
        }
        return region
    }

    private static func nearestBoundaryPoint(to target: SIMD2<Double>, in polygon: [SIMD2<Double>]) -> SIMD2<Double>? {
        let projections = polygon.indices.map { index in
            let start = polygon[index], edge = polygon[(index + 1) % polygon.count] - start
            let lengthSquared = simd.length_squared(edge)
            guard lengthSquared > 0 else { return start }
            return start + edge * min(max(simd.dot(target - start, edge) / lengthSquared, 0), 1)
        }
        return projections.min { simd.distance_squared($0, target) < simd.distance_squared($1, target) }
    }
}
