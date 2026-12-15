import ArgentCore
import ArgentRoll
import SwiftUI

/// Where the photograph is drawn in the frame view's area, in points from the area's top left (the
/// named space `framePicture`): the area, the picture's rectangle in it as placed and zoomed, and the
/// display's scale. Pure, and the one rectangle there is: the pictures, the split divider
/// (`SplitGeometry` composes it), the mask overlay and the mask canvas all take it from here, so a
/// pointer's place on the photograph comes from what is drawn. `scale × fitted`, which
/// `FrameZoomTests` sketches, is up to 5.5 points away from it, since the fitted box's shorter side is
/// rounded up and that grows with the zoom (docs/masking-plan.md, "The canvas").
struct FrameGeometry: Equatable {
    var area: CGSize
    var picture: CGRect
    var displayScale: CGFloat
    /// Where the film side begins in the area while Compare splits the picture, the divider's x (`SplitGeometry.dividerX`); nil
    /// with no split up. Set only on the geometry the canvas reads afresh at each event (`FramePicture.liveGeometry`).
    var filmEdge: CGFloat?
    /// The active post-film geometry when displaying a cropped/rotated/warped frame; `nil` at identity or when showing uncropped on the Crop tab.
    var resolvedGeometry: ResolvedGeometry? = nil

    /// The picture's centre, where `FramePicture` positions its pictures.
    var center: CGPoint { CGPoint(x: picture.midX, y: picture.midY) }
    var longSide: CGFloat { max(picture.width, picture.height) }
    /// The part of the picture the area shows. A zoomed picture runs on past the area, under the dock
    /// and to the workspace's rounded edges, and nothing out there is the frame view's to take.
    var visiblePicture: CGRect { picture.intersection(CGRect(origin: .zero, size: area)) }
    /// What a tool in hand presses: the part of the picture the area shows, less a split's neutral side, which shows neither the
    /// red nor the mask's effect. A stroke or a gradient begun there would leave nothing to see.
    var toolPicture: CGRect {
        guard let filmEdge else { return visiblePicture }
        let shown = visiblePicture
        guard !shown.isNull else { return shown }
        let left = min(max(shown.minX, filmEdge), shown.maxX)
        return CGRect(x: left, y: shown.minY, width: shown.maxX - left, height: shown.height)
    }
    /// The part of the picture the area shows, as fractions of the whole picture from its top left; `nil` when none of it shows.
    var visibleFractions: CGRect? {
        let shown = visiblePicture
        guard !shown.isNull, !shown.isEmpty, picture.width > 0, picture.height > 0 else { return nil }
        return CGRect(x: (shown.minX - picture.minX) / picture.width, y: (shown.minY - picture.minY) / picture.height,
                      width: shown.width / picture.width, height: shown.height / picture.height)
    }
    /// A drag would move the picture: it is larger than the area on at least one side, the half point
    /// being what a render one pixel over the box comes to (`FrameZoom.clamped` is what stops a pan).
    var canPan: Bool { picture.width > area.width + 0.5 || picture.height > area.height + 0.5 }

    /// The pictures' longer side in pixels: the fitted frame's, or the settled zoom's. A develop's
    /// memory gate does not count a larger decode, so meanwhile the fitted render is scaled instead.
    static func renderPixels(layout: FrameLayout, zoom: FrameZoom, room: FrameZoom.Room, frame: Frame, isDeveloping: Bool,
                             geometry: GeometrySettings = .identity, showingUncropped: Bool = false) -> Int {
        isDeveloping ? layout.pixels(frame, geometry: geometry, showingUncropped: showingUncropped) : zoom.pixels(in: room)
    }

    /// The source decode cap for cropped frame-view renders: `nil` uses Fit's interactive cap
    /// (`FilmPreviews.maximumInteractiveCropDecodeSide`), which stays in force during a develop so a
    /// settled zoom cannot allocate a native crop decode outside the develop's memory gate.
    static func maximumDecodeSide(zoom: FrameZoom, isDeveloping: Bool, nativeLongSide: Int?) -> Int? {
        isDeveloping || zoom.isRenderedFitted ? nil : (nativeLongSide ?? 7008)
    }

    /// The rectangle `FramePicture` draws. `rendered` is the film's and the neutral raw's sizes in
    /// pixels, those on screen: one rendered for this size is shown one to one, so its own size is the
    /// box; until then the layout's box, which the decode comes out at. A render for another size, the
    /// last one during a live resize or a zoom, is scaled to fit the box. The box is then scaled from
    /// the zoom its pictures are rendered for to the zoom now: the box itself once the zoom settles.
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

    /// An area point as fractions of the whole picture, upright, from its top left: 0 to 1 across it
    /// and down it, outside that off the picture. The render is already upright (the decoder rotates).
    func normalized(_ point: CGPoint) -> CGPoint {
        guard picture.width > 0, picture.height > 0 else { return .zero }
        return CGPoint(x: (point.x - picture.minX) / picture.width, y: (point.y - picture.minY) / picture.height)
    }

    /// The area point of a place on the picture, given as `normalized` gives it.
    func point(forNormalized fractions: CGPoint) -> CGPoint {
        CGPoint(x: picture.minX + fractions.x * picture.width, y: picture.minY + fractions.y * picture.height)
    }
}

extension FrameGeometry {
    /// A manual trim after a turn takes over the framing. Keep its on-screen bounds for
    /// this editing session only, in units of the fitted photo so window resizes still work.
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

    /// At Fit, leave room outside the handles for a rotation drag. Grow the photo under the
    /// frame by the amount lost to the turn. Perspective tools always see their full canvas.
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
        // Hold all four handles at their pre-turn positions. The solver may move the crop as
        // well as shrink it, particularly for a composition close to one edge of the image.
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
