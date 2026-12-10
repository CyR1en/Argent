import Darwin
import Foundation

/// What a Sony ARW's raw IFD says about how the frame was recorded.
///
/// Core Image does not expose the raw IFD, so this reads the TIFF structure directly: the
/// header, IFD0 for the model, and the full-resolution SubIFD for its encoding, the
/// camera's crop and, on the lossless modes, the area of valid data. A few small reads,
/// 0.13 to 0.33 ms per file.
public struct ARWLayout: Sendable, Equatable {
    /// How the raw data is stored, from the SubIFD's Compression and PhotometricInterpretation.
    public enum Encoding: String, Sendable, Codable {
        /// Compression 1, CFA.
        case uncompressed
        /// Compression 32767, Sony's lossy ARW 2 format.
        case compressed
        /// Compression 7 with CFA data: lossless L, a true Bayer mosaic.
        case losslessBayer
        /// Compression 7 with YCbCr data: the reduced lossless sizes, M and S on the a7 IV.
        case losslessYCbCr
    }

    public struct Point: Sendable, Equatable {
        public var x: Int
        public var y: Int

        public init(x: Int, y: Int) {
            self.x = x
            self.y = y
        }
    }

    public struct Size: Sendable, Equatable {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    public var model: String
    public var encoding: Encoding
    /// The camera's crop of the stored data: DefaultCropOrigin and DefaultCropSize, or Sony's
    /// own copies of them (tags 0x74C7 and 0x74C8) when the DNG tags are absent.
    public var cropOrigin: Point
    public var cropSize: Size
    /// Sony tag 0x7038: how much of the stored data is image, present on the lossless modes.
    /// The stored tiles are padded beyond it.
    public var validSize: Size?

    public init(model: String, encoding: Encoding, cropOrigin: Point, cropSize: Size, validSize: Size?) {
        self.model = model
        self.encoding = encoding
        self.cropOrigin = cropOrigin
        self.cropSize = cropSize
        self.validSize = validSize
    }

    public enum ReadError: Error, CustomStringConvertible {
        case notTIFF
        case truncated
        case noRawIFD
        case unknownEncoding(compression: Int, photometric: Int)
        case invalidDimensions

        public var description: String {
            switch self {
            case .notTIFF: return "not a TIFF-structured raw file"
            case .truncated: return "the TIFF structure points past the end of the file"
            case .noRawIFD: return "no full-resolution raw IFD"
            case .unknownEncoding(let c, let p): return "unknown raw encoding: Compression \(c), PhotometricInterpretation \(p)"
            case .invalidDimensions: return "invalid raw dimensions or crop"
            }
        }
    }

    /// Reads the layout of the ARW at `url`. Throws for a file that is not TIFF-structured,
    /// has no recognizable raw IFD, or describes invalid stored or crop dimensions.
    public static func read(from url: URL) throws -> ARWLayout {
        let reader = try TIFFReader(url: url)
        return try parse(reader)
    }

    static func parse(_ reader: TIFFReader) throws -> ARWLayout {
        let ifd0 = try reader.readIFD(at: reader.firstIFDOffset)
        return try parseWithRawIFD(reader, ifd0: ifd0).layout
    }

