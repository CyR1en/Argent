import ArgentCore
import Foundation

/// Pair evidence only. The registered regions never enter the print-response transform.
package struct CommonRecipeEvidence: Encodable, Sendable {
    package let status: String
    package let cameraShift: Float?
    package let observedShift: Float?
    package let appliedInputStops: Float?
    let registration: SceneColorRegistration.Evidence?

    /// `frames` decodes each frame through `decoder`, a merged frame merged (`FrameDecoder`).
    package static func measure(_ anchor: Frame, _ target: Frame, input: SequenceAims.Input,
                                decoder: ChosenDecoder, frames: FrameDecoder) throws -> Self {
        guard let first = anchor.info.sceneEV100, let second = target.info.sceneEV100,
              first.isFinite, second.isFinite else {
            return Self(status: "missing-camera-exposure", cameraShift: nil, observedShift: nil,
                        appliedInputStops: nil, registration: nil)
        }
        let expected = Float(first - second)
        let selected = Set([anchor.url, target.url])
        guard SceneColorSelection.canMatch(selected, in: input.frames, analyses: input.analyses, excluding: []) else {
            return Self(status: "capture-boundary", cameraShift: expected, observedShift: nil,
                        appliedInputStops: nil, registration: nil)
        }

        func raster(_ frame: Frame) throws -> SceneColorRaster? {
            var options = DecodeOptions()
            options.maxLongSide = 1440
            options.lensCorrection = false
            let decoded = try frames.decode(frame, with: decoder, options: options)
            guard decoded.pins?.neutralChromaticity == AppleRawDecoder.daylightNeutral else { return nil }
            return SceneColorRaster(width: decoded.width, height: decoded.height,
                                    pixels: ExposureAnalyzer.pixels(of: decoded.texture), detectPerson: true)
        }

        guard let a = try raster(anchor), let b = try raster(target) else {
            return Self(status: "missing-fixed-daylight-decode", cameraShift: expected, observedShift: nil,
                        appliedInputStops: nil, registration: nil)
        }
        let evidence = SceneColorRegistration.match(a, featuresA: SceneColorFeatures(a, stopped: { false }),
                                                    b, featuresB: SceneColorFeatures(b, stopped: { false }),
                                                    exposure: expected, stopped: { false })
        return calibrate(cameraShift: expected, evidence: evidence)
    }

    static func calibrate(cameraShift expected: Float, evidence: SceneColorRegistration.Evidence?) -> Self {
        let observed = evidence?.exposureResidual.map { expected + $0 }
        guard let evidence, evidence.verifiesScene, let observed, observed.isFinite else {
            return Self(status: evidence?.status ?? "registration-unavailable", cameraShift: expected,
                        observedShift: observed, appliedInputStops: nil, registration: evidence)
        }
        // Settings held fixed provide no basis to normalize a change in light. With a
        // camera change, the registered signal must move in the camera's direction.
        let stops: Float?
        if abs(expected) <= 0.01 {
            stops = abs(observed) <= 0.12 ? 0 : nil
        } else {
            stops = expected * observed > 0 && CommonPrint.validStops(-observed) ? -observed : nil
        }
        return Self(status: stops == nil ? "unexplained-signal-change" : "verified", cameraShift: expected,
                    observedShift: observed, appliedInputStops: stops, registration: evidence)
    }

    package static func encounteredByUnattended(_ anchor: Frame, _ target: Frame, input: SequenceAims.Input,
                                               aims: [URL: PrintAim]) -> Bool {
        var probe = input
        probe.controls.labBalance = .autoSceneColor
        let selected = Set([anchor.id, target.id])
        return SceneColor.windows(probe, aims: aims).contains { window in
            let possible = Set([window.earlierContext, window.boundary, window.boundary + 1].compactMap { $0 })
            return selected.isSubset(of: possible)
        }
    }
}
