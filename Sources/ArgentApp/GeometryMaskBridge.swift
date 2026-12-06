import ArgentCore
import CoreGraphics
import Foundation
import simd

extension FrameGeometry {
    /// An area point in the source photograph's `MaskSpace`, in long-side units from its top left.
    func maskPoint(_ point: CGPoint) -> MaskPoint {
        if let resolved = resolvedGeometry, !resolved.isIdentity {
            guard picture.width > 0, picture.height > 0 else { return MaskPoint(x: 0, y: 0) }
            return resolved.outputToSource(normalized(point))
        }
        guard longSide > 0 else { return MaskPoint(x: 0, y: 0) }
        return MaskPoint(x: Float((point.x - picture.minX) / longSide), y: Float((point.y - picture.minY) / longSide))
    }

    /// The area point of a source `MaskSpace` position, on or off the displayed picture.
    func point(for position: MaskPoint) -> CGPoint {
        if let resolved = resolvedGeometry, !resolved.isIdentity {
            return point(forNormalized: resolved.sourceToOutput(position))
        }
        return CGPoint(x: picture.minX + CGFloat(position.x) * longSide, y: picture.minY + CGFloat(position.y) * longSide)
    }

    /// The source photograph's bottom-right corner in `MaskSpace`.
    var maskExtent: MaskPoint {
        if let resolved = resolvedGeometry, !resolved.isIdentity {
            let long = Float(max(resolved.sourceWidth, resolved.sourceHeight))
            guard long > 0 else { return MaskPoint(x: 1, y: 1) }
            return MaskPoint(x: Float(resolved.sourceWidth) / long, y: Float(resolved.sourceHeight) / long)
        }
        guard longSide > 0 else { return MaskPoint(x: 1, y: 1) }
        return MaskPoint(x: Float(picture.width / longSide), y: Float(picture.height / longSide))
    }

    func sourceNormalized(for position: MaskPoint) -> CGPoint {
        let extent = maskExtent
        guard extent.x > 0, extent.y > 0 else { return .zero }
        return CGPoint(x: CGFloat(position.x / extent.x), y: CGFloat(position.y / extent.y))
    }

    func maskPoint(forSourceNormalized fractions: CGPoint) -> MaskPoint {
        let extent = maskExtent
        return MaskPoint(x: Float(fractions.x) * extent.x, y: Float(fractions.y) * extent.y)
    }

    func sourceNormalized(_ point: CGPoint) -> CGPoint {
        if let resolved = resolvedGeometry, !resolved.isIdentity {
            return GeometryCoverageWarp.sourceNormalized(forOutputNormalized: normalized(point), resolved: resolved)
        }
        return normalized(point)
    }

    func point(forSourceNormalized fractions: CGPoint) -> CGPoint {
        if let resolved = resolvedGeometry, !resolved.isIdentity {
            return point(forNormalized: GeometryCoverageWarp.outputNormalized(forSourceNormalized: fractions, resolved: resolved))
        }
        return point(forNormalized: fractions)
    }

    /// Screen points per unit of source `MaskSpace`, using the local area scale of the transform.
    func sourceLongSideScale(at areaPoint: CGPoint? = nil) -> CGFloat {
        guard let resolved = resolvedGeometry, !resolved.isIdentity else { return longSide }
        let origin = areaPoint ?? center
        let mp = maskPoint(origin)
        let epsilon: Float = 1e-3
        let p0 = point(for: mp)
        let px = point(for: MaskPoint(x: mp.x + epsilon, y: mp.y))
        let py = point(for: MaskPoint(x: mp.x, y: mp.y + epsilon))
        let step = CGFloat(epsilon)
        let jx = CGPoint(x: (px.x - p0.x) / step, y: (px.y - p0.y) / step)
        let jy = CGPoint(x: (py.x - p0.x) / step, y: (py.y - p0.y) / step)
        let areaScale = abs(jx.x * jy.y - jx.y * jy.x)
        let scale = sqrt(areaScale)
        guard scale.isFinite, scale > 0 else { return longSide }
        return scale
    }
}

enum GeometryCoverageWarp {
    nonisolated static func sourceDimensions(portrait: Bool, longSide: Int) -> (width: Int, height: Int) {
        let long = max(16, longSide)
        let short = max(16, (2 * long + 2) / 3)
        return portrait ? (short, long) : (long, short)
    }