    static func parseWithRawIFD(_ reader: TIFFReader, ifd0: [UInt16: TIFFReader.Entry]) throws -> (layout: ARWLayout, rawIFD: [UInt16: TIFFReader.Entry]) {
        let model = try ifd0[0x0110].map { try reader.string($0) } ?? ""
        let subIFDs = try ifd0[0x014A].map { try reader.integers($0) } ?? []

        for offset in subIFDs {
            let ifd = try reader.readIFD(at: offset)
            // NewSubfileType 0 is the full-resolution image; a reduced preview is 1.
            let subfileType = try ifd[0x00FE].flatMap { try reader.firstInteger($0) } ?? 0
            guard subfileType == 0, let compressionEntry = ifd[0x0103] else { continue }
            let compression = try reader.firstInteger(compressionEntry) ?? 0
            let photometric = try ifd[0x0106].flatMap { try reader.firstInteger($0) } ?? 0

            let encoding: Encoding
            switch (compression, photometric) {
            case (1, 32803): encoding = .uncompressed
            case (32767, 32803): encoding = .compressed
            case (7, 32803): encoding = .losslessBayer
            case (7, 6): encoding = .losslessYCbCr
            default: throw ReadError.unknownEncoding(compression: compression, photometric: photometric)
            }

            func pair(_ tagA: UInt16, _ tagB: UInt16 = 0) throws -> (Int, Int)? {
                if let entry = ifd[tagA] {
                    let values = try reader.integers(entry)
                    if values.count >= 2 { return (values[0], values[1]) }
                }
                if tagB != 0, let entry = ifd[tagB] {
                    let values = try reader.integers(entry)
                    if values.count >= 2 { return (values[0], values[1]) }
                }
                return nil
            }
            let width = try ifd[0x0100].flatMap { try reader.firstInteger($0) } ?? 0
            let height = try ifd[0x0101].flatMap { try reader.firstInteger($0) } ?? 0
            let supportedSides = 1...SonyLosslessRaw.largestSide
            guard supportedSides.contains(width), supportedSides.contains(height) else { throw ReadError.invalidDimensions }

            let origin = try pair(0xC61F, 0x74C7) ?? (0, 0)
            let size = try pair(0xC620, 0x74C8) ?? (width, height)
            let valid = try pair(0x7038)
            let (validWidth, validHeight) = valid ?? (width, height)
            guard (1...width).contains(validWidth), (1...height).contains(validHeight),
                  (1...validWidth).contains(size.0), (1...validHeight).contains(size.1),
                  (0...(validWidth - size.0)).contains(origin.0), (0...(validHeight - size.1)).contains(origin.1)
            else { throw ReadError.invalidDimensions }
            let layout = ARWLayout(model: model, encoding: encoding,
                                   cropOrigin: Point(x: origin.0, y: origin.1),
                                   cropSize: Size(width: size.0, height: size.1),
                                   validSize: valid.map { Size(width: $0.0, height: $0.1) })
            return (layout, ifd)
        }
        throw ReadError.noRawIFD
    }
}

/// Just enough TIFF to walk IFDs and read short integer, rational and ASCII values,
/// backed by POSIX `pread` with a 2-slot demand window cache so walking IFDs takes 2-3 syscalls.
final class TIFFReader {
    struct Entry {
        var type: UInt16
        var count: UInt32
        /// The four value bytes as stored: the value itself when it fits, else an offset.
        var valueField: UInt32
        /// The raw four value bytes in file byte order, inline with no heap allocation.
        var b0: UInt8
        var b1: UInt8
        var b2: UInt8
        var b3: UInt8

        @inline(__always)
        func inlineByte(_ i: Int) -> UInt8 {
            switch i {
            case 0: return b0
            case 1: return b1
            case 2: return b2
            default: return b3
            }
        }
    }

    private struct Window {
        var start: Int = -1
        var length: Int = 0
        var buffer: [UInt8] = []

        @inline(__always)
        func contains(offset: Int, count: Int) -> Bool {
            start >= 0 && offset >= start && offset + count <= start + length
        }
    }

    private let fd: Int32
    private let ownsDescriptor: Bool
    private var win0 = Window()
    private var win1 = Window()
    private var nextSlot = 1
    let fileSize: UInt64
    let littleEndian: Bool
    let firstIFDOffset: Int

    convenience init(url: URL) throws {
        // Only a file URL names a file: `path` of another scheme's URL would be opened as a local path, as
        // `FileHandle(forReadingFrom:)` opened it too. The app never passes one.
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        var code = EINVAL
        let fd: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            let fd = open(path, O_RDONLY)
            if fd < 0 { code = errno }
            return fd
        }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        do {
            try self.init(descriptor: fd, ownsDescriptor: true)
        } catch {
            close(fd)
            throw error
        }
    }

