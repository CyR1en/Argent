import ArgentCore
import ArgentRoll
import Foundation

/// Pixel measurements use the same oriented, trimmed canvas and rounding as ResolvedGeometry.
struct CropSizing {
    typealias Size = ARWLayout.Size
    enum Axis { case width, height }

    let source: Size
    let settings: GeometrySettings

    var canvas: Size {
        settings.orientation.swapsAxes ? Size(width: source.height, height: source.width) : source
    }

    var pixels: Size {
        let size = settings.crop.pixelSize(canvasWidth: canvas.width, canvasHeight: canvas.height)
        return Size(width: size.width, height: size.height)
    }

    /// Lock the current shape without moving the frame. Keep ratios small enough to read where possible.
    static func ratio(width: Int, height: Int) -> GeometrySettings.AspectRatio {
        var x = width, y = height
        while y != 0 { (x, y) = (y, x % y) }
        return .custom(width: width / max(x, 1), height: height / max(x, 1))
    }

    /// Accept common output dimensions as well as short ratios, including the exact
    /// pixel pair produced when a free crop is locked.
    static func customRatio(width: String, height: String) -> GeometrySettings.AspectRatio? {
        func component(_ text: String) -> Int? {
            guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  (1...99_999).contains(value) else { return nil }
            return value
        }
        guard let w = component(width), let h = component(height) else { return nil }
        return ratio(width: w, height: h)
    }

    private var framing: GeometrySettings.CropRect { settings.straightenReference ?? settings.crop }

    /// A preset changes the shape at the same fraction of a full frame. Repeatedly inscribing the
    /// new shape inside the old one loses most of the photograph after just a few orientation swaps.
    func selecting(_ lock: GeometrySettings.AspectRatio) throws -> GeometrySettings {
        let next = try settings.settingAspectLock(lock)
        guard let ratio = lock.ratio(canvasWidth: canvas.width, canvasHeight: canvas.height) else { return next }
        return try reframed(next, ratio: ratio)
    }

    func swapping() throws -> GeometrySettings {
        let lock: GeometrySettings.AspectRatio
        switch settings.aspectLock {
        case .original: lock = Self.ratio(width: canvas.height, height: canvas.width)
        case .free: lock = .free
        case .custom:
            let swapped = settings.aspectLock.swapped
            lock = swapped == Self.ratio(width: canvas.width, height: canvas.height) ? .original : swapped
        }
        if lock != .free { return try selecting(lock) }
        let swapped = (Double(framing.height) * Double(canvas.height)) / (Double(framing.width) * Double(canvas.width))
        return try reframed(settings, ratio: swapped)
    }

    private func reframed(_ next: GeometrySettings, ratio: Double) throws -> GeometrySettings {
        let normalized = ratio * Double(canvas.height) / Double(canvas.width)
        let extent = Double(max(framing.width, framing.height))
        let minimum = Double(GeometrySettings.CropRect.minimumExtent)
        let width = max(minimum, minimum * normalized, extent * min(1, normalized))
        let height = width / normalized
        guard width <= 1.0000001, height <= 1.0000001 else {
            throw ManualDevelopmentError.invalidGeometry("Choose a less extreme ratio. Each side must keep at least 5% of the photo.")
        }
        let crop = try centered(width: width, height: height, around: framing)
        let result = try next.settingCrop(crop).straightened(to: next.straighten, sourceWidth: source.width, sourceHeight: source.height)
        guard abs(Double(result.crop.width) / Double(result.crop.height) / normalized - 1) < 0.00001 else {
            throw ManualDevelopmentError.invalidGeometry("This ratio won’t fit the corrected photo.")
        }
        return result
    }

