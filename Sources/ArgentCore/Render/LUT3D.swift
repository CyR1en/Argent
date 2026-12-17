import CryptoKit
import Darwin
import Foundation
import Metal
import simd

private let hostIsLittleEndian = UInt32(1).littleEndian == 1

/// Apple's highlight recovery extends clipped neutrals to about
/// +4.95 EV over 0.18 once the exposure anchor is applied, and a +4 top would clamp them.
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

public struct LUTParams: Sendable {
    public var logMin: Float
    public var logMax: Float
    public var midGray: Float
    public var lutSize: UInt32
    public var exposureStops: Float = 0
    var silverR: Float = 0
    var silverG: Float = 0
    var silverB: Float = 0
    var domainMin: SIMD4<Float> = .zero
    var domainMax = SIMD4<Float>(repeating: 1)
    var layer = LayerExposureParameters()
}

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

    package func scaledMatrix(gain: Float) -> simd_float3x3 {
        let rowScale = targetGain * (gain / denom)
        let c0 = (matrix.columns.0 / cameraGray.x) * rowScale
        let c1 = (matrix.columns.1 / cameraGray.y) * rowScale
        let c2 = (matrix.columns.2 / cameraGray.z) * rowScale
        return simd_float3x3(c0, c1, c2)
    }

    package func lumaScale(gain: Float) -> SIMD3<Float> {
        targetGain * (epsilon * gain / (denom * cameraGrayLuma))
    }

    @inline(__always)
    package func fastLinearRatioFromEB(e: SIMD3<Float>, eb: SIMD3<Float>) -> SIMD3<Float> {
        let hyp: SIMD3<Float>
        if _slowPath(any(abs(e) .> 1e18) || any(eb .> 1e18)) {
            hyp = SIMD3<Float>(hypot(e.x, eb.x), hypot(e.y, eb.y), hypot(e.z, eb.z))
        } else {
            hyp = (e * e + eb * eb).squareRoot()
        }
        let ex = max(SIMD3<Float>.zero, e + hyp)
        let clamped = max(ex, SIMD3<Float>(repeating: 1e-12))
        var scale: Float = 1
        if clamped.x > maxExp.x { scale = maxExp.x / clamped.x }
        if clamped.y > maxExp.y { scale = min(scale, maxExp.y / clamped.y) }
        if clamped.z > maxExp.z { scale = min(scale, maxExp.z / clamped.z) }
        return max(ex * scale, minExp) * (1.0 / 0.18)
    }

    @inline(__always)
    package func fastLinearRatio(compressed v: SIMD3<Float>, scaledMatrix: simd_float3x3, lumaScale: SIMD3<Float>) -> SIMD3<Float> {
        let e = scaledMatrix * v
        let eb = max(0, simd_dot(v, Rec2020.luma)) * lumaScale
        return fastLinearRatioFromEB(e: e, eb: eb)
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

public struct LUT3D: Sendable {
    private final class TableCache: @unchecked Sendable {
        private let lock = NSLock()
        private var half: [SIMD4<Float16>]?

        func halfTable(for lut: LUT3D) -> [SIMD4<Float16>] {
            lock.lock()
            if let existing = half {
                lock.unlock()
                return existing
            }
            lock.unlock()
            let built = lut.makeHalfTable()
            lock.lock()
            if let existing = half {
                lock.unlock()
                return existing
            }
            half = built
            lock.unlock()
            return built
        }
    }

    public let size: Int
    public let encoding: LogEncoding
    public var values: [Float] {
        didSet { tableCache = TableCache() }
    }
    private var tableCache = TableCache()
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

    static func filmicPlaceholder(_ x: SIMD3<Float>) -> SIMD3<Float> {
        let a: Float = 2.51, b: Float = 0.03, c: Float = 2.43, d: Float = 0.59, e: Float = 0.14
        let y = (x * (a * x + b)) / (x * (c * x + d) + e)
        return y.clamped(lowerBound: SIMD3<Float>(repeating: 0), upperBound: SIMD3<Float>(repeating: 1))
    }

    static func srgbEncode(_ c: Float) -> Float {
        c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055
    }

    public static func parseCube(_ text: String, encoding: LogEncoding = LogEncoding()) throws -> LUT3D {
        var text = text
        return try text.withUTF8 { try parseCubeBytes($0, encoding: encoding) }
    }

    private static func cubeRow(_ row: Slice<UnsafeBufferPointer<UInt8>>) -> SIMD3<Float>? {
        var i = row.startIndex
        @inline(__always) func skipSpace() {
            while i < row.endIndex, row[i] == UInt8(ascii: " ") || row[i] == UInt8(ascii: "\t") { i += 1 }
        }
        @inline(__always) func number() -> Float? {
            skipSpace()
            let start = i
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

    static func parseBinary(fd: Int32, fileSize: Int, encoding: LogEncoding = LogEncoding(),
                            computeDigest: Bool) throws -> (lut: LUT3D, digest: SHA256.Digest?) {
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

    private static func isValidDomain(min: SIMD3<Float>, max: SIMD3<Float>) -> Bool {
        let span = max - min
        return span.indices.allSatisfy { span[$0].isFinite && span[$0] > 0 }
    }

    static func gridValues(size: Int, decoding: LogEncoding? = nil,
                           transform: @Sendable (SIMD3<Float>) -> SIMD3<Float>) throws -> [Float] {
        let axis = (0..<size).map { index in
            let value = Float(index) / Float(size - 1)
            return decoding?.decode(value) ?? value
        }
        return try gridValues(axis: axis, transform: transform)
    }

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
        @usableFromInline package let isUnitDomain: Bool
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

        @inline(__always)
        package func sampleUnitFinite(_ address: SIMD3<Float>) -> SIMD3<Float> {
            let p = simd_clamp(address, .zero, .one) * maxIndexFloat
            let cell = simd_min(simd_int(p), SIMD3<Int32>(repeating: last))
            let f = p - simd_float(cell)
            let base = (Int(cell.z) &* strideZ) &+ (Int(cell.y) &* strideY) &+ (Int(cell.x) &* 3)
            let xy = f.x > f.y, yz = f.y > f.z, xz = f.x > f.z
            let first = xy ? (xz ? 3 : strideZ) : (yz ? strideY : strideZ)
            let lastStep = xy ? (yz ? strideZ : strideY) : (xz ? strideZ : 3)
            let o1 = base &+ first
            let o2 = (base &+ 3 &+ strideY &+ strideZ) &- lastStep
            let hi = max(f.x, f.y), lo = min(f.x, f.y)
            let v0 = max(hi, f.z)
            let v2 = min(lo, f.z)
            let v1 = max(lo, min(hi, f.z))
            let raw = UnsafeRawPointer(ptr)
            @inline(__always) func node(_ o: Int) -> SIMD4<Float> {
                raw.loadUnaligned(fromByteOffset: o &* 4, as: SIMD4<Float>.self)
            }
            let far = raw.loadUnaligned(fromByteOffset: (base &+ 2 &+ strideY &+ strideZ) &* 4, as: SIMD4<Float>.self)
            let c111 = SIMD4<Float>(far.y, far.z, far.w, 0)
            let w0 = 1 - v0, w1 = v0 - v1, w2 = v1 - v2
            let r = (w0 * node(base) + w1 * node(o1)) + (w2 * node(o2) + v2 * c111)
            return SIMD3<Float>(r.x, r.y, r.z)
        }

        @inline(__always)
        package func sampleWithJacobianUnitFinite(_ unitEncoded: SIMD3<Float>)
            -> (value: SIMD3<Float>, dx: SIMD3<Float>, dy: SIMD3<Float>, dz: SIMD3<Float>) {
            let p = simd_clamp(unitEncoded, .zero, .one) * maxIndexFloat
            let cell = simd_min(simd_int(p), SIMD3<Int32>(repeating: last))
            let f = p - simd_float(cell)
            let base = (Int(cell.z) &* strideZ) &+ (Int(cell.y) &* strideY) &+ (Int(cell.x) &* 3)
            let raw = UnsafeRawPointer(ptr)
            @inline(__always) func node(_ o: Int) -> SIMD4<Float> {
                raw.loadUnaligned(fromByteOffset: o &* 4, as: SIMD4<Float>.self)
            }
            let c000 = node(base)
            let far = raw.loadUnaligned(fromByteOffset: (base &+ 2 &+ strideY &+ strideZ) &* 4, as: SIMD4<Float>.self)
            let c111 = SIMD4<Float>(far.y, far.z, far.w, 0)
            let gx: SIMD4<Float>, gy: SIMD4<Float>, gz: SIMD4<Float>
            if f.x > f.y {
                if f.y > f.z {
                    let c1 = node(base &+ 3)
                    let c2 = node(base &+ 3 &+ strideY)
                    gx = c1 - c000; gy = c2 - c1; gz = c111 - c2
                } else if f.x > f.z {
                    let c1 = node(base &+ 3)
                    let c2 = node(base &+ 3 &+ strideZ)
                    gx = c1 - c000; gz = c2 - c1; gy = c111 - c2
                } else {
                    let c1 = node(base &+ strideZ)
                    let c2 = node(base &+ 3 &+ strideZ)
                    gz = c1 - c000; gx = c2 - c1; gy = c111 - c2
                }
            } else {
                if f.z > f.y {
                    let c1 = node(base &+ strideZ)
                    let c2 = node(base &+ strideY &+ strideZ)
                    gz = c1 - c000; gy = c2 - c1; gx = c111 - c2
                } else if f.z > f.x {
                    let c1 = node(base &+ strideY)
                    let c2 = node(base &+ strideY &+ strideZ)
                    gy = c1 - c000; gz = c2 - c1; gx = c111 - c2
                } else {
                    let c1 = node(base &+ strideY)
                    let c2 = node(base &+ 3 &+ strideY)
                    gy = c1 - c000; gx = c2 - c1; gz = c111 - c2
                }
            }
            let r = c000 + f.x * gx + f.y * gy + f.z * gz
            let sx = (unitEncoded.x > 0 && unitEncoded.x < 1) ? maxIndexFloat : 0
            let sy = (unitEncoded.y > 0 && unitEncoded.y < 1) ? maxIndexFloat : 0
            let sz = (unitEncoded.z > 0 && unitEncoded.z < 1) ? maxIndexFloat : 0
            return (
                SIMD3<Float>(r.x, r.y, r.z),
                SIMD3<Float>(gx.x, gx.y, gx.z) * sx,
                SIMD3<Float>(gy.x, gy.y, gy.z) * sy,
                SIMD3<Float>(gz.x, gz.y, gz.z) * sz
            )
        }

        @inline(__always)
        package func finiteDiffJacobianUnitFinite(at center: SIMD3<Float>, h: Float)
            -> (c0: SIMD3<Float>, c1: SIMD3<Float>, c2: SIMD3<Float>) {
            let vLast = SIMD3<Int32>(repeating: last)
            let pC = simd_clamp(center, .zero, .one) * maxIndexFloat
            let pP = simd_clamp(center + SIMD3<Float>(repeating: h), .zero, .one) * maxIndexFloat
            let pM = simd_clamp(center - SIMD3<Float>(repeating: h), .zero, .one) * maxIndexFloat
            let cC = simd_min(simd_int(pC), vLast)
            let cP = simd_min(simd_int(pP), vLast)
            let cM = simd_min(simd_int(pM), vLast)
            let fC = pC - simd_float(cC)
            let fP = pP - simd_float(cP)
            let fM = pM - simd_float(cM)
            let raw = UnsafeRawPointer(ptr)
            let sY = strideY, sZ = strideZ, sXYZ = 3 &+ sY &+ sZ
            let inv2H: Float = 0.5 / h

            @inline(__always) func node(_ o: Int) -> SIMD4<Float> {
                raw.loadUnaligned(fromByteOffset: o &* 4, as: SIMD4<Float>.self)
            }
            @inline(__always) func node111(_ base: Int) -> SIMD4<Float> {
                let far = raw.loadUnaligned(fromByteOffset: (base &+ 2 &+ sY &+ sZ) &* 4, as: SIMD4<Float>.self)
                return SIMD4<Float>(far.y, far.z, far.w, 0)
            }
            @inline(__always) func eval(_ base: Int, _ fx: Float, _ fy: Float, _ fz: Float) -> SIMD4<Float> {
                let xy = fx > fy, yz = fy > fz, xz = fx > fz
                let first = xy ? (xz ? 3 : sZ) : (yz ? sY : sZ)
                let lastStep = xy ? (yz ? sZ : sY) : (xz ? sZ : 3)
                let hi = max(fx, fy), lo = min(fx, fy)
                let v0 = max(hi, fz), v2 = min(lo, fz), v1 = max(lo, min(hi, fz))
                return ((1 - v0) * node(base) + (v0 - v1) * node(base &+ first))
                    + ((v1 - v2) * node(base &+ sXYZ &- lastStep) + v2 * node111(base))
            }

            let yzBase = (Int(cC.z) &* sZ) &+ (Int(cC.y) &* sY)
            let col0: SIMD4<Float>
            if cP.x == cM.x && (fP.x > fC.y) == (fM.x > fC.y) && (fP.x > fC.z) == (fM.x > fC.z) {
                let base = yzBase &+ Int(cP.x) &* 3
                let edge: SIMD4<Float>
                if fP.x > fC.y {
                    if fP.x > fC.z { edge = node(base &+ 3) - node(base) }
                    else { edge = node(base &+ 3 &+ sZ) - node(base &+ sZ) }
                } else {
                    if fC.z > fC.y || fC.z > fP.x { edge = node111(base) - node(base &+ sY &+ sZ) }
                    else { edge = node(base &+ 3 &+ sY) - node(base &+ sY) }
                }
                col0 = edge * ((fP.x - fM.x) * inv2H)
            } else {
                col0 = (eval(yzBase &+ Int(cP.x) &* 3, fP.x, fC.y, fC.z)
                      - eval(yzBase &+ Int(cM.x) &* 3, fM.x, fC.y, fC.z)) * inv2H
            }

            let xzBase = (Int(cC.z) &* sZ) &+ (Int(cC.x) &* 3)
            let col1: SIMD4<Float>
            if cP.y == cM.y && (fC.x > fP.y) == (fC.x > fM.y) && (fP.y > fC.z) == (fM.y > fC.z) {
                let base = xzBase &+ Int(cP.y) &* sY
                let edge: SIMD4<Float>
                if fC.x > fP.y {
                    if fP.y > fC.z { edge = node(base &+ 3 &+ sY) - node(base &+ 3) }
                    else { edge = node111(base) - node(base &+ 3 &+ sZ) }
                } else {
                    if fC.z > fP.y { edge = node(base &+ sY &+ sZ) - node(base &+ sZ) }
                    else { edge = node(base &+ sY) - node(base) }
                }
                col1 = edge * ((fP.y - fM.y) * inv2H)
            } else {
                col1 = (eval(xzBase &+ Int(cP.y) &* sY, fC.x, fP.y, fC.z)
                      - eval(xzBase &+ Int(cM.y) &* sY, fC.x, fM.y, fC.z)) * inv2H
            }

            let xyBase = (Int(cC.y) &* sY) &+ (Int(cC.x) &* 3)
            let col2: SIMD4<Float>
            if cP.z == cM.z && (fC.y > fP.z) == (fC.y > fM.z) && (fC.x > fP.z) == (fC.x > fM.z) {
                let base = xyBase &+ Int(cP.z) &* sZ
                let edge: SIMD4<Float>
                if fC.x > fC.y {
                    if fC.y > fP.z { edge = node111(base) - node(base &+ 3 &+ sY) }
                    else if fC.x > fP.z { edge = node(base &+ 3 &+ sZ) - node(base &+ 3) }
                    else { edge = node(base &+ sZ) - node(base) }
                } else {
                    if fP.z > fC.y { edge = node(base &+ sZ) - node(base) }
                    else if fP.z > fC.x { edge = node(base &+ sY &+ sZ) - node(base &+ sY) }
                    else { edge = node111(base) - node(base &+ 3 &+ sY) }
                }
                col2 = edge * ((fP.z - fM.z) * inv2H)
            } else {
                col2 = (eval(xyBase &+ Int(cP.z) &* sZ, fC.x, fC.y, fP.z)
                      - eval(xyBase &+ Int(cM.z) &* sZ, fC.x, fC.y, fM.z)) * inv2H
            }

            return (SIMD3(col0.x, col0.y, col0.z), SIMD3(col1.x, col1.y, col1.z), SIMD3(col2.x, col2.y, col2.z))
        }

        @inline(__always)
        package func sampleWithJacobian(unitEncoded: SIMD3<Float>)
            -> (value: SIMD3<Float>, dx: SIMD3<Float>, dy: SIMD3<Float>, dz: SIMD3<Float>) {
            let unit = LUT3D.clamp(unitEncoded, .zero, SIMD3(repeating: 1))
            let input = isUnitDomain ? unit : LUT3D.clamp(unit, domainMin, domainMax)
            let p = isUnitDomain ? (input * maxIndexFloat) : (((input - domainMin) / domainSpan) * maxIndexFloat)
            let cell = simd_clamp(simd_int(p), SIMD3<Int32>.zero, SIMD3<Int32>(repeating: last))
            let f = p - simd_float(cell)
            let base = (Int(cell.z) &* strideZ) &+ (Int(cell.y) &* strideY) &+ (Int(cell.x) &* 3)
            let raw = UnsafeRawPointer(ptr)
            @inline(__always) func node(_ o: Int) -> SIMD4<Float> {
                raw.loadUnaligned(fromByteOffset: o &* 4, as: SIMD4<Float>.self)
            }
            let c000 = node(base)
            let far = raw.loadUnaligned(fromByteOffset: (base &+ 2 &+ strideY &+ strideZ) &* 4, as: SIMD4<Float>.self)
            let c111 = SIMD4<Float>(far.y, far.z, far.w, 0)
            let gx: SIMD4<Float>, gy: SIMD4<Float>, gz: SIMD4<Float>
            if f.x > f.y {
                if f.y > f.z {
                    let c1 = node(base &+ 3)
                    let c2 = node(base &+ 3 &+ strideY)
                    gx = c1 - c000; gy = c2 - c1; gz = c111 - c2
                } else if f.x > f.z {
                    let c1 = node(base &+ 3)
                    let c2 = node(base &+ 3 &+ strideZ)
                    gx = c1 - c000; gz = c2 - c1; gy = c111 - c2
                } else {
                    let c1 = node(base &+ strideZ)
                    let c2 = node(base &+ 3 &+ strideZ)
                    gz = c1 - c000; gx = c2 - c1; gy = c111 - c2
                }
            } else {
                if f.z > f.y {
                    let c1 = node(base &+ strideZ)
                    let c2 = node(base &+ strideY &+ strideZ)
                    gz = c1 - c000; gy = c2 - c1; gx = c111 - c2
                } else if f.z > f.x {
                    let c1 = node(base &+ strideY)
                    let c2 = node(base &+ strideY &+ strideZ)
                    gy = c1 - c000; gz = c2 - c1; gx = c111 - c2
                } else {
                    let c1 = node(base &+ strideY)
                    let c2 = node(base &+ 3 &+ strideY)
                    gy = c1 - c000; gx = c2 - c1; gz = c111 - c2
                }
            }
            let r = c000 + f.x * gx + f.y * gy + f.z * gz
            let lo = isUnitDomain ? SIMD3<Float>.zero : max(.zero, domainMin)
            let hi = isUnitDomain ? SIMD3<Float>(repeating: 1) : min(SIMD3(repeating: 1), domainMax)
            let scale = isUnitDomain ? SIMD3<Float>(repeating: maxIndexFloat) : (SIMD3<Float>(repeating: maxIndexFloat) / domainSpan)
            let sx = (unitEncoded.x > lo.x && unitEncoded.x < hi.x) ? scale.x : 0
            let sy = (unitEncoded.y > lo.y && unitEncoded.y < hi.y) ? scale.y : 0
            let sz = (unitEncoded.z > lo.z && unitEncoded.z < hi.z) ? scale.z : 0
            return (
                SIMD3<Float>(r.x, r.y, r.z),
                SIMD3<Float>(gx.x, gx.y, gx.z) * sx,
                SIMD3<Float>(gy.x, gy.y, gy.z) * sy,
                SIMD3<Float>(gz.x, gz.y, gz.z) * sz
            )
        }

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

    /// Zero-ARC raw-pointer view over a pre-rounded `SIMD4<Float16>` table (`size^3` entries, 8 bytes/node).
    /// Bit-exact with `Sampler.storedSample`, eliminating 4 Float32->Float16 node conversions and the `far` lane shuffle
    /// per lookup while shrinking the LUT footprint by 33%.
    package struct HalfSampler: @unchecked Sendable {
        @usableFromInline let ptr: UnsafePointer<SIMD4<Float16>>
        @usableFromInline let domainMin: SIMD3<Float>
        @usableFromInline let domainMax: SIMD3<Float>
        @usableFromInline let domainScale: SIMD3<Float>
        @usableFromInline package let isUnitDomain: Bool
        @usableFromInline let maxIndexFloat: Float
        @usableFromInline let last: Int32
        @usableFromInline let strideY: Int
        @usableFromInline let strideZ: Int
        @usableFromInline let strideXYZ: Int

        @inline(__always)
        @usableFromInline init(ptr: UnsafePointer<SIMD4<Float16>>, domainMin: SIMD3<Float>, domainMax: SIMD3<Float>,
                               domainSpan: SIMD3<Float>, isUnitDomain: Bool, maxIndexFloat: Float,
                               last: Int32, strideY: Int, strideZ: Int) {
            self.ptr = ptr
            self.domainMin = domainMin
            self.domainMax = domainMax
            self.domainScale = isUnitDomain
                ? SIMD3<Float>(repeating: maxIndexFloat)
                : (SIMD3<Float>(repeating: maxIndexFloat) / domainSpan)
            self.isUnitDomain = isUnitDomain
            self.maxIndexFloat = maxIndexFloat
            self.last = last
            self.strideY = strideY
            self.strideZ = strideZ
            self.strideXYZ = 1 &+ strideY &+ strideZ
        }

        @inline(__always)
        package func storedSample(_ address: SIMD3<Float>) -> SIMD3<Float> {
            let input = LUT3D.clamp(address, domainMin, domainMax)
            let p = isUnitDomain ? (input * maxIndexFloat) : ((input - domainMin) * domainScale)
            let cell = simd_min(simd_int(p), SIMD3<Int32>(repeating: last))
            let f = p - simd_float(cell)
            let base = (Int(cell.z) &* strideZ) &+ (Int(cell.y) &* strideY) &+ Int(cell.x)
            let xy = f.x > f.y, yz = f.y > f.z, xz = f.x > f.z
            let first = xy ? (xz ? 1 : strideZ) : (yz ? strideY : strideZ)
            let lastStep = xy ? (yz ? strideZ : strideY) : (xz ? strideZ : 1)
            let o1 = base &+ first
            let o3 = base &+ strideXYZ
            let o2 = o3 &- lastStep
            let c0 = simd_float(ptr[base])
            let c1 = simd_float(ptr[o1])
            let c2 = simd_float(ptr[o2])
            let c3 = simd_float(ptr[o3])
            let hi = max(f.x, f.y), lo = min(f.x, f.y)
            let v0 = max(hi, f.z)
            let v2 = min(lo, f.z)
            let v1 = max(lo, min(hi, f.z))
            let w0 = 1 - v0, w1 = v0 - v1, w2 = v1 - v2
            let r = (w0 * c0 + w1 * c1) + (w2 * c2 + v2 * c3)
            let h = LUT3D.half(r)
            return SIMD3<Float>(h.x, h.y, h.z)
        }

        @inline(__always)
        package func storedSampleFinite(_ address: SIMD3<Float>) -> SIMD3<Float> {
            let input = simd_clamp(address, domainMin, domainMax)
            let p = isUnitDomain ? (input * maxIndexFloat) : ((input - domainMin) * domainScale)
            let cell = simd_min(simd_int(p), SIMD3<Int32>(repeating: last))
            let f = p - simd_float(cell)
            let base = (Int(cell.z) &* strideZ) &+ (Int(cell.y) &* strideY) &+ Int(cell.x)
            let xy = f.x > f.y, yz = f.y > f.z, xz = f.x > f.z
            let first = xy ? (xz ? 1 : strideZ) : (yz ? strideY : strideZ)
            let lastStep = xy ? (yz ? strideZ : strideY) : (xz ? strideZ : 1)
            let o1 = base &+ first
            let o3 = base &+ strideXYZ
            let o2 = o3 &- lastStep
            let c0 = simd_float(ptr[base])
            let c1 = simd_float(ptr[o1])
            let c2 = simd_float(ptr[o2])
            let c3 = simd_float(ptr[o3])
            let hi = max(f.x, f.y), lo = min(f.x, f.y)
            let v0 = max(hi, f.z)
            let v2 = min(lo, f.z)
            let v1 = max(lo, min(hi, f.z))
            let w0 = 1 - v0, w1 = v0 - v1, w2 = v1 - v2
            let h = LUT3D.half((w0 * c0 + w1 * c1) + (w2 * c2 + v2 * c3))
            return SIMD3<Float>(h.x, h.y, h.z)
        }

        @inline(__always)
        package func storedUnitLuma(_ address: SIMD3<Float>) -> Float {
            let input = LUT3D.clamp(address, .zero, .one)
            let p = input * maxIndexFloat
            let cell = simd_min(simd_int(p), SIMD3<Int32>(repeating: last))
            let f = p - simd_float(cell)
            let base = (Int(cell.z) &* strideZ) &+ (Int(cell.y) &* strideY) &+ Int(cell.x)
            let xy = f.x > f.y, yz = f.y > f.z, xz = f.x > f.z
            let first = xy ? (xz ? 1 : strideZ) : (yz ? strideY : strideZ)
            let lastStep = xy ? (yz ? strideZ : strideY) : (xz ? strideZ : 1)
            let o1 = base &+ first
            let o3 = base &+ strideXYZ
            let o2 = o3 &- lastStep
            let c0 = simd_float(ptr[base])
            let c1 = simd_float(ptr[o1])
            let c2 = simd_float(ptr[o2])
            let c3 = simd_float(ptr[o3])
            let hi = max(f.x, f.y), lo = min(f.x, f.y)
            let v0 = max(hi, f.z)
            let v2 = min(lo, f.z)
            let v1 = max(lo, min(hi, f.z))
            let w0 = 1 - v0, w1 = v0 - v1, w2 = v1 - v2
            let h = LUT3D.half((w0 * c0 + w1 * c1) + (w2 * c2 + v2 * c3))
            return h.x * Rec2020.luma.x + h.y * Rec2020.luma.y + h.z * Rec2020.luma.z
        }

        @inline(__always)
        package func storedUnitLumaFinite(_ address: SIMD3<Float>) -> Float {
            let input = simd_clamp(address, .zero, .one)
            let p = input * maxIndexFloat
            let cell = simd_min(simd_int(p), SIMD3<Int32>(repeating: last))
            let f = p - simd_float(cell)
            let base = (Int(cell.z) &* strideZ) &+ (Int(cell.y) &* strideY) &+ Int(cell.x)
            let xy = f.x > f.y, yz = f.y > f.z, xz = f.x > f.z
            let first = xy ? (xz ? 1 : strideZ) : (yz ? strideY : strideZ)
            let lastStep = xy ? (yz ? strideZ : strideY) : (xz ? strideZ : 1)
            let o1 = base &+ first
            let o3 = base &+ strideXYZ
            let o2 = o3 &- lastStep
            let c0 = simd_float(ptr[base])
            let c1 = simd_float(ptr[o1])
            let c2 = simd_float(ptr[o2])
            let c3 = simd_float(ptr[o3])
            let hi = max(f.x, f.y), lo = min(f.x, f.y)
            let v0 = max(hi, f.z)
            let v2 = min(lo, f.z)
            let v1 = max(lo, min(hi, f.z))
            let w0 = 1 - v0, w1 = v0 - v1, w2 = v1 - v2
            let h = LUT3D.half((w0 * c0 + w1 * c1) + (w2 * c2 + v2 * c3))
            let luma4 = SIMD4<Float>(Rec2020.luma.x, Rec2020.luma.y, Rec2020.luma.z, 0)
            return (h * luma4).sum()
        }

        @inline(__always)
        package func storedUnitLumaSoA4(_ rx: SIMD4<Float>, _ gx: SIMD4<Float>,
                                        _ bx: SIMD4<Float>) -> (y: SIMD4<Float>, oob: SIMDMask<SIMD4<Int32>>) {
            let zero = SIMD4<Float>.zero
            let one = SIMD4<Float>.one
            let oob = (rx .< zero) .| (rx .> one) .| (gx .< zero) .| (gx .> one) .| (bx .< zero) .| (bx .> one)
            let vMax = SIMD4<Float>(repeating: maxIndexFloat)
            let vLast = SIMD4<Int32>(repeating: last)
            let px = simd_clamp(rx, zero, one) * vMax
            let py = simd_clamp(gx, zero, one) * vMax
            let pz = simd_clamp(bx, zero, one) * vMax
            let cx = simd_min(simd_int(px), vLast)
            let cy = simd_min(simd_int(py), vLast)
            let cz = simd_min(simd_int(pz), vLast)
            let fx = px - simd_float(cx)
            let fy = py - simd_float(cy)
            let fz = pz - simd_float(cz)
            let vSY = SIMD4<Int32>(repeating: Int32(truncatingIfNeeded: strideY))
            let vSZ = SIMD4<Int32>(repeating: Int32(truncatingIfNeeded: strideZ))
            let vSXYZ = SIMD4<Int32>(repeating: Int32(truncatingIfNeeded: strideXYZ))
            let vOneI = SIMD4<Int32>(repeating: 1)
            let base = cz &* vSZ &+ cy &* vSY &+ cx
            let xy = fx .> fy
            let yz = fy .> fz
            let xz = fx .> fz
            let firstT = vSZ.replacing(with: vOneI, where: xz)
            let firstF = vSZ.replacing(with: vSY, where: yz)
            let first = firstF.replacing(with: firstT, where: xy)
            let lastT = vSY.replacing(with: vSZ, where: yz)
            let lastF = vOneI.replacing(with: vSZ, where: xz)
            let lastStep = lastF.replacing(with: lastT, where: xy)
            let o1 = base &+ first
            let o3 = base &+ vSXYZ
            let o2 = o3 &- lastStep
            let hi = simd_max(fx, fy)
            let lo = simd_min(fx, fy)
            let v0 = simd_max(hi, fz)
            let v2 = simd_min(lo, fz)
            let v1 = simd_max(lo, simd_min(hi, fz))
            let w0 = one - v0
            let w1 = v0 - v1
            let w2 = v1 - v2
            let luma4 = SIMD4<Float>(Rec2020.luma.x, Rec2020.luma.y, Rec2020.luma.z, 0)

            @inline(__always) func evalLane(_ k: Int) -> Float {
                let c0 = simd_float(ptr[Int(base[k])])
                let c1 = simd_float(ptr[Int(o1[k])])
                let c2 = simd_float(ptr[Int(o2[k])])
                let c3 = simd_float(ptr[Int(o3[k])])
                let h = LUT3D.half((w0[k] * c0 + w1[k] * c1) + (w2[k] * c2 + v2[k] * c3))
                return (h * luma4).sum()
            }
            let yv = SIMD4<Float>(evalLane(0), evalLane(1), evalLane(2), evalLane(3))
            return (simd_clamp(yv, zero, one), oob)
        }

        @inline(__always)
        package func storedUnitLumaFinite4(_ d0: SIMD3<Float>, _ d1: SIMD3<Float>,
                                           _ d2: SIMD3<Float>, _ d3: SIMD3<Float>) -> (y: SIMD4<Float>, oob: SIMDMask<SIMD4<Int32>>) {
            let rx = SIMD4<Float>(d0.x, d1.x, d2.x, d3.x)
            let gx = SIMD4<Float>(d0.y, d1.y, d2.y, d3.y)
            let bx = SIMD4<Float>(d0.z, d1.z, d2.z, d3.z)
            return storedUnitLumaSoA4(rx, gx, bx)
        }

        package struct TetCache {
            var base: Int = -1
            var o1: Int = -1
            var o2: Int = -1
            var c0: SIMD4<Float> = .zero
            var c1: SIMD4<Float> = .zero
            var c2: SIMD4<Float> = .zero
            var c3: SIMD4<Float> = .zero

            @inline(__always) package init() {}

            @inline(__always)
            package mutating func sampleFinite(_ address: SIMD3<Float>, from s: HalfSampler) -> SIMD3<Float> {
                let input = simd_clamp(address, s.domainMin, s.domainMax)
                let p = s.isUnitDomain ? (input * s.maxIndexFloat) : ((input - s.domainMin) * s.domainScale)
                let cell = simd_min(simd_int(p), SIMD3<Int32>(repeating: s.last))
                let f = p - simd_float(cell)
                let base = (Int(cell.z) &* s.strideZ) &+ (Int(cell.y) &* s.strideY) &+ Int(cell.x)
                let xy = f.x > f.y, yz = f.y > f.z, xz = f.x > f.z
                let first = xy ? (xz ? 1 : s.strideZ) : (yz ? s.strideY : s.strideZ)
                let lastStep = xy ? (yz ? s.strideZ : s.strideY) : (xz ? s.strideZ : 1)
                let o1 = base &+ first
                let o3 = base &+ s.strideXYZ
                let o2 = o3 &- lastStep
                if _slowPath(base != self.base || o1 != self.o1 || o2 != self.o2) {
                    self.base = base; self.o1 = o1; self.o2 = o2
                    c0 = simd_float(s.ptr[base])
                    c1 = simd_float(s.ptr[o1])
                    c2 = simd_float(s.ptr[o2])
                    c3 = simd_float(s.ptr[o3])
                }
                let hi = max(f.x, f.y), lo = min(f.x, f.y)
                let v0 = max(hi, f.z)
                let v2 = min(lo, f.z)
                let v1 = max(lo, min(hi, f.z))
                let w0 = 1 - v0, w1 = v0 - v1, w2 = v1 - v2
                let h = LUT3D.half((w0 * c0 + w1 * c1) + (w2 * c2 + v2 * c3))
                return SIMD3<Float>(h.x, h.y, h.z)
            }

            @inline(__always)
            package mutating func sampleRawWithTet(_ address: SIMD3<Float>, from s: HalfSampler)
                -> (raw: SIMD3<Float>, base: Int, o1: Int, o2: Int) {
                let input = simd_clamp(address, s.domainMin, s.domainMax)
                let p = s.isUnitDomain ? (input * s.maxIndexFloat) : ((input - s.domainMin) * s.domainScale)
                let cell = simd_min(simd_int(p), SIMD3<Int32>(repeating: s.last))
                let f = p - simd_float(cell)
                let base = (Int(cell.z) &* s.strideZ) &+ (Int(cell.y) &* s.strideY) &+ Int(cell.x)
                let xy = f.x > f.y, yz = f.y > f.z, xz = f.x > f.z
                let first = xy ? (xz ? 1 : s.strideZ) : (yz ? s.strideY : s.strideZ)
                let lastStep = xy ? (yz ? s.strideZ : s.strideY) : (xz ? s.strideZ : 1)
                let o1 = base &+ first
                let o3 = base &+ s.strideXYZ
                let o2 = o3 &- lastStep
                if _slowPath(base != self.base || o1 != self.o1 || o2 != self.o2) {
                    self.base = base; self.o1 = o1; self.o2 = o2
                    c0 = simd_float(s.ptr[base])
                    c1 = simd_float(s.ptr[o1])
                    c2 = simd_float(s.ptr[o2])
                    c3 = simd_float(s.ptr[o3])
                }
                let hi = max(f.x, f.y), lo = min(f.x, f.y)
                let v0 = max(hi, f.z)
                let v2 = min(lo, f.z)
                let v1 = max(lo, min(hi, f.z))
                let w0 = 1 - v0, w1 = v0 - v1, w2 = v1 - v2
                let raw = (w0 * c0 + w1 * c1) + (w2 * c2 + v2 * c3)
                return (SIMD3<Float>(raw.x, raw.y, raw.z), base, o1, o2)
            }
        }
    }

    package func makeHalfTable() -> [SIMD4<Float16>] {
        let n = size &* size &* size
        precondition(values.count == n &* 3)
        return [SIMD4<Float16>](unsafeUninitializedCapacity: n) { dst, initCount in
            values.withUnsafeBufferPointer { srcBuf in
                let srcPtr = srcBuf.baseAddress!
                let dstPtr = dst.baseAddress!
                if n >= 65_536 {
                    let workers = 16
                    let chunk = (n &+ workers &- 1) / workers
                    struct SliceCtx: @unchecked Sendable {
                        let src: UnsafePointer<Float>
                        let dst: UnsafeMutablePointer<SIMD4<Float16>>
                    }
                    let ctx = SliceCtx(src: srcPtr, dst: dstPtr)
                    DispatchQueue.concurrentPerform(iterations: workers) { w in
                        let lo = w &* chunk
                        let hi = min(n, lo &+ chunk)
                        if lo >= hi { return }
                        let raw = UnsafeRawPointer(ctx.src)
                        let out = ctx.dst
                        let safeEnd = min(hi, n &- 1)
                        var i = lo
                        while i < safeEnd {
                            let v = raw.loadUnaligned(fromByteOffset: i &* 12, as: SIMD4<Float>.self)
                            out[i] = simd_half(SIMD4<Float>(v.x, v.y, v.z, 0))
                            i &+= 1
                        }
                        if hi == n {
                            let last = n &- 1
                            let o = last &* 3
                            out[last] = simd_half(SIMD4<Float>(ctx.src[o], ctx.src[o &+ 1], ctx.src[o &+ 2], 0))
                        }
                    }
                } else {
                    let raw = UnsafeRawPointer(srcPtr)
                    let last = n &- 1
                    for i in 0..<last {
                        let v = raw.loadUnaligned(fromByteOffset: i &* 12, as: SIMD4<Float>.self)
                        dstPtr[i] = simd_half(SIMD4<Float>(v.x, v.y, v.z, 0))
                    }
                    let o = last &* 3
                    dstPtr[last] = simd_half(SIMD4<Float>(srcPtr[o], srcPtr[o &+ 1], srcPtr[o &+ 2], 0))
                }
            }
            initCount = n
        }
    }

    @inline(__always)
    package func withHalfSampler<R>(_ halfTable: [SIMD4<Float16>], _ body: (HalfSampler) throws -> R) rethrows -> R {
        let s2 = size &* size
        precondition(halfTable.count == s2 &* size)
        return try halfTable.withUnsafeBufferPointer { buf in
            let sampler = HalfSampler(
                ptr: buf.baseAddress!,
                domainMin: domainMin,
                domainMax: domainMax,
                domainSpan: domainSpan,
                isUnitDomain: isUnitDomain,
                maxIndexFloat: maxIndexFloat,
                last: Int32(truncatingIfNeeded: maxIndexInt),
                strideY: size,
                strideZ: s2
            )
            return try body(sampler)
        }
    }

    package func cachedHalfTable() -> [SIMD4<Float16>] {
        tableCache.halfTable(for: self)
    }

    @inline(__always)
    package func withSampler<R>(_ body: (Sampler) throws -> R) rethrows -> R {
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

    @inlinable
    @inline(__always)
    static func tetrahedral(_ ptr: UnsafePointer<Float>, at p: SIMD3<Float>, last: Int32, strideY: Int, strideZ: Int,
                            halfNodes: Bool) -> SIMD3<Float> {
        let cell = simd_clamp(simd_int(p), SIMD3<Int32>(repeating: 0), SIMD3<Int32>(repeating: last))
        let f = p - simd_float(cell)
        let base = (Int(cell.z) &* strideZ) &+ (Int(cell.y) &* strideY) &+ (Int(cell.x) &* 3)
        let xy = f.x > f.y, yz = f.y > f.z, xz = f.x > f.z
        let zy = f.z > f.y, zx = f.z > f.x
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

    @inlinable
    @inline(__always)
    static func half(_ v: SIMD4<Float>) -> SIMD4<Float> { simd_float(simd_half(v)) }

    @inlinable
    @inline(__always)
    static func half(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let r = half(SIMD4<Float>(v, 0))
        return SIMD3<Float>(r.x, r.y, r.z)
    }

    @inlinable
    @inline(__always)
    public func sample(encoded: SIMD3<Float>) -> SIMD3<Float> {
        let input = Self.clamp(encoded, domainMin, domainMax)
        let p = isUnitDomain ? (input * maxIndexFloat) : (((input - domainMin) / domainSpan) * maxIndexFloat)
        precondition(values.count >= strideZ &* size, "a LUT's values hold every node")
        return values.withUnsafeBufferPointer { buf in
            Self.tetrahedral(buf.baseAddress!, at: p, last: Int32(truncatingIfNeeded: maxIndexInt), strideY: strideY,
                             strideZ: strideZ, halfNodes: false)
        }
    }

    func sampleTrilinear(encoded: SIMD3<Float>) -> SIMD3<Float> {
        withSampler { $0.sampleTrilinear(encoded: encoded) }
    }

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
