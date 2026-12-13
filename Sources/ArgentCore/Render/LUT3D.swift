import CryptoKit
import Darwin
import Foundation
import Metal
import simd

private let hostIsLittleEndian = UInt32(1).littleEndian == 1

/// The log encoding that maps scene-linear light onto a LUT's 0...1 input domain.
///
/// Mid-gray (0.18) sits `stopsBelowMidGray / (stopsBelowMidGray + stopsAboveMidGray)`
/// of the way up. The defaults cover eight stops below and five above. The top was four
/// until bake contract 2: Apple's highlight recovery extends clipped neutrals to about
/// +4.95 EV over 0.18 once the exposure anchor is applied, and a +4 top would clamp them.
/// The same defaults live in `bake/argent_bake/encoding.py`; change both together. A stock
/// manifest carries its own numbers, and the loader reads them from there.
public struct LogEncoding: Sendable, Equatable {
    public var stopsBelowMidGray: Float
    public var stopsAboveMidGray: Float
    public var midGray: Float

    public init(stopsBelowMidGray: Float = 8, stopsAboveMidGray: Float = 5, midGray: Float = 0.18) {
        self.stopsBelowMidGray = stopsBelowMidGray
        self.stopsAboveMidGray = stopsAboveMidGray
        self.midGray = midGray
    }

    public var range: Float { stopsBelowMidGray + stopsAboveMidGray }

    public func encode(_ linear: Float) -> Float {
        let stops = log2(max(linear, min(1e-6, decode(0))) / midGray)
        return min(max((stops + stopsBelowMidGray) / range, 0), 1)
    }

    public func decode(_ encoded: Float) -> Float {
        midGray * pow(2, encoded * range - stopsBelowMidGray)
    }
}

/// Mirrors `struct LUTParams` in the Metal source.
public struct LUTParams: Sendable {
    public var logMin: Float
    public var logMax: Float
    public var midGray: Float
    public var lutSize: UInt32
    /// Stops added to the scene's exposure before the log encoding. Rated at lands here.
    public var exposureStops: Float = 0
    var silverR: Float = 0
    var silverG: Float = 0
    var silverB: Float = 0
    var domainMin: SIMD4<Float> = .zero
    var domainMax = SIMD4<Float>(repeating: 1)
    var layer = LayerExposureParameters()
}

/// Shared layout with Metal. Mode 1 addresses the negative directly. Mode 2 stores a scaled
/// exposure in the existing density surface for spatial transport, before any LUT ceiling.
struct LayerExposureParameters: Sendable, Equatable {
    var matrix = matrix_identity_float3x3
    var cameraGray = SIMD3<Float>(repeating: 1)
    var targetGain = SIMD3<Float>(repeating: 1)
    var epsilon: Float = 0
    var storageScale: Float = 1
    var mode: UInt32 = 0
    var transport = SIMD4<Float>.zero

    init() {}

    init(stock: Stock, illuminantID: String?) {
        guard stock.negativeCoordinateSpace == .layerLog else { return }
        let native = stock.exposureTransform
        let light = stock.captureTransform(illuminantID)
        matrix = light?.matrix ?? native?.matrix ?? matrix_identity_float3x3
        cameraGray = light?.cameraGray ?? native?.nativeReferenceGray ?? cameraGray
        targetGain = light?.targetGain ?? targetGain
        epsilon = native?.softFloorEpsilon ?? 0.02
        mode = 1
    }

    func exposure(compressed v: SIMD3<Float>, gain: Float) -> SIMD3<Float> {
        let e = targetGain * (matrix * (v / cameraGray))
        let b = targetGain * (max(0, simd_dot(v, Rec2020.luma)) / max(simd_dot(cameraGray, Rec2020.luma), 1e-12))
        var result = e
        for c in 0..<3 {
            result[c] = max(0, e[c] + hypot(e[c], epsilon * b[c])) / (1 + hypot(1, epsilon))
        }
        return result * gain
    }

    func address(_ e: SIMD3<Float>, lut: LUT3D) -> SIMD3<Float> {
        var scale: Float = 1
        for c in 0..<3 { scale = min(scale, 0.18 * exp2(lut.domainMax[c]) / max(e[c], 1e-12)) }
        var raw = e
        for c in 0..<3 { raw[c] = log2(max(e[c] * scale, 0.18 * exp2(lut.domainMin[c])) / 0.18) }
        return raw
    }

}

/// Precomputed CPU-side evaluator for `LayerExposureParameters` that hoists stock/LUT constants
/// out of inner loops while preserving bit-identical arithmetic.
package struct LayerExposureFast: Sendable {
    private let matrix: simd_float3x3
    private let cameraGray: SIMD3<Float>
    private let targetGain: SIMD3<Float>
    private let epsilon: Float
    private let denom: Float
    private let cameraGrayLuma: Float
    private let minExp: SIMD3<Float>
    private let maxExp: SIMD3<Float>

    package init(stock: Stock, illuminantID: String?) {
        let p = LayerExposureParameters(stock: stock, illuminantID: illuminantID)
        matrix = p.matrix
        cameraGray = p.cameraGray
        targetGain = p.targetGain
        epsilon = p.epsilon
        denom = 1 + hypot(1, p.epsilon)
        cameraGrayLuma = max(simd_dot(p.cameraGray, Rec2020.luma), 1e-12)
        let dMin = stock.negative.domainMin
        let dMax = stock.negative.domainMax
        minExp = SIMD3<Float>(0.18 * exp2(dMin.x), 0.18 * exp2(dMin.y), 0.18 * exp2(dMin.z))
        maxExp = SIMD3<Float>(0.18 * exp2(dMax.x), 0.18 * exp2(dMax.y), 0.18 * exp2(dMax.z))
    }

    @inline(__always)
    package func address(exposed v: SIMD3<Float>) -> SIMD3<Float> {
        let e = targetGain * (matrix * (v / cameraGray))
        let b = targetGain * (max(0, simd_dot(v, Rec2020.luma)) / cameraGrayLuma)
        let ex = max(0, e.x + hypot(e.x, epsilon * b.x)) / denom
        let ey = max(0, e.y + hypot(e.y, epsilon * b.y)) / denom
        let ez = max(0, e.z + hypot(e.z, epsilon * b.z)) / denom
        // A layer inside its exposure range contributes a ratio of at least one.
        // Keep the shared scale and divide only for channels that can reduce it.
        let x = max(ex, 1e-12), y = max(ey, 1e-12), z = max(ez, 1e-12)
        var scale: Float = 1
        if x > maxExp.x { scale = maxExp.x / x }
        if y > maxExp.y { scale = min(scale, maxExp.y / y) }
        if z > maxExp.z { scale = min(scale, maxExp.z / z) }
        return SIMD3<Float>(
            log2(max(ex * scale, minExp.x) / 0.18),
            log2(max(ey * scale, minExp.y) / 0.18),
            log2(max(ez * scale, minExp.z) / 0.18)
        )
    }
}

