import ArgentCore
import ArgentRoll
import Vision

/// Vision reports the tilt of the horizon. The correction has the opposite sign. A perspective
/// render already includes the current turn, whereas the live rotation preview starts upright.
struct HorizonSample: Sendable {
    let image: CGImage
    let renderedAngle: Float

    /// Vision can find different lines at different preview resolutions. Use the camera's
    /// upright JPEG at a fixed size wherever it still describes the picture on screen.
    static let analysisLongEdge = 1920

    static func canUseCameraPreview(geometry: GeometrySettings, lens: LensSettings) -> Bool {
        geometry.perspective == .identity && geometry.warpMode == .sliders &&
            lens.distortion == LensSettings.default.distortion && lens.removals.isEmpty
    }

    static func correction(tilt: Double, renderedAngle: Float, mirrored: Bool = false) -> Float? {
        guard tilt.isFinite else { return nil }
        // A quarter turn exchanges horizontal and vertical lines. A reflection reverses the tilt.
        let value = ((renderedAngle - Float(mirrored ? -tilt : tilt)) * 100).rounded() / 100
        guard GeometrySettings.straightenRange.contains(value) else { return nil }
        return abs(value) < 0.05 ? 0 : value
    }

    func correction(mirrored: Bool) async throws -> Float? {
        guard let horizon = try await DetectHorizonRequest().perform(on: image) else { return nil }
        return Self.correction(tilt: horizon.angle.converted(to: .degrees).value, renderedAngle: renderedAngle, mirrored: mirrored)
    }
}

extension RollModel {
    /// `source` is the picture Auto was asked about, the frame's file as it was at the press: a raw put in its place before
    /// this runs is another photograph, which nobody asked to have turned.
    func autoStraighten(for frame: Frame, source: FrameSourceRequest) async {
        guard pictureSource(for: frame) == source, source.isCurrent else { return }
        guard canAdjust(frame), let view = cropEditor.canvas, view.targetFrame?.url == frame.url,
              let displayed = view.horizonSample else {
            cropEditor.validationMessage = "The photo is still loading. Try Auto again in a moment."
            return
        }
        let settings = geometrySettings(for: frame)
        let lens = lensSettings(for: frame)
        let tool = cropEditor.activeTool
        cropEditor.validationMessage = nil
        let sample: HorizonSample
        let mirrored: Bool
        if !frame.isMerged, HorizonSample.canUseCameraPreview(geometry: settings, lens: lens),
           let preview = await thumbnails.fullSize(for: frame, maxPixelSize: HorizonSample.analysisLongEdge) {
            sample = HorizonSample(image: preview, renderedAngle: 0)
            mirrored = settings.orientation.isMirrored
        } else {
            sample = displayed
            mirrored = false
        }
        guard !Task.isCancelled else { return }
        let result = try? await sample.correction(mirrored: mirrored)
        guard !Task.isCancelled, isCropTabShown, cropFace == .crop, cropEditor.canvas === view,
              shownFrame?.url == frame.url, pictureSource(for: frame) == source, source.isCurrent, canAdjust(frame),
              !cropEditor.isDragging, !cropEditor.isAdjustingAngle, tool == cropEditor.activeTool,
              settings == geometrySettings(for: frame), lens == lensSettings(for: frame) else { return }
        guard let angle = result else {
            cropEditor.activeTool = .level
            cropEditor.validationMessage = "No clear horizon found. Drag along a horizon or vertical edge."
            return
        }
        cropEditor.activeTool = .crop
        guard abs(angle - settings.straighten) >= 0.05 else {
            cropEditor.validationMessage = "The horizon is already level."
            return
        }
        let size = cropSourceSize(for: frame)
        do {
            let next = try settings.straightened(to: angle, sourceWidth: size.width, sourceHeight: size.height)
            setGeometry(next, for: frame, actionName: "Auto Straighten")
        } catch {
            cropEditor.validationMessage = error.localizedDescription
        }
    }
}