    /// A typed size is a promise. Keep the centre if possible, move the box if necessary, and
    /// refuse a size that would require a different number of pixels or expose a blank corner.
    func resized(_ axis: Axis, to value: Int) throws -> GeometrySettings {
        let size = pixels
        guard value > 0, value <= (axis == .width ? canvas.width : canvas.height) else {
            throw ManualDevelopmentError.invalidGeometry("Enter a size within the \(canvas.width) × \(canvas.height) px photo.")
        }
        if value == (axis == .width ? size.width : size.height) { return settings }
        let ratio = settings.aspectLock.ratio(canvasWidth: canvas.width, canvasHeight: canvas.height)
        // A free crop's other side keeps its own extent, not its count of whole pixels: the smallest crop of a 7008-pixel
        // canvas is 350.4 pixels wide, and 350 is under the least a crop may be.
        let width = axis == .width ? Double(value) : ratio.map { Double(value) * $0 } ?? Double(settings.crop.width) * Double(canvas.width)
        let height = axis == .height ? Double(value) : ratio.map { Double(value) / $0 } ?? Double(settings.crop.height) * Double(canvas.height)
        guard width <= Double(canvas.width) + 0.00001, height <= Double(canvas.height) + 0.00001 else {
            throw ManualDevelopmentError.invalidGeometry("This size exceeds the photo. Try a smaller value or unlock the ratio.")
        }
        let minimum = GeometrySettings.CropRect.minimumExtent
        let minPixels = GeometrySettings.CropRect.minimumPixels
        guard Float(width / Double(canvas.width)) >= minimum, Float(height / Double(canvas.height)) >= minimum,
              width.rounded() >= Double(min(minPixels, canvas.width)), height.rounded() >= Double(min(minPixels, canvas.height)) else {
            let w = min(canvas.width, max(minPixels, Int((Float(canvas.width) * minimum).rounded(.up))))
            let h = min(canvas.height, max(minPixels, Int((Float(canvas.height) * minimum).rounded(.up))))
            throw ManualDevelopmentError.invalidGeometry("Keep at least \(w) px wide and \(h) px high. Use Develop to export smaller.")
        }
        let crop = try centered(width: width / Double(canvas.width), height: height / Double(canvas.height), around: settings.crop)
        var next = settings.settingCrop(crop)
        if next.constrainToImage {
            let resolved = try ResolvedGeometry(next, sourceWidth: source.width, sourceHeight: source.height, applyCrop: false)
            if !resolved.containsCrop(crop) {
                next = next.constrained(sourceWidth: source.width, sourceHeight: source.height)
                guard resolved.containsCrop(next.crop),
                      CropSizing(source: source, settings: next).pixels == Size(width: Int(width.rounded()), height: Int(height.rounded())) else {
                    throw ManualDevelopmentError.invalidGeometry("This size won’t fit the corrected photo. Try a smaller value.")
                }
            }
        }
        return next
    }

    private func centered(width: Double, height: Double, around rect: GeometrySettings.CropRect) throws -> GeometrySettings.CropRect {
        let x = min(max(0, Double(rect.midX) - width / 2), 1 - width)
        let y = min(max(0, Double(rect.midY) - height / 2), 1 - height)
        return try .init(x: Float(x), y: Float(y), width: Float(width), height: Float(height))
    }
}

extension RollModel {
    func nativeCropSize(for frame: Frame) -> CropSizing.Size? {
        frameNativeSize?.orientedSize(for: pictureSource(for: frame))
    }

    func cropSourceSize(for frame: Frame, nativeLongSide: Int? = nil) -> CropSizing.Size {
        if let size = nativeCropSize(for: frame), nativeLongSide == nil || nativeLongSide == max(size.width, size.height) { return size }
        let (width, height) = FrameAspect.sourceDimensions(for: frame, nativeLongSide: nativeLongSide)
        return .init(width: width, height: height)
    }

    func setCropAspectLock(_ ratio: GeometrySettings.AspectRatio, for frame: Frame, nativeLongSide: Int? = nil) {
        editCrop(for: frame, nativeLongSide: nativeLongSide, actionName: "Aspect Ratio") { try $0.selecting(ratio) }
    }

    func swapCropOrientation(for frame: Frame, nativeLongSide: Int? = nil) {
        editCrop(for: frame, nativeLongSide: nativeLongSide, actionName: "Swap Crop Orientation") { try $0.swapping() }
    }

    func toggleCropLock(for frame: Frame) {
        let name = geometrySettings(for: frame).aspectLock == .free ? "Lock Aspect Ratio" : "Unlock Aspect Ratio"
        editCrop(for: frame, actionName: name) { sizing in
            let lock = sizing.settings.aspectLock == .free
                ? CropSizing.ratio(width: sizing.pixels.width, height: sizing.pixels.height) : .free
            return try sizing.settings.settingAspectLock(lock)
        }
    }

    func resizeCrop(_ axis: CropSizing.Axis, to value: Int, for frame: Frame) {
        // A typed size counts the raw's own pixels: of the raw the size was read from, still the one on disk. Checked here,
        // at the one edit that promises a count, and not where the size is only drawn or dragged against, which ask at
        // every step and must not go to the disk for it.
        guard nativeCropSize(for: frame) != nil else { return }
        // Said, not dropped: the field keeps what was typed and Done stays, as for any size that cannot be had.
        guard pictureSource(for: frame).isCurrent else {
            cropEditor.validationMessage = "This photo’s file has changed. Try again once it reloads."
            return
        }
        editCrop(for: frame, actionName: "Resize Crop") { try $0.resized(axis, to: value) }
    }

    private func editCrop(for frame: Frame, nativeLongSide: Int? = nil, actionName: String,
                          change: (CropSizing) throws -> GeometrySettings) {
        if cropEditor.activeTool == .quad { cropEditor.activeTool = .crop }
        let current = geometrySettings(for: frame)
        do {
            let next = try change(CropSizing(source: cropSourceSize(for: frame, nativeLongSide: nativeLongSide), settings: current))
            guard next != current else { return }
            cropEditor.validationMessage = nil
            setGeometry(next, for: frame, actionName: actionName)
        } catch {
            cropEditor.validationMessage = error.localizedDescription
        }
    }
}