    nonisolated static func sourceRasterLongSide(outputLongSide: Int, geometry: GeometrySettings, maximumLongSide: Int = 2048) -> Int {
        let requested = max(1, outputLongSide)
        let cropMin = Double(min(geometry.crop.width, geometry.crop.height))
        if cropMin <= 0 || cropMin >= 1 { return min(maximumLongSide, requested) }
        let scaled = Int(ceil(Double(requested) / max(0.2, cropMin)))
        return max(requested, min(maximumLongSide, scaled))
    }

    nonisolated static func outputDimensions(for resolved: ResolvedGeometry, maxLongSide: Int) -> (width: Int, height: Int) {
        let limit = max(1, maxLongSide)
        let ow = resolved.outputWidth, oh = resolved.outputHeight
        guard ow > 0, oh > 0 else { return (limit, limit) }
        let long = max(ow, oh)
        if long <= limit { return (ow, oh) }
        let scale = Double(limit) / Double(long)
        return (max(1, Int((Double(ow) * scale).rounded())), max(1, Int((Double(oh) * scale).rounded())))
    }

    nonisolated static func outputNormalized(forSourceNormalized fractions: CGPoint, resolved: ResolvedGeometry) -> CGPoint {
        let long = Double(max(resolved.sourceWidth, resolved.sourceHeight))
        let mp = MaskPoint(x: Float(Double(fractions.x) * Double(resolved.sourceWidth) / long),
                           y: Float(Double(fractions.y) * Double(resolved.sourceHeight) / long))
        return resolved.sourceToOutput(mp)
    }

    nonisolated static func sourceNormalized(forOutputNormalized fractions: CGPoint, resolved: ResolvedGeometry) -> CGPoint {
        let mp = resolved.outputToSource(fractions)
        let long = Double(max(resolved.sourceWidth, resolved.sourceHeight))
        guard resolved.sourceWidth > 0, resolved.sourceHeight > 0 else { return .zero }
        return CGPoint(x: Double(mp.x) * long / Double(resolved.sourceWidth),
                       y: Double(mp.y) * long / Double(resolved.sourceHeight))
    }

    /// Bounds the visible source region, including a small margin for the coverage samples.
    nonisolated static func sourceFractions(for outputFractions: CGRect, resolved: ResolvedGeometry) -> CGRect? {
        let inverse = promoted(resolved.inverseHomography)
        let outputWidth = Double(resolved.outputWidth), outputHeight = Double(resolved.outputHeight)
        let sourceWidth = Double(resolved.sourceWidth), sourceHeight = Double(resolved.sourceHeight)
        var minU = Double.infinity, minV = Double.infinity
        var maxU = -Double.infinity, maxV = -Double.infinity
        for j in 0...4 {
            let v = Double(outputFractions.minY) + Double(outputFractions.height) * Double(j) / 4
            for i in 0...4 {
                let u = Double(outputFractions.minX) + Double(outputFractions.width) * Double(i) / 4
                let p = inverse * SIMD3(u * outputWidth, (1 - v) * outputHeight, 1)
                guard p.z > 1e-4 else { continue }
                let x = p.x / p.z, y = p.y / p.z
                guard x.isFinite, y.isFinite else { continue }
                let sourceU = x / sourceWidth, sourceV = 1 - y / sourceHeight
                minU = min(minU, sourceU)
                minV = min(minV, sourceV)
                maxU = max(maxU, sourceU)
                maxV = max(maxV, sourceV)
            }
        }
        guard minU.isFinite else { return nil }
        let pad = 2.0 / Double(max(1, min(resolved.sourceWidth, resolved.sourceHeight)))
        let bounds = CGRect(x: minU - pad, y: minV - pad, width: maxU - minU + 2 * pad, height: maxV - minV + 2 * pad)
        let clamped = bounds.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else { return nil }
        return clamped
    }