    convenience init(handle: FileHandle) throws {
        try self.init(descriptor: handle.fileDescriptor, ownsDescriptor: false)
    }

    private init(descriptor: Int32, ownsDescriptor: Bool) throws {
        self.fd = descriptor
        self.ownsDescriptor = ownsDescriptor
        var st = stat()
        guard fstat(descriptor, &st) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let size = UInt64(max(0, st.st_size))
        self.fileSize = size
        guard size >= 8 else { throw ARWLayout.ReadError.notTIFF }

        // Prefetch the first 4 KB (header + IFD0 + small files in one pread).
        let initialLen = Int(min(size, 4096))
        var buf = try Self.preadExact(fd: descriptor, offset: 0, count: initialLen)
        switch (buf[0], buf[1]) {
        case (0x49, 0x49): littleEndian = true
        case (0x4D, 0x4D): littleEndian = false
        default: throw ARWLayout.ReadError.notTIFF
        }
        let magic = littleEndian ? UInt16(buf[2]) | UInt16(buf[3]) << 8 : UInt16(buf[2]) << 8 | UInt16(buf[3])
        guard magic == 42 else { throw ARWLayout.ReadError.notTIFF }
        firstIFDOffset = Int(Self.uint32(buf, 4, littleEndian: littleEndian))
        win0 = Window(start: 0, length: initialLen, buffer: buf)
        buf = []
    }

    deinit {
        if ownsDescriptor { close(fd) }
    }

    private static func preadExact(fd: Int32, offset: Int, count: Int) throws -> [UInt8] {
        guard count > 0 else { return [] }
        var out = [UInt8](unsafeUninitializedCapacity: count) { ptr, initializedCount in
            initializedCount = count
        }
        var done = 0
        try out.withUnsafeMutableBytes { raw in
            let base = raw.baseAddress!
            while done < count {
                let n = pread(fd, base + done, count - done, off_t(offset + done))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                if n == 0 { throw ARWLayout.ReadError.truncated }
                done += n
            }
        }
        return out
    }

    private func fillWindow(for offset: Int, count: Int) throws -> Int {
        // Align window start down to 4 KB so nearby IFDs (e.g. IFD2 @ 138170 and SubIFD @ 138478)
        // share one single 16-48 KB read.
        let aligned = offset & ~4095
        let desiredEnd: Int
        if aligned >= 4096 && aligned < 65536 {
            // Exif + MakerNote + IFD1 region (typically 4 KB..44 KB on Sony ARW).
            desiredEnd = max(offset + count, aligned + 49152)
        } else {
            desiredEnd = max(offset + count, aligned + 16384)
        }
        let clampedEnd = Int(min(UInt64(desiredEnd), fileSize))
        let readLen = clampedEnd - aligned
        let data = try Self.preadExact(fd: fd, offset: aligned, count: readLen)
        let window = Window(start: aligned, length: readLen, buffer: data)
        if nextSlot == 0 {
            win0 = window
            nextSlot = 1
            return 0
        } else {
            win1 = window
            nextSlot = 0
            return 1
        }
    }