public enum LUTError: Error, CustomStringConvertible {
    case badSize(Int)
    case malformedCube(line: Int, text: String)
    case wrongEntryCount(expected: Int, found: Int)
    case badBinaryMagic
    case unsupportedBinaryVersion(UInt32)
    case wrongBinaryLength(expected: Int, found: Int)
    case invalidValue(index: Int, value: Float)
    case invalidDomain

    public var description: String {
        switch self {
        case .badSize(let n): return "LUT size \(n) is not supported; use 2...128."
        case .malformedCube(let line, let text): return "Malformed .cube at line \(line): \(text)"
        case .wrongEntryCount(let e, let f): return ".cube has \(f) entries but LUT_3D_SIZE implies \(e)."
        case .badBinaryMagic: return "Not a .lut3d file: the first eight bytes are not ARGLUT3D."
        case .unsupportedBinaryVersion(let v): return ".lut3d version \(v) is not supported; this build reads versions 1 and 2."
        case .wrongBinaryLength(let e, let f): return ".lut3d is \(f) bytes but its header implies \(e)."
        case .invalidValue(let index, let value):
            return "LUT value \(index) (\(value)) is not finite in the renderer's half-float storage."
        case .invalidDomain:
            return "LUT domain bounds must be finite, with a positive finite range on each channel."
        }
    }
}

/// A 3D lookup table. What its axes mean depends on the stage it serves.
///
/// The Negative LUT, and the M0 spike's single display LUT, take log-encoded
/// scene-linear RGB. The Print LUT takes the amounts of the negative's three dyes,
/// normalized to 0...1 by the stock's density range, and returns display-linear RGB.
///
/// Storage is red-fastest, `index = ((b * size) + g) * size + r`, which is both the
/// `.cube` file order and the Metal 3D texture order (x = R, y = G, z = B).
public struct LUT3D: Sendable {
    public let size: Int
    public let encoding: LogEncoding
    public var values: [Float]
    public private(set) var domainMin = SIMD3<Float>.zero {
        didSet { updateDomainCache() }
    }
    public private(set) var domainMax = SIMD3<Float>(repeating: 1) {
        didSet { updateDomainCache() }
    }
    @usableFromInline internal var domainSpan = SIMD3<Float>(repeating: 1)
    @usableFromInline internal var isUnitDomain = true
    @usableFromInline internal let maxIndexFloat: Float
    @usableFromInline internal let maxIndexInt: Int
    @usableFromInline internal let strideY: Int
    @usableFromInline internal let strideZ: Int

    private mutating func updateDomainCache() {
        domainSpan = domainMax - domainMin
        // +0 bit for bit: from a minimum of -0, `input - domainMin` turns an input of -0 into +0, which the
        // shortcut `input * maxIndexFloat` would not, and the sign of a zero sample with it.
        isUnitDomain = domainMin.x.bitPattern == 0 && domainMin.y.bitPattern == 0 && domainMin.z.bitPattern == 0
            && domainMax == SIMD3<Float>(repeating: 1)
    }

    public init(size: Int, encoding: LogEncoding = LogEncoding(), values: [Float]) throws {
        guard (2...128).contains(size) else { throw LUTError.badSize(size) }
        guard values.count == size * size * size * 3 else {
            throw LUTError.wrongEntryCount(expected: size * size * size, found: values.count / 3)
        }
        try Self.validateValues(values)
        self.size = size
        self.encoding = encoding
        self.values = values
        self.maxIndexFloat = Float(size - 1)
        self.maxIndexInt = size - 2
        self.strideY = size * 3
        self.strideZ = size * size * 3
    }

    public var params: LUTParams {
        LUTParams(logMin: -encoding.stopsBelowMidGray, logMax: encoding.stopsAboveMidGray,
                  midGray: encoding.midGray, lutSize: UInt32(size),
                  domainMin: SIMD4(domainMin, 0), domainMax: SIMD4(domainMax, 1))
    }

    // MARK: Generators

