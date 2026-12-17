import ArgentCore
import ArgentRoll
import Foundation

protocol MaskRefinedSelectionSource: AnyObject, Sendable {
    func refinedSelection(_ selection: SmartSelection, on frame: Frame, lens: LensSettings, width: Int, height: Int) -> [UInt8]?
    func regionCoverage(of mask: Mask, version: String, on frame: Frame, lens: LensSettings, pixels: Int, fractions: CGRect) async -> RegionCoverage?
}

extension FilmPreviews: MaskRefinedSelectionSource {}

final class MaskSeedCoverage: MaskCoverageField, @unchecked Sendable {
    private let lock = NSLock()
    private var provider: (any MaskSeedProvider)?
    private weak var refinedSource: (any MaskRefinedSelectionSource)?

    init(store: MaskRasterStore? = nil) { provider = store.map { StoredMaskSeeds(store: $0) } }

    var seeds: (any MaskSeedProvider)? {
        get { lock.withLock { provider } }
        set { lock.withLock { provider = newValue } }
    }

    var refined: (any MaskRefinedSelectionSource)? {
        get { lock.withLock { refinedSource } }
        set { lock.withLock { refinedSource = newValue } }
    }

    func raster(of components: [MaskComponent], width: Int, height: Int) -> [UInt8] {
        raster(of: components, width: width, height: height, on: nil, lens: nil)
    }

    func sharpRaster(of request: MaskOverlaySharpRequest) async -> RegionCoverage? {
        var components = request.components
        guard !components.isEmpty, let pixels = request.decode.pixels else { return nil }
        components[0].operation = .add
        var adjustments = ManualAdjustments.identity
        if request.perPixel, let exposed = try? ManualAdjustments(exposureEV: 1) { adjustments = exposed }
        if !request.geometry.isIdentity {
            let (srcW, srcH) = GeometryCoverageWarp.sourceDimensions(portrait: request.frame.info.isPortrait, longSide: 6000)
            if let resolved = try? ResolvedGeometry(request.geometry, sourceWidth: srcW, sourceHeight: srcH, applyCrop: true),
               !resolved.isIdentity {
                guard let sourceFractions = GeometryCoverageWarp.sourceFractions(for: request.fractions, resolved: resolved) else { return nil }
                let decodePixels = request.decode.decodePixels
                    ?? FilmPreviews.frameDecodeSide(forPixels: pixels, frame: request.frame, geometry: request.geometry, cropped: true)
                guard let sourceRegion = await refined?.regionCoverage(of: Mask(components: components, adjustments: adjustments),
                                                                       version: request.version, on: request.frame,
                                                                       lens: request.lens?.settings ?? .default,
                                                                       pixels: decodePixels, fractions: sourceFractions) else { return nil }
                let outputAspect = CGFloat(resolved.outputWidth) / CGFloat(resolved.outputHeight)
                let fullOutput = FrameAspect.pixelSize(longSide: pixels, aspectRatio: outputAspect)
                let rawW = max(1, Int((fullOutput.width * request.fractions.width).rounded()))
                let rawH = max(1, Int((fullOutput.height * request.fractions.height).rounded()))
                let rawLong = max(rawW, rawH)
                let scale = rawLong > MaskRegion.maximumLongSide ? Double(MaskRegion.maximumLongSide) / Double(rawLong) : 1.0
                let outW = max(1, Int((Double(rawW) * scale).rounded()))
                let outH = max(1, Int((Double(rawH) * scale).rounded()))
                let warped = GeometryCoverageWarp.warp(sourceRegion.values, sourceWidth: sourceRegion.width, sourceHeight: sourceRegion.height,
                                                       sourceFrame: sourceRegion.fractions, resolved: resolved, outputWidth: outW, outputHeight: outH,
                                                       outputFrame: request.fractions)
                return RegionCoverage(values: warped, width: outW, height: outH, fractions: request.fractions)
            }
        }
        return await refined?.regionCoverage(of: Mask(components: components, adjustments: adjustments), version: request.version, on: request.frame, lens: request.lens?.settings ?? .default,
                                             pixels: pixels, fractions: request.fractions)
    }

