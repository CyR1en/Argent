import ArgentCore
import ArgentRoll
import Vision

/// Vision reports the tilt of the horizon. The correction has the opposite sign. A perspective
/// render already includes the current turn, whereas the live rotation preview starts upright.
struct HorizonSample: Sendable {
    let image: CGImage
    let renderedAngle: Float

    static func correction(tilt: Double, renderedAngle: Float) -> Float? {
        guard tilt.isFinite else { return nil }
        let value = ((renderedAngle - Float(tilt)) * 100).rounded() / 100
        guard GeometrySettings.straightenRange.contains(value) else { return nil }
        return abs(value) < 0.05 ? 0 : value
    }

    func correction() async throws -> Float? {
        guard let horizon = try await DetectHorizonRequest().perform(on: image) else { return nil }
        return Self.correction(tilt: horizon.angle.converted(to: .degrees).value, renderedAngle: renderedAngle)
    }
}

extension RollModel {
    func autoStraighten(for frame: Frame) async {
        guard canAdjust(frame), let view = cropEditor.canvas, view.targetFrame?.url == frame.url,
              let sample = view.horizonSample else {
            cropEditor.validationMessage = "The photo is still loading. Try Auto again in a moment."
            return
        }
        let source = pictureSource(for: frame)
        let settings = geometrySettings(for: frame)
        let tool = cropEditor.activeTool
        cropEditor.validationMessage = nil
        let result = try? await sample.correction()
        guard !Task.isCancelled, isCropTabShown, cropFace == .crop, cropEditor.canvas === view,
              shownFrame?.url == frame.url, pictureSource(for: frame) == source, canAdjust(frame),
              !cropEditor.isDragging, !cropEditor.isAdjustingAngle, tool == cropEditor.activeTool,
              settings == geometrySettings(for: frame) else { return }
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