    /// Calls `body` with the `count` bytes at `offset`. No bytes at all is a truncated file, as a
    /// read of none always was: an IFD of no entries, a rational array of none.
    @inline(__always)
    private func withSpan<R>(at offset: Int, count: Int, _ body: (UnsafePointer<UInt8>) throws -> R) throws -> R {
        guard offset >= 0, count > 0, UInt64(offset) + UInt64(count) <= fileSize else {
            throw ARWLayout.ReadError.truncated
        }
        if win0.contains(offset: offset, count: count) {
            let rel = offset - win0.start
            return try win0.buffer.withUnsafeBufferPointer { try body($0.baseAddress! + rel) }
        }
        if win1.contains(offset: offset, count: count) {
            let rel = offset - win1.start
            return try win1.buffer.withUnsafeBufferPointer { try body($0.baseAddress! + rel) }
        }
        let slot = try fillWindow(for: offset, count: count)
        if slot == 0 {
            let rel = offset - win0.start
            return try win0.buffer.withUnsafeBufferPointer { try body($0.baseAddress! + rel) }
        } else {
            let rel = offset - win1.start
            return try win1.buffer.withUnsafeBufferPointer { try body($0.baseAddress! + rel) }
        }
    }

    func bytes(at offset: Int, count: Int) throws -> [UInt8] {
        try withSpan(at: offset, count: count) { ptr in
            Array(UnsafeBufferPointer(start: ptr, count: count))
        }
    }

    func readIFD(at offset: Int) throws -> [UInt16: Entry] {
        try readIFDWithNext(at: offset).entries
    }

    /// The IFD at `offset` and the offset of the one after it, 0 at the end of the chain, read at once; `nil` for the
    /// next when the file ends before it, where `nextIFDOffset` throws.
    func readIFDWithNext(at offset: Int) throws -> (entries: [UInt16: Entry], nextOffset: Int?) {
        let le = littleEndian
        let count = try withSpan(at: offset, count: 2) { p in
            Int(Self.uint16(p, 0, littleEndian: le))
        }
        guard count > 0 else { throw ARWLayout.ReadError.truncated }
        let bodyBytes = count * 12
        let hasNext = UInt64(offset + 2 + bodyBytes + 4) <= fileSize
        return try withSpan(at: offset + 2, count: bodyBytes + (hasNext ? 4 : 0)) { p in
            var entries = [UInt16: Entry](minimumCapacity: count)
            for i in 0..<count {
                let base = i * 12
                let tag = Self.uint16(p, base, littleEndian: le)
                entries[tag] = Entry(
                    type: Self.uint16(p, base + 2, littleEndian: le),
                    count: Self.uint32(p, base + 4, littleEndian: le),
                    valueField: Self.uint32(p, base + 8, littleEndian: le),
                    b0: p[base + 8], b1: p[base + 9], b2: p[base + 10], b3: p[base + 11])
            }
            let nextOffset = hasNext ? Int(Self.uint32(p, bodyBytes, littleEndian: le)) : nil
            return (entries, nextOffset)
        }
    }

    /// The offset of the IFD after the one at `offset`, or 0 at the end of the chain.
    func nextIFDOffset(after offset: Int) throws -> Int {
        let le = littleEndian
        let count = try withSpan(at: offset, count: 2) { Int(Self.uint16($0, 0, littleEndian: le)) }
        return try withSpan(at: offset + 2 + count * 12, count: 4) { Int(Self.uint32($0, 0, littleEndian: le)) }
    }

    /// Single RATIONAL/SRATIONAL or integer value as Double without allocating an array.
    /// As `doubles(entry).first`: the whole array must lie in the file, and an array of no rationals
    /// is a truncated file.
    func firstDouble(_ entry: Entry) throws -> Double? {
        guard entry.type == 5 || entry.type == 10 else { return try firstInteger(entry).map(Double.init) }
        guard entry.count > 0 else { throw ARWLayout.ReadError.truncated }
        let total = 8 * Int(entry.count)
        guard total <= 1 << 16 else { return nil }
        guard UInt64(entry.valueField) + UInt64(total) <= fileSize else { throw ARWLayout.ReadError.truncated }
        let le = littleEndian
        return try withSpan(at: Int(entry.valueField), count: 8) { p in
            let r0 = Self.uint32(p, 0, littleEndian: le)
            let r1 = Self.uint32(p, 4, littleEndian: le)
            let numerator = entry.type == 5 ? Double(r0) : Double(Int32(bitPattern: r0))
            let denominator = entry.type == 5 ? Double(r1) : Double(Int32(bitPattern: r1))
            return denominator == 0 ? 0 : numerator / denominator
        }
    }