    func raster(of components: [MaskComponent], width: Int, height: Int, on frame: Frame?, lens: MaskEditor.PictureLens?) -> [UInt8] {
        guard width > 0, height > 0 else { return [] }
        let extent = MaskPoint(x: Float(width) / Float(max(width, height)), y: Float(height) / Float(max(width, height)))
        let map = lens.map { MaskLens(picture: $0.lens.picture, legacy: $0.lens.legacy, extent: extent) }
        guard components.contains(where: { if case .smart = $0.shape { true } else { false } }) else {
            return MaskCoverageReference(shapes: seeds, lens: map).raster(of: components, width: width, height: height)
        }
        let count = width * height
        var c = [Float](repeating: 0, count: count)
        for (index, component) in components.enumerated() {
            let operation: MaskOperation = index == 0 ? .add : component.operation
            let inverted = component.invert != (operation == .intersect)
            let v = values(of: component.shape, inverted: inverted, width: width, height: height, on: frame, lens: lens) ?? [Float](repeating: 0, count: count)
            if operation == .add {
                for i in 0..<count { c[i] = c[i] + v[i] - c[i] * v[i] }
            } else {
                for i in 0..<count { c[i] *= 1 - v[i] }
            }
        }
        return c.map { UInt8(min(255, max(0, $0 * 255 + 0.5))) }
    }

    private func values(of shape: MaskShape, inverted: Bool, width: Int, height: Int, on frame: Frame?, lens: MaskEditor.PictureLens?) -> [Float]? {
        switch shape {
        case .smart(let selection):
            let complement = selection.kind == .background ? !inverted : inverted
            if let frame, let refined = refined?.refinedSelection(selection, on: frame, lens: lens?.settings ?? .default, width: width, height: height) {
                return refined.map { complement ? 1 - Float($0) / 255 : Float($0) / 255 }
            }
            guard let ref = selection.raster, let seed = seed(ref) else { return nil }
            return MaskFeather.blurred(Self.stretched(seed, width: width, height: height, complement: complement), width: width, height: height,
                                       feather: selection.feather)
        case .linear, .radial, .brush:
            return try? MaskCoverage.reference(Mask(components: [MaskComponent(shape: shape, invert: inverted)]), width: width, height: height,
                                               shapes: seeds, lens: lens.map { MaskLens(picture: $0.lens.picture, legacy: $0.lens.legacy,
                                                                                       extent: MaskPoint(x: Float(width) / Float(max(width, height)), y: Float(height) / Float(max(width, height)))) })
        }
    }

    private func seed(_ ref: RasterRef) -> MaskRaster? { try? seeds?.seed(for: ref) }

    static func stretched(_ seed: MaskRaster, width: Int, height: Int, complement: Bool) -> [Float] {
        let sw = seed.width, sh = seed.height
        var out = [Float](repeating: 0, count: width * height)
        seed.plane.withUnsafeBufferPointer { plane in
            for y in 0..<height {
                let fy = min(max((Float(y) + 0.5) / Float(height) * Float(sh) - 0.5, 0), Float(sh - 1))
                let y0 = Int(fy), y1 = min(y0 + 1, sh - 1), ty = fy - Float(y0)
                for x in 0..<width {
                    let fx = min(max((Float(x) + 0.5) / Float(width) * Float(sw) - 0.5, 0), Float(sw - 1))
                    let x0 = Int(fx), x1 = min(x0 + 1, sw - 1), tx = fx - Float(x0)
                    let top = Float(plane[y0 * sw + x0]) * (1 - tx) + Float(plane[y0 * sw + x1]) * tx
                    let bottom = Float(plane[y1 * sw + x0]) * (1 - tx) + Float(plane[y1 * sw + x1]) * tx
                    let v = (top * (1 - ty) + bottom * ty) / 255
                    out[y * width + x] = complement ? 1 - v : v
                }
            }
        }
        return out
    }
}