    /// Samples top-down 8-bit coverage through the inverse geometry at output pixel centers.
    nonisolated static func warp(_ source: [UInt8], sourceWidth: Int, sourceHeight: Int,
                                 sourceFrame: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                                 resolved: ResolvedGeometry, outputWidth: Int, outputHeight: Int,
                                 outputFrame: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [UInt8] {
        guard outputWidth > 0, outputHeight > 0 else { return [] }
        let (outputCount, outputOverflow) = outputWidth.multipliedReportingOverflow(by: outputHeight)
        guard !outputOverflow else { return [] }
        var output = [UInt8](repeating: 0, count: outputCount)
        let (sourceCount, sourceOverflow) = sourceWidth.multipliedReportingOverflow(by: sourceHeight)
        guard sourceWidth > 0, sourceHeight > 0, !sourceOverflow, source.count == sourceCount,
              sourceFrame.width > 0, sourceFrame.height > 0, outputFrame.width > 0, outputFrame.height > 0 else { return output }

        // Compose the pixel-center offset and both row flips with the bottom-up texture homography.
        let outputTextureWidth = Double(resolved.outputWidth), outputTextureHeight = Double(resolved.outputHeight)
        let outputStepX = Double(outputFrame.width) / Double(outputWidth)
        let outputStepY = Double(outputFrame.height) / Double(outputHeight)
        let ax = outputStepX * outputTextureWidth
        let bx = (Double(outputFrame.minX) + 0.5 * outputStepX) * outputTextureWidth
        let ay = -outputStepY * outputTextureHeight
        let by = (1 - Double(outputFrame.minY) - 0.5 * outputStepY) * outputTextureHeight
        let outToTex = simd_double3x3(rows: [SIMD3(ax, 0, bx), SIMD3(0, ay, by), SIMD3(0, 0, 1)])
        let texToNorm = simd_double3x3(rows: [SIMD3(1.0 / Double(resolved.sourceWidth), 0, 0),
                                              SIMD3(0, -1.0 / Double(resolved.sourceHeight), 1), SIMD3(0, 0, 1)])
        let m = texToNorm * promoted(resolved.inverseHomography) * outToTex
        let xStep = m.columns.0, yStep = m.columns.1, origin = m.columns.2

        let frameX = Double(sourceFrame.minX), frameY = Double(sourceFrame.minY)
        let frameWidth = Double(sourceFrame.width), frameHeight = Double(sourceFrame.height)
        let rasterWidth = Double(sourceWidth), rasterHeight = Double(sourceHeight)
        let lastX = sourceWidth - 1, lastY = sourceHeight - 1
        source.withUnsafeBufferPointer { input in
            output.withUnsafeMutableBufferPointer { target in
                for oy in 0..<outputHeight {
                    var position = origin + yStep * Double(oy)
                    let outputRow = oy * outputWidth
                    for ox in 0..<outputWidth {
                        let p = position
                        position += xStep
                        guard p.z > 1e-6 else { continue }
                        let u = p.x / p.z, v = p.y / p.z
                        guard u >= 0, u <= 1, v >= 0, v <= 1 else { continue }
                        let lx = (u - frameX) / frameWidth, ly = (v - frameY) / frameHeight
                        guard lx >= 0, lx <= 1, ly >= 0, ly <= 1 else { continue }

                        let fx = min(max(lx * rasterWidth - 0.5, 0), Double(lastX))
                        let fy = min(max(ly * rasterHeight - 0.5, 0), Double(lastY))
                        let x0 = Int(fx), y0 = Int(fy)
                        let x1 = min(x0 + 1, lastX), y1 = min(y0 + 1, lastY)
                        let dx = fx - Double(x0), dy = fy - Double(y0)
                        let topRow = y0 * sourceWidth, bottomRow = y1 * sourceWidth
                        let topLeft = Double(input[topRow + x0]), topRight = Double(input[topRow + x1])
                        let bottomLeft = Double(input[bottomRow + x0]), bottomRight = Double(input[bottomRow + x1])
                        let top = topLeft + (topRight - topLeft) * dx
                        let bottom = bottomLeft + (bottomRight - bottomLeft) * dx
                        target[outputRow + ox] = UInt8((top + (bottom - top) * dy).rounded())
                    }
                }
            }
        }
        return output
    }

    private nonisolated static func promoted(_ matrix: simd_float3x3) -> simd_double3x3 {
        simd_double3x3(columns: (SIMD3<Double>(matrix.columns.0), SIMD3<Double>(matrix.columns.1), SIMD3<Double>(matrix.columns.2)))
    }
}