    /// RATIONAL and SRATIONAL values as doubles; integers pass through.
    func doubles(_ entry: Entry) throws -> [Double] {
        guard entry.type == 5 || entry.type == 10 else { return try integers(entry).map(Double.init) }
        let count = Int(entry.count)
        let total = 8 * count
        guard total <= 1 << 16 else { return [] }
        let le = littleEndian
        return try withSpan(at: Int(entry.valueField), count: total) { p in
            var out: [Double] = []
            out.reserveCapacity(count)
            for i in 0..<count {
                let r0 = Self.uint32(p, i * 8, littleEndian: le)
                let r1 = Self.uint32(p, i * 8 + 4, littleEndian: le)
                let numerator = entry.type == 5 ? Double(r0) : Double(Int32(bitPattern: r0))
                let denominator = entry.type == 5 ? Double(r1) : Double(Int32(bitPattern: r1))
                out.append(denominator == 0 ? 0 : numerator / denominator)
            }
            return out
        }
    }

    /// Single BYTE, SHORT, LONG, IFD or RATIONAL value as an Int without allocating an array.
    func firstInteger(_ entry: Entry) throws -> Int? {
        guard entry.count > 0 else { return nil }
        let size: Int
        switch entry.type {
        case 1, 6, 7: size = 1
        case 3, 8: size = 2
        case 4, 9, 13: size = 4
        case 5, 10: size = 8
        default: return nil
        }
        let total = size * Int(entry.count)
        guard total <= 1 << 16 else { return nil }
        let le = littleEndian
        if total <= 4 {
            switch entry.type {
            case 1, 7: return Int(entry.b0)
            case 6: return Int(Int8(bitPattern: entry.b0))
            case 3: return Int(le ? UInt16(entry.b0) | UInt16(entry.b1) << 8 : UInt16(entry.b0) << 8 | UInt16(entry.b1))
            case 8:
                let u = le ? UInt16(entry.b0) | UInt16(entry.b1) << 8 : UInt16(entry.b0) << 8 | UInt16(entry.b1)
                return Int(Int16(bitPattern: u))
            case 4, 13: return Int(entry.valueField)
            case 9: return Int(Int32(bitPattern: entry.valueField))
            default: return nil
            }
        }
        // As `integers(entry).first`: the whole array must lie in the file.
        guard UInt64(entry.valueField) + UInt64(total) <= fileSize else { throw ARWLayout.ReadError.truncated }
        return try withSpan(at: Int(entry.valueField), count: size) { p in
            Self.decodeInt(p, 0, type: entry.type, littleEndian: le)
        }
    }

    /// BYTE, SHORT, LONG, IFD and RATIONAL values as integers; a rational is rounded.
    func integers(_ entry: Entry) throws -> [Int] {
        let size: Int
        switch entry.type {
        case 1, 6, 7: size = 1
        case 3, 8: size = 2
        case 4, 9, 13: size = 4
        case 5, 10: size = 8
        default: return []
        }
        let count = Int(entry.count)
        let total = size * count
        guard total <= 1 << 16 else { return [] }  // tile and strip tables, never needed here
        let le = littleEndian
        if total <= 4 {
            var inline = (entry.b0, entry.b1, entry.b2, entry.b3)
            return withUnsafeBytes(of: &inline) { raw in
                let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                var out: [Int] = []
                out.reserveCapacity(count)
                for i in 0..<count { out.append(Self.decodeInt(p, i * size, type: entry.type, littleEndian: le)) }
                return out
            }
        }
        return try withSpan(at: Int(entry.valueField), count: total) { p in
            var out: [Int] = []
            out.reserveCapacity(count)
            for i in 0..<count { out.append(Self.decodeInt(p, i * size, type: entry.type, littleEndian: le)) }
            return out
        }
    }

