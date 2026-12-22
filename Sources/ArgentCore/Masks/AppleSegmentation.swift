import CoreGraphics
import CoreVideo
import CryptoKit
import Foundation
import Vision

/// Every request runs on one fixed pixel path, `Picture`: an 8-bit sRGB `CGImage`, upright, with no alpha. Vision's bytes are
/// the same across processes, devices and both API surfaces, but a linear half-float input changes them slightly (R2), so
/// nothing else is ever fed. Each request's revision is pinned, as `FaceMeter`'s is, though the segmentation requests have
/// only one each (R2): what pins a seed is that its pixels are stored, never regenerated (plan section 3, "Why store the
/// result"). The calls are synchronous, as `FaceMeter.detections` is; the caller picks the queue. No request sets a compute
/// device: forcing one on Vision's tap request killed R2's process with SIGKILL, and on the others it changed nothing.
public enum AppleSegmentation {
    public static let subjectEngine = "vision.foreground-instance"
    public static let subjectRevision = 1
    public static let personEngine = "vision.person-segmentation"
    public static let personRevision = 1

    public struct Picture: @unchecked Sendable {
        public let image: CGImage
        public let width: Int
        public let height: Int
        public let sha256: String

        public init(_ image: CGImage) throws {
            let width = image.width, height = image.height
            guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else {
                throw MaskError.invalid("a picture has a size")
            }
            let made: CGImage, bytes: CFData
            if let kept = Self.fixedPath(image) {
                (made, bytes) = (image, kept)
            } else {
                (made, bytes) = try Self.drawn(image, width: width, height: height, space: space)
            }
            var hash = SHA256()
            hash.update(data: Data("ARGENT-PICTURE-1\n".utf8))
            for side in [UInt32(width), UInt32(height)] { withUnsafeBytes(of: side.littleEndian) { hash.update(bufferPointer: $0) } }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: CFDataGetBytePtr(bytes), count: CFDataGetLength(bytes)))
            withExtendedLifetime(bytes) {}
            self.image = made
            self.width = width
            self.height = height
            self.sha256 = MaskSet.hex(hash.finalize())
        }

        /// The bytes of an image already on the fixed path, which drawing would only copy: 8-bit sRGB rows end to end, every fourth
        /// byte opaque. `MaskInputPicture` makes these.
        private static func fixedPath(_ image: CGImage) -> CFData? {
            guard image.bitsPerComponent == 8, image.bitsPerPixel == 32, image.bytesPerRow == image.width * 4, image.decode == nil,
                  image.bitmapInfo.rawValue == CGImageAlphaInfo.noneSkipLast.rawValue, image.colorSpace?.name == CGColorSpace.sRGB,
                  let data = image.dataProvider?.data, CFDataGetLength(data) == image.height * image.bytesPerRow else { return nil }
            let opaque = UnsafeRawBufferPointer(start: CFDataGetBytePtr(data), count: CFDataGetLength(data)).withMemoryRebound(to: UInt8.self) { bytes in
                var all: UInt8 = 255
                for i in 0..<(bytes.count / 4) { all &= bytes[i * 4 + 3] }
                return all == 255
            }
            return opaque ? data : nil
        }

        private static func drawn(_ image: CGImage, width: Int, height: Int, space: CGColorSpace) throws -> (CGImage, CFData) {
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                context.interpolationQuality = .none
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            guard drawn else { throw MaskError.invalid("a picture can be drawn in 8-bit sRGB") }
            for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
            let data = Data(bytes) as CFData
            guard let provider = CGDataProvider(data: data),
                  let made = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                     space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
                throw MaskError.invalid("a picture can be drawn in 8-bit sRGB")
            }
            return (made, data)
        }

        public var bytes: [UInt8] {
            guard let data = image.dataProvider?.data else { return [] }
            return Array(Data(referencing: data as NSData))
        }

        fileprivate func handler() -> VNImageRequestHandler {
            VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        }
    }

    /// Subject: every foreground instance as one mask (decision 11), Vision's 512 × 512 label map with each instance set to 255
    /// (S3: refines as well as Apple's scaled mask at a tenth to a fortieth of its bytes). The map spans the whole picture
    /// whatever its aspect. `.nothingFound` when Vision finds no instance, as on about 30 % of landscapes (R2: 21 of 70 frames).
    public static func subject(_ picture: Picture, source: SeedSource) throws -> SmartResult {
        let request = subjectRequest()
        try picture.handler().perform([request])
        var parameters = ["request.revision": String(subjectRevision)]
        guard let observation = request.results?.first, !observation.allInstances.isEmpty else {
            parameters["instances"] = "0"
            return .nothingFound(.subject, source.provenance(engine: subjectEngine, revision: subjectRevision,
                                                             parameters: parameters, picture: picture))
        }
        let labels = try plane(of: observation.instanceMask)
        parameters["instances"] = String(observation.allInstances.count)
        parameters["confidence"] = "\(observation.confidence)"
        parameters["seed"] = "labels > 0"
        let raster = try MaskRaster(width: labels.width, height: labels.height, plane: labels.plane.map { $0 > 0 ? 255 : 0 })
        let provenance = source.provenance(engine: subjectEngine, revision: subjectRevision, parameters: parameters, picture: picture)
        guard raster.plane.contains(255) else { return .nothingFound(.subject, provenance) }
        return .seed(SmartSeed(kind: .subject, raster: raster, provenance: provenance))
    }

    public static func background(_ picture: Picture, source: SeedSource) throws -> SmartResult {
        background(from: try subject(picture, source: source))
    }

    public static func background(from subject: SmartResult) -> SmartResult {
        switch subject {
        case .seed(let seed): return .seed(SmartSeed(kind: .background, raster: seed.raster, provenance: seed.provenance, edge: seed.edge))
        case .nothingFound(_, let provenance): return .nothingFound(.background, provenance)
        }
    }

    /// Person: everyone in the frame as one matte, Vision's `.accurate` matte as returned, 8-bit, 2016 × 1512 for a landscape
    /// (R2, S3). It is 4:3 whatever the picture's aspect and is stretched over the whole picture, `uv = (x + 0.5) / w` on both
    /// axes, which registers (S3: scale error under 0.8 %, x and y alike). Vision returns a blank matte when it sees nobody,
    /// so `.nothingFound` when no pixel reaches the selected level, 0.5, with the matte's largest value in its provenance.
    /// Vision also calls some things people that are not (R2: dogs, a flower, a faucet); the Subtract brush repairs those.
    public static func person(_ picture: Picture, source: SeedSource) throws -> SmartResult {
        let request = personRequest()
        try picture.handler().perform([request])
        guard let observation = request.results?.first else {
            throw MaskError.invalid("Vision's person segmentation returned no matte")
        }
        let matte = try plane(of: observation.pixelBuffer)
        var parameters = ["request.revision": String(personRevision), "quality": "accurate", "format": "OneComponent8",
                          "confidence": "\(observation.confidence)", "returned": "\(matte.width)x\(matte.height)"]
        let maximum = matte.plane.max() ?? 0
        guard maximum >= SmartSeed.selectedLevel else {
            parameters["maximum"] = String(maximum)
            return .nothingFound(.person, source.provenance(engine: personEngine, revision: personRevision, parameters: parameters,
                                                            picture: picture))
        }
        let provenance = source.provenance(engine: personEngine, revision: personRevision, parameters: parameters, picture: picture)
        return .seed(SmartSeed(kind: .person, raster: try MaskRaster(width: matte.width, height: matte.height, plane: matte.plane),
                               provenance: provenance))
    }

    public static func waterScore(_ picture: Picture) throws -> WaterScore {
        let request = waterRequest()
        try picture.handler().perform([request])
        let wanted = Set(WaterGate.identifiers)
        var labels: [String: Float] = [:]
        for observation in request.results ?? [] where wanted.contains(observation.identifier) {
            labels[observation.identifier] = max(labels[observation.identifier] ?? 0, observation.confidence)
        }
        return WaterScore(labels: labels)
    }

    /// Pays what each request costs a process once, whatever it is shown: about 80 ms for Person, 60 for Subject and 10 for the
    /// water gate, so a click after this only infers. A blank picture is enough, and what is found in it is dropped.
    public static func warm() {
        let side = 64
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(repeating: 255, count: side * side * 4) as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let picture = try? Picture(image) else { return }
        let requests: [VNRequest] = [subjectRequest(), waterRequest(), personRequest()]
        for request in requests { try? picture.handler().perform([request]) }
    }

    private static func subjectRequest() -> VNGenerateForegroundInstanceMaskRequest {
        let request = VNGenerateForegroundInstanceMaskRequest()
        request.revision = VNGenerateForegroundInstanceMaskRequestRevision1
        return request
    }

    private static func personRequest() -> VNGeneratePersonSegmentationRequest {
        let request = VNGeneratePersonSegmentationRequest()
        request.revision = VNGeneratePersonSegmentationRequestRevision1
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }

    private static func waterRequest() -> VNClassifyImageRequest {
        let request = VNClassifyImageRequest()
        request.revision = VNClassifyImageRequestRevision2
        return request
    }

    static func plane(of buffer: CVPixelBuffer) throws -> (width: Int, height: Int, plane: [UInt8]) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8 else {
            throw MaskError.invalid("Vision returned a mask that is not 8-bit")
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self), rowBytes >= width else {
            throw MaskError.invalid("Vision returned a mask that cannot be read")
        }
        var plane = [UInt8](repeating: 0, count: width * height)
        plane.withUnsafeMutableBufferPointer { out in
            for y in 0..<height { (out.baseAddress! + y * width).update(from: base + y * rowBytes, count: width) }
        }
        return (width, height, plane)
    }
}
