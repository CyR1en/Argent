import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation

enum FrameAspect {
    static func sourceAspect(for frame: Frame) -> CGFloat {
        frame.info.isPortrait ? (2.0 / 3.0) : (3.0 / 2.0)
    }

    static func sourceDimensions(for frame: Frame, nativeLongSide: Int? = nil) -> (width: Int, height: Int) {
        let long = max(16, nativeLongSide ?? 6000)
        let short = max(16, (2 * long + 2) / 3)
        return frame.info.isPortrait ? (short, long) : (long, short)
    }

    static func ratio(for frame: Frame, geometry: GeometrySettings = .identity, showingUncropped: Bool = false) -> CGFloat {
        let canvasPortrait = geometry.orientation.swapsAxes ? !frame.info.isPortrait : frame.info.isPortrait
        let canvasRatio: CGFloat = canvasPortrait ? (2.0 / 3.0) : (3.0 / 2.0)
        if showingUncropped { return canvasRatio }
        return max(0.05, canvasRatio * CGFloat(geometry.crop.width) / CGFloat(geometry.crop.height))
    }

    static func fittedLongSide(in area: CGSize, aspectRatio: CGFloat) -> CGFloat {
        guard area.width > 0, area.height > 0, aspectRatio.isFinite, aspectRatio > 0 else { return 0 }
        if aspectRatio >= 1 { return min(area.width, area.height * aspectRatio) }
        return min(area.height, area.width / aspectRatio)
    }

    static func pixelSize(longSide: Int, aspectRatio: CGFloat) -> CGSize {
        let long = max(1, longSide)
        if abs(aspectRatio - 1.5) < 1e-6 {
            return CGSize(width: long, height: (2 * long + 2) / 3)
        }
        if abs(aspectRatio - 2.0 / 3.0) < 1e-6 {
            return CGSize(width: (2 * long + 2) / 3, height: long)
        }
        if aspectRatio >= 1 {
            return CGSize(width: long, height: max(1, Int((CGFloat(long) / aspectRatio).rounded())))
        }
        return CGSize(width: max(1, Int((CGFloat(long) * aspectRatio).rounded())), height: long)
    }

    static func outputLongSide(nativeLongSide: Int, frame: Frame, geometry: GeometrySettings = .identity,
                               showingUncropped: Bool = false) -> Int {
        let long = max(1, nativeLongSide)
        if geometry.isIdentity || showingUncropped { return long }
        let (width, height) = sourceDimensions(for: frame, nativeLongSide: long)
        if let resolved = try? ResolvedGeometry(geometry, sourceWidth: width, sourceHeight: height, applyCrop: true) {
            return max(1, max(resolved.outputWidth, resolved.outputHeight))
        }
        let (canvasWidth, canvasHeight) = geometry.orientation.swapsAxes ? (height, width) : (width, height)
        let outputWidth = max(1, Int((Double(canvasWidth) * Double(geometry.crop.width)).rounded()))
        let outputHeight = max(1, Int((Double(canvasHeight) * Double(geometry.crop.height)).rounded()))
        return max(outputWidth, outputHeight)
    }

    static func wellInsets(aspectRatio: CGFloat, wellWidth: CGFloat) -> (horizontal: CGFloat, vertical: CGFloat) {
        let wellHeight = wellWidth * 2 / 3
        let wellAspect: CGFloat = 1.5
        if aspectRatio < wellAspect {
            return (max(0, ((wellWidth - wellHeight * aspectRatio) / 2).rounded()), 0)
        }
        if aspectRatio > wellAspect {
            return (0, max(0, ((wellHeight - wellWidth / aspectRatio) / 2).rounded()))
        }
        return (0, 0)
    }
}