    @inline(__always)
    private static func decodeInt(_ p: UnsafePointer<UInt8>, _ at: Int, type: UInt16, littleEndian: Bool) -> Int {
        switch type {
        case 1, 7: return Int(p[at])
        case 6: return Int(Int8(bitPattern: p[at]))
        case 3: return Int(uint16(p, at, littleEndian: littleEndian))
        case 8: return Int(Int16(bitPattern: uint16(p, at, littleEndian: littleEndian)))
        case 4, 13: return Int(uint32(p, at, littleEndian: littleEndian))
        case 9: return Int(Int32(bitPattern: uint32(p, at, littleEndian: littleEndian)))
        default:
            let numerator = Double(uint32(p, at, littleEndian: littleEndian))
            let denominator = Double(uint32(p, at + 4, littleEndian: littleEndian))
            return denominator == 0 ? 0 : Int((numerator / denominator).rounded())
        }
    }

    func string(_ entry: Entry) throws -> String {
        guard entry.type == 2 else { return "" }
        let count = Int(entry.count)
        // Use the numeric metadata limit so a string cannot force a large read before its NUL.
        guard count <= 1 << 16 else { return "" }
        func decodeASCII(_ p: UnsafePointer<UInt8>, _ n: Int) -> String {
            var len = 0
            var ascii = true
            while len < n && p[len] != 0 {
                if p[len] >= 0x80 { ascii = false }
                len += 1
            }
            // Past ASCII, `.whitespaces` also holds Unicode's spaces; within it, only the space and the tab.
            guard ascii else {
                return String(decoding: UnsafeBufferPointer(start: p, count: len), as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
            }
            var lo = 0
            while lo < len && (p[lo] == 0x20 || p[lo] == 0x09) { lo += 1 }
            var hi = len
            while hi > lo && (p[hi - 1] == 0x20 || p[hi - 1] == 0x09) { hi -= 1 }
            if lo == hi { return "" }
            return String(decoding: UnsafeBufferPointer(start: p + lo, count: hi - lo), as: UTF8.self)
        }
        if count <= 4 {
            var inline = (entry.b0, entry.b1, entry.b2, entry.b3)
            return withUnsafeBytes(of: &inline) { raw in
                decodeASCII(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count)
            }
        }
        return try withSpan(at: Int(entry.valueField), count: count) { p in
            decodeASCII(p, count)
        }
    }

    @inline(__always)
    static func uint16(_ bytes: UnsafePointer<UInt8>, _ at: Int, littleEndian: Bool) -> UInt16 {
        littleEndian ? UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 : UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1])
    }

    @inline(__always)
    static func uint32(_ bytes: UnsafePointer<UInt8>, _ at: Int, littleEndian: Bool) -> UInt32 {
        let b0 = UInt32(bytes[at]), b1 = UInt32(bytes[at + 1]), b2 = UInt32(bytes[at + 2]), b3 = UInt32(bytes[at + 3])
        return littleEndian ? b0 | b1 << 8 | b2 << 16 | b3 << 24 : b0 << 24 | b1 << 16 | b2 << 8 | b3
    }

    @inline(__always)
    static func uint16(_ bytes: [UInt8], _ at: Int, littleEndian: Bool) -> UInt16 {
        littleEndian ? UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 : UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1])
    }

    @inline(__always)
    static func uint32(_ bytes: [UInt8], _ at: Int, littleEndian: Bool) -> UInt32 {
        let b0 = UInt32(bytes[at]), b1 = UInt32(bytes[at + 1]), b2 = UInt32(bytes[at + 2]), b3 = UInt32(bytes[at + 3])
        return littleEndian ? b0 | b1 << 8 | b2 << 16 | b3 << 24 : b0 << 24 | b1 << 16 | b2 << 8 | b3
    }
}