    /// Output equals the log-encoded input. Useful for tests and for inspecting the encoding.
    public static func identity(size: Int = 17, encoding: LogEncoding = LogEncoding()) -> LUT3D {
        var values = [Float](repeating: 0, count: size * size * size * 3)
        let denominator = Float(size - 1)
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let i = (((b * size) + g) * size + r) * 3
                    values[i] = Float(r) / denominator
                    values[i + 1] = Float(g) / denominator
                    values[i + 2] = Float(b) / denominator
                }
            }
        }
        return try! LUT3D(size: size, encoding: encoding, values: values)
    }

    /// A placeholder "print" until the bake tool produces real stock LUTs:
    /// a generic filmic tone curve followed by the sRGB transfer function.
    /// It exists so the M0 spike writes a viewable image, not as a look.
    public static func neutralPrint(size: Int = 33, encoding: LogEncoding = LogEncoding()) -> LUT3D {
        var values = [Float](repeating: 0, count: size * size * size * 3)
        let denominator = Float(size - 1)
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let i = (((b * size) + g) * size + r) * 3
                    let linear = SIMD3<Float>(
                        encoding.decode(Float(r) / denominator),
                        encoding.decode(Float(g) / denominator),
                        encoding.decode(Float(b) / denominator))
                    let toned = filmicPlaceholder(linear)
                    values[i] = srgbEncode(toned.x)
                    values[i + 1] = srgbEncode(toned.y)
                    values[i + 2] = srgbEncode(toned.z)
                }
            }
        }
        return try! LUT3D(size: size, encoding: encoding, values: values)
    }

    /// Narkowicz's ACES fit. A stand-in curve, replaced by the stock model in M1.
    static func filmicPlaceholder(_ x: SIMD3<Float>) -> SIMD3<Float> {
        let a: Float = 2.51, b: Float = 0.03, c: Float = 2.43, d: Float = 0.59, e: Float = 0.14
        let y = (x * (a * x + b)) / (x * (c * x + d) + e)
        return y.clamped(lowerBound: SIMD3<Float>(repeating: 0), upperBound: SIMD3<Float>(repeating: 1))
    }

    static func srgbEncode(_ c: Float) -> Float {
        c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055
    }

    // MARK: .cube

    public static func parseCube(_ text: String, encoding: LogEncoding = LogEncoding()) throws -> LUT3D {
        var text = text
        return try text.withUTF8 { try parseCubeBytes($0, encoding: encoding) }
    }

    // Numeric rows dominate a .cube. Read their three fields directly, retaining Float's rounding,
    // exponent and signed-zero semantics. Headers, unusual whitespace and errors use the full parser.
    private static func cubeRow(_ row: Slice<UnsafeBufferPointer<UInt8>>) -> SIMD3<Float>? {
        var i = row.startIndex
        @inline(__always) func skipSpace() {
            while i < row.endIndex, row[i] == UInt8(ascii: " ") || row[i] == UInt8(ascii: "\t") { i += 1 }
        }
        @inline(__always) func number() -> Float? {
            skipSpace()
            let start = i
            // Any other control byte (including NUL) must go through the full parser.
            while i < row.endIndex, row[i] > UInt8(ascii: " ") { i += 1 }
            guard start != i else { return nil }
            return Float(String(decoding: row[start..<i], as: UTF8.self))
        }
        guard let r = number(), let g = number(), let b = number() else { return nil }
        skipSpace()
        return i == row.endIndex ? SIMD3(r, g, b) : nil
    }

    private static func parseCubeBytes(_ bytes: UnsafeBufferPointer<UInt8>, encoding: LogEncoding) throws -> LUT3D {
        var size = 0
        var values: [Float] = []
        var minimum: SIMD3<Float>?
        var maximum: SIMD3<Float>?
        var hasInputRange = false
        var domainLine = 0
        var start = 0, lineNumber = 0
        while start < bytes.count {
            let end = bytes[start...].firstIndex(of: UInt8(ascii: "\n")) ?? bytes.count
            let crlf = end < bytes.count && end > start && bytes[end - 1] == UInt8(ascii: "\r")
            let row = bytes[start..<(crlf ? end - 1 : end)]
            start = end + 1
            lineNumber += 1
            if let rgb = cubeRow(row) {
                values.append(rgb.x); values.append(rgb.y); values.append(rgb.z)
                continue
            }
            let line = String(decoding: row, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }
            switch first {
            case "TITLE":
                continue
            case "DOMAIN_MIN", "DOMAIN_MAX":
                guard !hasInputRange, parts.count == 4, let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]),
                      r.isFinite, g.isFinite, b.isFinite,
                      first == "DOMAIN_MIN" ? minimum == nil : maximum == nil else {
                    throw LUTError.malformedCube(line: lineNumber, text: line)
                }
                if first == "DOMAIN_MIN" { minimum = SIMD3(r, g, b) }
                else { maximum = SIMD3(r, g, b) }
                domainLine = lineNumber
            case "LUT_3D_INPUT_RANGE":
                guard minimum == nil, maximum == nil, parts.count == 3,
                      let lower = Float(parts[1]), let upper = Float(parts[2]), lower.isFinite, upper.isFinite else {
                    throw LUTError.malformedCube(line: lineNumber, text: line)
                }
                minimum = SIMD3(repeating: lower)
                maximum = SIMD3(repeating: upper)
                hasInputRange = true
                domainLine = lineNumber
            case "LUT_3D_SIZE":
                guard size == 0, parts.count == 2, let n = Int(parts[1]) else {
                    throw LUTError.malformedCube(line: lineNumber, text: line)
                }
                // Bounds before the arithmetic below: a hostile header such as 2147483647
                // overflows n*n*n*3, an uncatchable trap no caller can survive.
                guard (2...128).contains(n) else { throw LUTError.badSize(n) }
                size = n
                values.reserveCapacity(n * n * n * 3)
            case "LUT_1D_SIZE":
                throw LUTError.malformedCube(line: lineNumber, text: "1D LUTs are not supported")
            default:
                guard parts.count == 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) else {
                    throw LUTError.malformedCube(line: lineNumber, text: line)
                }
                values.append(r); values.append(g); values.append(b)
            }
        }
        var lut = try LUT3D(size: size, encoding: encoding, values: values)
        lut.domainMin = minimum ?? .zero
        lut.domainMax = maximum ?? SIMD3(repeating: 1)
        guard Self.isValidDomain(min: lut.domainMin, max: lut.domainMax) else {
            throw LUTError.malformedCube(line: domainLine, text: "DOMAIN_MAX must exceed DOMAIN_MIN on each channel")
        }
        return lut
    }

    public func cubeText(title: String) -> String {
        var out = "TITLE \"\(title)\"\n"
        if domainMin != .zero || domainMax != SIMD3(repeating: 1) {
            out += "DOMAIN_MIN \(domainMin.x) \(domainMin.y) \(domainMin.z)\n"
            out += "DOMAIN_MAX \(domainMax.x) \(domainMax.y) \(domainMax.z)\n"
        }
        out += "LUT_3D_SIZE \(size)\n"
        out.reserveCapacity(size * size * size * 30)
        for i in stride(from: 0, to: values.count, by: 3) {
            out += String(format: "%.6f %.6f %.6f\n", values[i], values[i + 1], values[i + 2])
        }
        return out
    }

    // MARK: .lut3d

    /// The binary file `argent-bake` writes beside each `.cube`, bake contract 2.
    ///
    /// Little-endian throughout: eight ASCII bytes `ARGLUT3D`, a uint32 version (1), a
    /// uint32 size (2 to 128), then size cubed times three float32 values in `.cube` order,
    /// red fastest, R G B per node. Version 2 appends six Float32 values (RGB minima and
    /// then RGB maxima) for non-unit domains. Parsing is a copy, where a 65 cubed `.cube` costs a few hundred milliseconds
    /// of text scanning.
    public static let binaryMagic = Data("ARGLUT3D".utf8)
    public static let binaryVersion: UInt32 = 1
    private static let domainBinaryVersion: UInt32 = 2
    private static let binaryHeaderLength = 16

    public static func parseBinary(_ data: Data, encoding: LogEncoding = LogEncoding()) throws -> LUT3D {
        guard data.count >= binaryHeaderLength, data.prefix(binaryMagic.count) == binaryMagic else {
            throw LUTError.badBinaryMagic
        }
        let version = readLittleEndianUInt32(data, at: 8)
        let hasDomain = version == domainBinaryVersion
        guard version == binaryVersion || hasDomain else { throw LUTError.unsupportedBinaryVersion(version) }
        let size = Int(readLittleEndianUInt32(data, at: 12))
        guard (2...128).contains(size) else { throw LUTError.badSize(size) }
        let count = size * size * size * 3
        let payloadEnd = binaryHeaderLength + count * MemoryLayout<Float>.size
        let expected = payloadEnd + (hasDomain ? 6 * MemoryLayout<Float>.size : 0)
        guard data.count == expected else { throw LUTError.wrongBinaryLength(expected: expected, found: data.count) }

        let values = [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
            data.withUnsafeBytes { bytes in
                let payload = UnsafeRawBufferPointer(rebasing: bytes[binaryHeaderLength..<payloadEnd])
                if hostIsLittleEndian {
                    UnsafeMutableRawBufferPointer(buffer).copyMemory(from: payload)
                } else {
                    for i in 0..<count {
                        let bits = payload.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                        buffer[i] = Float(bitPattern: UInt32(littleEndian: bits))
                    }
                }
            }
            initialized = count
        }
        var lut = try LUT3D(size: size, encoding: encoding, values: values)
        if hasDomain {
            func component(_ index: Int) -> Float {
                Float(bitPattern: readLittleEndianUInt32(data, at: payloadEnd + index * MemoryLayout<Float>.size))
            }
            lut.domainMin = SIMD3(component(0), component(1), component(2))
            lut.domainMax = SIMD3(component(3), component(4), component(5))
            guard isValidDomain(min: lut.domainMin, max: lut.domainMax) else { throw LUTError.invalidDomain }
        }
        return lut
    }

    /// Reads a `.lut3d` file directly from an open file descriptor into the final `[Float]` storage,
    /// optionally computing its SHA-256 digest in the same pass without allocating an intermediate `Data` buffer.
    static func parseBinary(fd: Int32, fileSize: Int, encoding: LogEncoding = LogEncoding(),
                            computeDigest: Bool) throws -> (lut: LUT3D, digest: SHA256.Digest?) {
        // The bytes read so far, header, payload and trailer together: a file that ends early reports how far it reached.
        var consumed = 0
        @inline(__always)
        func readExact(_ dst: UnsafeMutableRawPointer, count: Int) throws {
            var total = 0
            while total < count {
                let n = Darwin.read(fd, dst.advanced(by: total), count - total)
                if n > 0 {
                    total &+= n
                    consumed &+= n
                } else if n == 0 {
                    throw LUTError.wrongBinaryLength(expected: fileSize, found: consumed)
                } else if errno == EINTR {
                    continue
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        guard fileSize >= binaryHeaderLength else { throw LUTError.badBinaryMagic }
        var header = [UInt8](repeating: 0, count: binaryHeaderLength)
        try header.withUnsafeMutableBytes { try readExact($0.baseAddress!, count: binaryHeaderLength) }
        guard header[0] == 0x41, header[1] == 0x52, header[2] == 0x47, header[3] == 0x4C,
              header[4] == 0x55, header[5] == 0x54, header[6] == 0x33, header[7] == 0x44 else {
            throw LUTError.badBinaryMagic
        }
        let version = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)) }
        let hasDomain = version == domainBinaryVersion
        guard version == binaryVersion || hasDomain else { throw LUTError.unsupportedBinaryVersion(version) }
        let size = Int(header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self)) })
        guard (2...128).contains(size) else { throw LUTError.badSize(size) }
        let count = size * size * size * 3
        let payloadBytes = count * MemoryLayout<Float>.size
        let trailerBytes = hasDomain ? 6 * MemoryLayout<Float>.size : 0
        let expected = binaryHeaderLength + payloadBytes + trailerBytes
        guard fileSize == expected else { throw LUTError.wrongBinaryLength(expected: expected, found: fileSize) }

        var digest: SHA256.Digest?
        var trailer = [UInt8](repeating: 0, count: trailerBytes)
        let values = try [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
            let rawDst = UnsafeMutableRawPointer(buffer.baseAddress!)
            try readExact(rawDst, count: payloadBytes)
            if trailerBytes > 0 {
                try trailer.withUnsafeMutableBytes { try readExact($0.baseAddress!, count: trailerBytes) }
            }
            if computeDigest {
                var hasher = SHA256()
                header.withUnsafeBytes { hasher.update(bufferPointer: $0) }
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: rawDst, count: payloadBytes))
                if trailerBytes > 0 {
                    trailer.withUnsafeBytes { hasher.update(bufferPointer: $0) }
                }
                digest = hasher.finalize()
            }
            if !hostIsLittleEndian {
                let u32 = rawDst.assumingMemoryBound(to: UInt32.self)
                for i in 0..<count {
                    u32[i] = UInt32(littleEndian: u32[i])
                }
            }
            initialized = count
        }
        var lut = try LUT3D(size: size, encoding: encoding, values: values)
        if hasDomain {
            func component(_ index: Int) -> Float {
                trailer.withUnsafeBytes {
                    Float(bitPattern: UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)))
                }
            }
            lut.domainMin = SIMD3(component(0), component(1), component(2))
            lut.domainMax = SIMD3(component(3), component(4), component(5))
            guard isValidDomain(min: lut.domainMin, max: lut.domainMax) else { throw LUTError.invalidDomain }
        }
        return (lut, digest)
    }

    /// The table in the `.lut3d` layout, the same bytes `argent-bake` writes.
    public func binaryData() -> Data {
        let hasDomain = domainMin != .zero || domainMax != SIMD3(repeating: 1)
        var out = Data(capacity: Self.binaryHeaderLength + (values.count + (hasDomain ? 6 : 0)) * MemoryLayout<Float>.size)
        out.append(Self.binaryMagic)
        out.append(littleEndianBytes(hasDomain ? Self.domainBinaryVersion : Self.binaryVersion))
        out.append(littleEndianBytes(UInt32(size)))
        if hostIsLittleEndian {
            values.withUnsafeBytes { out.append(contentsOf: $0) }
        } else {
            for value in values { out.append(littleEndianBytes(value.bitPattern)) }
        }
        if hasDomain {
            for domain in [domainMin, domainMax] {
                for channel in domain.indices { out.append(littleEndianBytes(domain[channel].bitPattern)) }
            }
        }
        return out
    }

    private static func readLittleEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    private func littleEndianBytes(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    // MARK: Metal

    /// One idle scratch buffer, the largest a texture upload has left, lent to the next upload it is large enough for.
    final class TextureScratchPool: @unchecked Sendable {
        static let shared = TextureScratchPool()
        private let lock = NSLock()
        private var ptr: UnsafeMutablePointer<Float16>?
        private var capacity = 0

        func borrow(count: Int) -> (ptr: UnsafeMutablePointer<Float16>, capacity: Int, pooled: Bool) {
            lock.lock()
            if let existing = ptr, capacity >= count {
                let cap = capacity
                ptr = nil
                capacity = 0
                lock.unlock()
                return (existing, cap, true)
            }
            lock.unlock()
            return (UnsafeMutablePointer<Float16>.allocate(capacity: count), count, count <= 65 * 65 * 65 * 4)
        }

        func release(_ buf: UnsafeMutablePointer<Float16>, capacity cap: Int, pooled: Bool) {
            guard pooled else { buf.deallocate(); return }
            lock.lock()
            // The larger of the two is kept, so a smaller table's buffer does not leave every larger upload to allocate its own.
            if ptr == nil || capacity < cap {
                let replaced = ptr
                ptr = buf
                capacity = cap
                lock.unlock()
                replaced?.deallocate()
            } else {
                lock.unlock()
                buf.deallocate()
            }
        }
    }

    public func makeTexture(device: MTLDevice) throws -> MTLTexture {
        // `values` is mutable for callers building tables, so enforce the storage contract
        // again at the GPU boundary rather than relying only on the initializer.
        let count = size * size * size
        guard values.count == count * 3 else {
            throw LUTError.wrongEntryCount(expected: count, found: values.count / 3)
        }
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rgba16Float
        descriptor.width = size
        descriptor.height = size
        descriptor.depth = size
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            try Self.validateValues(values)
            throw GPUError.textureAllocation
        }

        let borrowed = TextureScratchPool.shared.borrow(count: count * 4)
        defer { TextureScratchPool.shared.release(borrowed.ptr, capacity: borrowed.capacity, pooled: borrowed.pooled) }
        // Slabs of whole B planes are checked and converted side by side, then copied in at once: copies into one
        // texture take turns, so the threads would only wait for each other. A value the half-float storage cannot
        // hold fails the texture as `validateValues` does.
        let slabs = count >= 32 * 32 * 32 ? min(size, 8) : 1
        let pixels = UncheckedPointer(pointer: borrowed.ptr)
        var worst = [UInt32](repeating: 0, count: slabs)
        values.withUnsafeBufferPointer { srcBuf in
            worst.withUnsafeMutableBufferPointer { worstBuf in
                guard let base = srcBuf.baseAddress else { return }
                let source = UncheckedPointer(pointer: UnsafeMutablePointer(mutating: base))
                let worstSlab = UncheckedPointer(pointer: worstBuf.baseAddress!)
                let plane = size * size
                DispatchQueue.concurrentPerform(iterations: slabs) { slab in
                    let z0 = slab * size / slabs, z1 = (slab + 1) * size / slabs
                    let src = UnsafeRawPointer(source.pointer), dst = pixels.pointer
                    let mask = SIMD4<UInt32>(repeating: 0x7FFF_FFFF)
                    var magnitude = SIMD4<UInt32>.zero
                    var i = z0 * plane
                    let end = z1 * plane
                    // Four texels at a time: twelve floats in, four half-float RGBA texels out.
                    while i &+ 4 <= end {
                        let a = src.loadUnaligned(fromByteOffset: 12 &* i, as: SIMD4<Float>.self)
                        let b = src.loadUnaligned(fromByteOffset: 12 &* i &+ 16, as: SIMD4<Float>.self)
                        let c = src.loadUnaligned(fromByteOffset: 12 &* i &+ 32, as: SIMD4<Float>.self)
                        let bits = (unsafeBitCast(a, to: SIMD4<UInt32>.self), unsafeBitCast(b, to: SIMD4<UInt32>.self),
                                    unsafeBitCast(c, to: SIMD4<UInt32>.self))
                        magnitude = pointwiseMax(magnitude, pointwiseMax(bits.0 & mask, pointwiseMax(bits.1 & mask, bits.2 & mask)))
                        let out = UnsafeMutableRawPointer(dst + 4 &* i)
                        // `simd_half` rounds each lane as `Float16(_:)` does, in one vector conversion.
                        out.storeBytes(of: simd_half(SIMD4(a.x, a.y, a.z, 1)), toByteOffset: 0, as: SIMD4<Float16>.self)
                        out.storeBytes(of: simd_half(SIMD4(a.w, b.x, b.y, 1)), toByteOffset: 8, as: SIMD4<Float16>.self)
                        out.storeBytes(of: simd_half(SIMD4(b.z, b.w, c.x, 1)), toByteOffset: 16, as: SIMD4<Float16>.self)
                        out.storeBytes(of: simd_half(SIMD4(c.y, c.z, c.w, 1)), toByteOffset: 24, as: SIMD4<Float16>.self)
                        i &+= 4
                    }
                    var tail = magnitude.max()
                    let values = source.pointer
                    while i < end {
                        for k in 0..<3 {
                            tail = max(tail, values[3 &* i &+ k].bitPattern & 0x7FFF_FFFF)
                            dst[4 &* i &+ k] = Float16(values[3 &* i &+ k])
                        }
                        dst[4 &* i &+ 3] = 1
                        i &+= 1
                    }
                    worstSlab.pointer[slab] = tail
                }
            }
        }
        if worst.contains(where: { $0 >= 0x477F_F000 }) { try Self.validateValues(values) }
        texture.replace(region: MTLRegionMake3D(0, 0, 0, size, size, size), mipmapLevel: 0, slice: 0,
                        withBytes: borrowed.ptr, bytesPerRow: size * 8, bytesPerImage: size * size * 8)
        return texture
    }

    private struct UncheckedPointer<T>: @unchecked Sendable { let pointer: UnsafeMutablePointer<T> }

    private static func validateValues(_ values: [Float]) throws {
        // Finite in Float16 iff |x| < 65520.0 (round-to-nearest-even boundary to Float16 infinity).
        // For IEEE-754 Float32, (bits & 0x7FFF_FFFF) < 0x477F_F000 rejects NaN, Inf, and |x| >= 65520.
        let count = values.count
        let invalid = values.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt32.self) else { return false }
            let mask = SIMD8<UInt32>(repeating: 0x7FFF_FFFF)
            var m0 = SIMD8<UInt32>.zero
            var m1 = SIMD8<UInt32>.zero
            let vecEnd = count & ~15
            var i = 0
            while i < vecEnd {
                let p0 = UnsafeRawPointer(base.advanced(by: i)).loadUnaligned(as: SIMD8<UInt32>.self)
                let p1 = UnsafeRawPointer(base.advanced(by: i &+ 8)).loadUnaligned(as: SIMD8<UInt32>.self)
                m0 = pointwiseMax(m0, p0 & mask)
                m1 = pointwiseMax(m1, p1 & mask)
                i &+= 16
            }
            var worst = pointwiseMax(m0, m1).max()
            while i < count {
                let mag = base[i] & 0x7FFF_FFFF
                if mag > worst { worst = mag }
                i &+= 1
            }
            return worst >= 0x477F_F000
        }
        if invalid {
            if let index = values.firstIndex(where: { !$0.isFinite || !Float16($0).isFinite }) {
                throw LUTError.invalidValue(index: index, value: values[index])
            }
        }
    }

    // MARK: CPU reference

    private static func isValidDomain(min: SIMD3<Float>, max: SIMD3<Float>) -> Bool {
        let span = max - min
        return span.indices.allSatisfy { span[$0].isFinite && span[$0] > 0 }
    }

    // Decode each coordinate once. A reciprocal multiply moves some nodes on the 97-point import grid.
    static func gridValues(size: Int, decoding: LogEncoding? = nil,
                           transform: @Sendable (SIMD3<Float>) -> SIMD3<Float>) throws -> [Float] {
        let axis = (0..<size).map { index in
            let value = Float(index) / Float(size - 1)
            return decoding?.decode(value) ?? value
        }
        return try gridValues(axis: axis, transform: transform)
    }

    /// Transform a regular grid, or use the exact source nodes when it is a subgrid.
    /// Each worker writes disjoint blue planes. Check cancellation between bounded
    /// batches on the calling task, since the dispatch workers need not inherit it.
    static func gridValues(axis: [Float], matching source: LUT3D? = nil,
                           transform: @Sendable (SIMD3<Float>) -> SIMD3<Float>) throws -> [Float] {
        let size = axis.count
        guard (2...128).contains(size) else { throw LUTError.badSize(size) }
        let plane = size * size * 3
        let side = source?.size ?? size
        precondition((side - 1).isMultiple(of: size - 1), "Each requested node must coincide with a source node")
        let sourceStep = (side - 1) / (size - 1) * 3
        if let source, source.values.count != side * side * side * 3 {
            throw LUTError.wrongEntryCount(expected: side * side * side, found: source.values.count / 3)
        }
        // One batch for a 17-point draft. A 65- or 97-point save also avoids
        // a final single plane with the latency of a whole batch.
        let batchSize = 17
        return try [Float](unsafeUninitializedCapacity: size * plane) { buffer, initialized in
            let output = UncheckedPointer(pointer: buffer.baseAddress!)
            for start in stride(from: 0, to: size, by: batchSize) {
                try Task.checkCancellation()
                let count = min(batchSize, size - start)
                let workers = size >= batchSize ? count : 1
                DispatchQueue.concurrentPerform(iterations: workers) { worker in
                    let first = start + worker * count / workers
                    let end = start + (worker + 1) * count / workers
                    var i = first * plane
                    for b in first..<end {
                        for g in axis.indices {
                            var j = (b * side + g) * side * sourceStep
                            for r in axis {
                                let input: SIMD3<Float>
                                if let source {
                                    input = SIMD3(source.values[j], source.values[j + 1], source.values[j + 2])
                                    j += sourceStep
                                } else {
                                    input = SIMD3(r, axis[g], axis[b])
                                }
                                let rgb = transform(input)
                                output.pointer[i] = rgb.x
                                output.pointer[i + 1] = rgb.y
                                output.pointer[i + 2] = rgb.z
                                i += 3
                            }
                        }
                    }
                }
                initialized += count * plane
            }
        }
    }

    /// Zero-ARC raw-pointer view for tight CPU sampling loops (and contention-free parallel reads). Valid only inside the
    /// `withSampler` call that made it, as the buffer pointer of `withUnsafeBufferPointer` is: it must not be returned,
    /// stored or captured past it. (A nonescapable type would say so to the compiler, but needs its experimental
    /// lifetime feature; holding the storage would cost each sampling pass a retain.)
    package struct Sampler: @unchecked Sendable {
        @usableFromInline let ptr: UnsafePointer<Float>
        @usableFromInline let domainMin: SIMD3<Float>
        @usableFromInline let domainMax: SIMD3<Float>
        @usableFromInline let domainSpan: SIMD3<Float>
        @usableFromInline let isUnitDomain: Bool
        @usableFromInline let maxIndexFloat: Float
        @usableFromInline let last: Int32
        @usableFromInline let strideY: Int
        @usableFromInline let strideZ: Int

        @inline(__always)
        @usableFromInline init(ptr: UnsafePointer<Float>, domainMin: SIMD3<Float>, domainMax: SIMD3<Float>,
                               domainSpan: SIMD3<Float>, isUnitDomain: Bool, maxIndexFloat: Float,
                               last: Int32, strideY: Int, strideZ: Int) {
            self.ptr = ptr
            self.domainMin = domainMin
            self.domainMax = domainMax
            self.domainSpan = domainSpan
            self.isUnitDomain = isUnitDomain
            self.maxIndexFloat = maxIndexFloat
            self.last = last
            self.strideY = strideY
            self.strideZ = strideZ
        }

        @inline(__always)
        package func sample(encoded: SIMD3<Float>) -> SIMD3<Float> {
            let input = LUT3D.clamp(encoded, domainMin, domainMax)
            let p = isUnitDomain ? (input * maxIndexFloat) : (((input - domainMin) / domainSpan) * maxIndexFloat)
            return LUT3D.tetrahedral(ptr, at: p, last: last, strideY: strideY, strideZ: strideZ, halfNodes: false)
        }

        // Imported cubes interpolate red, then green, then blue. Keep this ordering and
        // arithmetic separate from the tetrahedral sampling of a baked stock.
        @inline(__always)
        func sampleTrilinear(encoded: SIMD3<Float>) -> SIMD3<Float> {
            let input = LUT3D.clamp(encoded, domainMin, domainMax)
            let p = isUnitDomain ? (input * maxIndexFloat) : (((input - domainMin) / domainSpan) * maxIndexFloat)
            let cell = simd_clamp(simd_int(p), SIMD3<Int32>.zero, SIMD3<Int32>(repeating: last))
            let f = p - simd_float(cell)
            let base = (Int(cell.z) &* strideZ) &+ (Int(cell.y) &* strideY) &+ (Int(cell.x) &* 3)
            @inline(__always) func load(_ o: Int) -> SIMD3<Float> { SIMD3<Float>(ptr[o], ptr[o &+ 1], ptr[o &+ 2]) }
            @inline(__always) func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> { (1 - t) * a + t * b }
            let low0 = mix(load(base), load(base &+ 3), f.x)
            let low1 = mix(load(base &+ strideY), load(base &+ strideY &+ 3), f.x)
            let high0 = mix(load(base &+ strideZ), load(base &+ strideZ &+ 3), f.x)
            let high1 = mix(load(base &+ strideZ &+ strideY), load(base &+ strideZ &+ strideY &+ 3), f.x)
            return mix(mix(low0, low1, f.y), mix(high0, high1, f.y), f.z)
        }

        /// Silver negatives sample the body diagonal and silver prints the red axis.
        /// On either line the other two tetrahedron weights vanish. Round just the two
        /// participating texels and the interpolated result as Metal does.
        @inline(__always)
        func storedMonochrome(_ value: Float, diagonal: Bool) -> SIMD3<Float> {
            let x = min(1, max(0, value))
            guard isUnitDomain else {
                return storedSample(diagonal ? SIMD3(repeating: x) : SIMD3(x, 0, 0))
            }
            let position = x * maxIndexFloat
            let index = min(Int(position), Int(last))
            let stride = diagonal ? 3 &+ strideY &+ strideZ : 3
            let f = position - Float(index)
            @inline(__always) func node(_ i: Int) -> SIMD3<Float> {
                let o = i &* stride
                return LUT3D.half(SIMD3(ptr[o], ptr[o &+ 1], ptr[o &+ 2]))
            }
            return LUT3D.half((1 - f) * node(index) + f * node(index &+ 1))
        }

        @inline(__always)
        package func storedSample(_ address: SIMD3<Float>) -> SIMD3<Float> {
            let input = LUT3D.clamp(address, domainMin, domainMax)
            let p = isUnitDomain ? (input * maxIndexFloat) : (((input - domainMin) / domainSpan) * maxIndexFloat)
            let r = LUT3D.tetrahedral(ptr, at: p, last: last, strideY: strideY, strideZ: strideZ, halfNodes: true)
            return LUT3D.half(r)
        }
    }

    @inline(__always)
    package func withSampler<R>(_ body: (Sampler) throws -> R) rethrows -> R {
        // Initialization already checked the full product. Only the mutable buffer
        // can change length between reads.
        precondition(values.count == strideZ &* size)
        return try values.withUnsafeBufferPointer { buf in
            let sampler = Sampler(
                ptr: buf.baseAddress!,
                domainMin: domainMin,
                domainMax: domainMax,
                domainSpan: domainSpan,
                isUnitDomain: isUnitDomain,
                maxIndexFloat: maxIndexFloat,
                last: Int32(truncatingIfNeeded: maxIndexInt),
                strideY: strideY,
                strideZ: strideZ
            )
            return try body(sampler)
        }
    }

    /// `v.clamped(lowerBound: lower, upperBound: upper)`, the same value bit for bit, without the calls the
    /// standard library's clamp makes. For bounds that are not signalling NaNs, as no arithmetic makes, and a lane
    /// of `v` that is not NaN, its `maximum(lower, v)` is `lower > v ? lower : v` and its `minimum(upper, _)` the
    /// same with `<`, ties keeping the value, so `-0` stays `-0`; a NaN lane is left to the standard library.
    @inlinable
    @inline(__always)
    static func clamp(_ v: SIMD3<Float>, _ lower: SIMD3<Float>, _ upper: SIMD3<Float>) -> SIMD3<Float> {
        if _slowPath(any(v .!= v)) { return v.clamped(lowerBound: lower, upperBound: upper) }
        let above = v.replacing(with: lower, where: lower .> v)
        return above.replacing(with: upper, where: upper .< above)
    }

    /// The tetrahedral read at `p`, in nodes, of the table at `ptr` with `last + 2` nodes a side: the cube of the
    /// node at or below `p` (truncated, then clamped to the table) split into six tetrahedra by the order of `p`'s
    /// fractions. Select each weight with the same strict comparisons as the six-case reference,
    /// including the sign of a zero on a tied axis. The position is a clamped
    /// address, never NaN, so truncating it in one vector conversion is `Int(_:)` lane by lane. With `halfNodes`,
    /// each node is first rounded to Float16 as the Metal texture stores it.
    @inlinable
    @inline(__always)
    static func tetrahedral(_ ptr: UnsafePointer<Float>, at p: SIMD3<Float>, last: Int32, strideY: Int, strideZ: Int,
                            halfNodes: Bool) -> SIMD3<Float> {
        let cell = simd_clamp(simd_int(p), SIMD3<Int32>(repeating: 0), SIMD3<Int32>(repeating: last))
        let f = p - simd_float(cell)
        let base = (Int(cell.z) &* strideZ) &+ (Int(cell.y) &* strideY) &+ (Int(cell.x) &* 3)
        let xy = f.x > f.y, yz = f.y > f.z, xz = f.x > f.z
        let zy = f.z > f.y, zx = f.z > f.x
        // From the near corner advance the largest fraction. From the far corner
        // step back along the smallest. Both indices can be computed independently.
        let first = xy ? (xz ? 3 : strideZ) : (zy ? strideZ : strideY)
        let lastStep = xy ? (yz ? strideZ : strideY) : (zx ? 3 : strideZ)
        let o1 = base &+ first
        let o2 = (base &+ 3 &+ strideY &+ strideZ) &- lastStep
        let hi = xy ? f.x : f.y, lo = xy ? f.y : f.x
        let zFirst = xy ? !xz : zy
        let zLast = xy ? yz : !zx
        let v0 = zFirst ? f.z : hi
        let v1 = zFirst ? hi : (zLast ? lo : f.z)
        let v2 = zLast ? f.z : lo
        // Each node's three values in the first three lanes of one load; the far corner, which may end the table,
        // is loaded from the value before it. The fourth lane is carried along and dropped.
        let raw = UnsafeRawPointer(ptr)
        @inline(__always) func rounded(_ v: SIMD4<Float>) -> SIMD4<Float> { halfNodes ? LUT3D.half(v) : v }
        @inline(__always) func node(_ o: Int) -> SIMD4<Float> {
            rounded(raw.loadUnaligned(fromByteOffset: o &* 4, as: SIMD4<Float>.self))
        }
        let far = rounded(raw.loadUnaligned(fromByteOffset: (base &+ 2 &+ strideY &+ strideZ) &* 4, as: SIMD4<Float>.self))
        let c111 = SIMD4<Float>(far.y, far.z, far.w, 0)
        let r = (1 - v0) * node(base) + (v0 - v1) * node(o1) + (v1 - v2) * node(o2) + v2 * c111
        return SIMD3<Float>(r.x, r.y, r.z)
    }

    /// `v` rounded to Float16 and back, lane by lane, as `Float(Float16(_:))` rounds each value, in two vector
    /// conversions.
    @inlinable
    @inline(__always)
    static func half(_ v: SIMD4<Float>) -> SIMD4<Float> { simd_float(simd_half(v)) }

    /// `v` rounded to Float16 and back, as a color attachment stores it.
    @inlinable
    @inline(__always)
    static func half(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let r = half(SIMD4<Float>(v, 0))
        return SIMD3<Float>(r.x, r.y, r.z)
    }

    /// Tetrahedral sample on the CPU, the reference the GPU tests compare against.
    @inlinable
    @inline(__always)
    public func sample(encoded: SIMD3<Float>) -> SIMD3<Float> {
        let input = Self.clamp(encoded, domainMin, domainMax)
        let p = isUnitDomain ? (input * maxIndexFloat) : (((input - domainMin) / domainSpan) * maxIndexFloat)
        // The read is unchecked and `values` can be changed, so it must still hold every node `size` gives.
        precondition(values.count >= strideZ &* size, "a LUT's values hold every node")
        return values.withUnsafeBufferPointer { buf in
            Self.tetrahedral(buf.baseAddress!, at: p, last: Int32(truncatingIfNeeded: maxIndexInt), strideY: strideY,
                             strideZ: strideZ, halfNodes: false)
        }
    }

    func sampleTrilinear(encoded: SIMD3<Float>) -> SIMD3<Float> {
        withSampler { $0.sampleTrilinear(encoded: encoded) }
    }

    /// Includes the node quantization of a Metal LUT texture and the final color attachment store.
    @inlinable
    @inline(__always)
    func storedSample(_ address: SIMD3<Float>) -> SIMD3<Float> {
        let input = Self.clamp(address, domainMin, domainMax)
        let p = isUnitDomain ? (input * maxIndexFloat) : (((input - domainMin) / domainSpan) * maxIndexFloat)
        precondition(values.count >= strideZ &* size, "a LUT's values hold every node")
        let r = values.withUnsafeBufferPointer { buf in
            Self.tetrahedral(buf.baseAddress!, at: p, last: Int32(truncatingIfNeeded: maxIndexInt), strideY: strideY,
                             strideZ: strideZ, halfNodes: true)
        }
        return LUT3D.half(r)
    }
}
