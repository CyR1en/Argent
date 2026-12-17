import ArgentCore
import ArgentRoll
import SwiftUI

struct FrameGeometry: Equatable {
    var area: CGSize
    var picture: CGRect
    var displayScale: CGFloat
    var filmEdge: CGFloat?
    var resolvedGeometry: ResolvedGeometry? = nil

    var center: CGPoint { CGPoint(x: picture.midX, y: picture.midY) }
    var longSide: CGFloat { max(picture.width, picture.height) }
    var visiblePicture: CGRect { picture.intersection(CGRect(origin: .zero, size: area)) }
    var toolPicture: CGRect {
        guard let filmEdge else { return visiblePicture }
        let shown = visiblePicture
        guard !shown.isNull else { return shown }
        let left = min(max(shown.minX, filmEdge), shown.maxX)
        return CGRect(x: left, y: shown.minY, width: shown.maxX - left, height: shown.height)
    }
    var visibleFractions: CGRect? {
        let shown = visiblePicture
        guard !shown.isNull, !shown.isEmpty, picture.width > 0, picture.height > 0 else { return nil }
        return CGRect(x: (shown.minX - picture.minX) / picture.width, y: (shown.minY - picture.minY) / picture.height,
                      width: shown.width / picture.width, height: shown.height / picture.height)
    }
    var canPan: Bool { picture.width > area.width + 0.5 || picture.height > area.height + 0.5 }

    static func renderPixels(layout: FrameLayout, zoom: FrameZoom, room: FrameZoom.Room, frame: Frame, isDeveloping: Bool,
                             geometry: GeometrySettings = .identity, showingUncropped: Bool = false) -> Int {
        isDeveloping ? layout.pixels(frame, geometry: geometry, showingUncropped: showingUncropped) : zoom.pixels(in: room)
    }

    static func maximumDecodeSide(zoom: FrameZoom, isDeveloping: Bool, nativeLongSide: Int?) -> Int? {
        isDeveloping || zoom.isRenderedFitted ? nil : (nativeLongSide ?? 7008)
    }

    static func make(layout: FrameLayout, zoom: FrameZoom, room: FrameZoom.Room, frame: Frame, isDeveloping: Bool,
                     rendered: [CGSize] = [], geometry: GeometrySettings = .identity, showingUncropped: Bool = false,
                     nativeLongSide: Int? = nil) -> FrameGeometry {
        let pixels = renderPixels(layout: layout, zoom: zoom, room: room, frame: frame, isDeveloping: isDeveloping,
                                  geometry: geometry, showingUncropped: showingUncropped)
        var box = layout.box(frame, pixels: pixels, geometry: geometry, showingUncropped: showingUncropped)
        if let shown = rendered.first(where: { Int(max($0.width, $0.height)) == pixels }) {
            box = CGSize(width: shown.width / layout.displayScale, height: shown.height / layout.displayScale)
        }
        let fitPixels = layout.pixels(frame, geometry: geometry, showingUncropped: showingUncropped)
        let scale = zoom.scale / (CGFloat(pixels) / CGFloat(fitPixels))
        let size = CGSize(width: box.width * scale, height: box.height * scale)
        let fitted = layout.center(of: size)
        let center = CGPoint(x: fitted.x + zoom.offset.width, y: fitted.y + zoom.offset.height)
        var result = FrameGeometry(area: layout.area,
                                   picture: CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                                                   width: size.width, height: size.height),
                                   displayScale: layout.displayScale)
        if !showingUncropped, !geometry.isIdentity {
            let (sourceWidth, sourceHeight) = FrameAspect.sourceDimensions(for: frame, nativeLongSide: nativeLongSide)
            if let resolved = try? ResolvedGeometry(geometry, sourceWidth: sourceWidth, sourceHeight: sourceHeight, applyCrop: true),
               !resolved.isIdentity {
                result.resolvedGeometry = resolved
            }
        }
        return result
    }

    func normalized(_ point: CGPoint) -> CGPoint {
        guard picture.width > 0, picture.height > 0 else { return .zero }
        return CGPoint(x: (point.x - picture.minX) / picture.width, y: (point.y - picture.minY) / picture.height)
    }

    func point(forNormalized fractions: CGPoint) -> CGPoint {
        CGPoint(x: picture.minX + fractions.x * picture.width, y: picture.minY + fractions.y * picture.height)
    }
}

extension FrameGeometry {
    struct CropPlacement {
        let crop: GeometrySettings.CropRect
        let orientation: GeometrySettings.Orientation
        let bounds: CGRect

        init(_ settings: GeometrySettings, in held: FrameGeometry) {
            crop = settings.crop
            orientation = settings.orientation
            let fit = held.fittingCrop(.identity, face: .crop)
            let box = CropInteraction.cropRectInArea(crop, picture: held.picture)
            bounds = CGRect(origin: fit.normalized(box.origin),
                            size: CGSize(width: box.width / fit.picture.width, height: box.height / fit.picture.height))
        }
    }

    func fittingCrop(_ settings: GeometrySettings, face: CropFace, held: CGRect? = nil, placement: CropPlacement? = nil) -> FrameGeometry {
        if let held {
            var result = self
            result.picture = held
            return result
        }
        guard picture.width > 0, picture.height > 0, area.width > 0, area.height > 0 else { return self }
        let margin = min(32, min(area.width, area.height) * 0.08)
        let safe = CGRect(origin: .zero, size: area).insetBy(dx: margin, dy: margin)
        let fit = min(safe.width / picture.width, safe.height / picture.height)
        let size = CGSize(width: picture.width * fit, height: picture.height * fit)
        var result = self
        result.picture = CGRect(x: safe.midX - size.width / 2, y: safe.midY - size.height / 2, width: size.width, height: size.height)
        guard face == .crop, settings.constrainToImage else { return result }
        let target: CGRect
        if let placement, placement.crop == (settings.straightenReference ?? settings.crop), placement.orientation == settings.orientation {
            let box = placement.bounds
            let center = result.point(forNormalized: CGPoint(x: box.midX, y: box.midY))
            let w = box.width * size.width, h = box.height * size.height
            let shrink = min(1, safe.width / w, safe.height / h)
            let width = w * shrink, height = h * shrink
            target = CGRect(x: min(max(center.x - width / 2, safe.minX), safe.maxX - width),
                            y: min(max(center.y - height / 2, safe.minY), safe.maxY - height),
                            width: width, height: height)
        } else if let reference = settings.straightenReference {
            target = CropInteraction.cropRectInArea(reference, picture: result.picture)
        } else {
            return result
        }
        let crop = settings.crop
        let width = target.width / CGFloat(crop.width), height = target.height / CGFloat(crop.height)
        result.picture = CGRect(x: target.minX - CGFloat(crop.x) * width, y: target.minY - CGFloat(crop.y) * height,
                                width: width, height: height)
        return result
    }
}
