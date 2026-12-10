import Foundation

/// Lossless JPEG, the process of ITU-T T.81 Annex H: SOF3, Huffman-coded differences against
/// one of seven predictors, an optional point transform and restart intervals.
///
/// Written from the recommendation for the a7 IV's lossless-compressed L files, which store the
/// Bayer mosaic as tiles of one such stream each (docs/decoder.md). The decoder writes straight
/// into the caller's sample buffer: `Layout` says where each component of each MCU lands, and the
/// predictors read their neighbours back from there, so a tile needs no buffer of its own. It
/// checks everything it reads and never writes outside the area `Layout` gives it.
public enum LosslessJPEG {
    public enum DecodeError: Error, Equatable, CustomStringConvertible {
        case notJPEG
        case truncated
        case unsupported(String)
        case malformed(String)

        public var description: String {
            switch self {
            case .notJPEG: return "not a JPEG stream"
            case .truncated: return "the stream ends before its last sample"
            case .unsupported(let what): return "unsupported lossless JPEG: \(what)"
            case .malformed(let what): return "malformed lossless JPEG: \(what)"
            }
        }
    }

    /// One frame component from SOF3, with the Huffman table the scan gives it.
    public struct Component: Sendable, Equatable {
        public var id: UInt8
        public var horizontalSampling: Int
        public var verticalSampling: Int
        public var table: Int
    }

    /// What a stream says about itself, read up to its scan's first entropy-coded byte.
    public struct Header: Sendable {
        /// Bits per sample, 2 to 16.
        public var precision: Int
        public var lines: Int
        /// Samples per line, which is MCUs per line when every component is sampled 1 by 1.
        public var samplesPerLine: Int
        public var components: [Component]
        /// The predictor, 1 to 7 (Table H.1).
        public var predictor: Int
        public var pointTransform: Int
        /// MCUs per restart interval, 0 for none.
        public var restartInterval: Int
        /// Where the scan's entropy-coded data starts.
        public var scanOffset: Int
        var tables: [HuffmanTable?]
    }

    /// Where the samples go: component `c` of the MCU at (`x`, `y`) is written at
    /// `(y * rowStep + rowOffsets[c]) * pitch + x * columnStep + columnOffsets[c]` from the
    /// destination's origin. A Sony lossless L tile interleaves four components that are the
    /// four corners of a Bayer quad: steps of 2 and offsets (0, 1, 0, 1) and (0, 0, 1, 1).
    public struct Layout: Sendable, Equatable {
        public var columnStep: Int
        public var rowStep: Int
        public var columnOffsets: [Int]
        public var rowOffsets: [Int]

        public init(columnStep: Int, rowStep: Int, columnOffsets: [Int], rowOffsets: [Int]) {
            self.columnStep = columnStep
            self.rowStep = rowStep
            self.columnOffsets = columnOffsets
            self.rowOffsets = rowOffsets
        }

        /// One component, one sample per pixel.
        public static let single = Layout(columnStep: 1, rowStep: 1, columnOffsets: [0], rowOffsets: [0])
        /// Four components, each the corner of a 2 by 2 quad: top-left, top-right, bottom-left,
        /// bottom-right.
        public static let bayerQuad = Layout(columnStep: 2, rowStep: 2, columnOffsets: [0, 1, 0, 1], rowOffsets: [0, 0, 1, 1])

        /// The pixels a stream of `lines` by `samplesPerLine` MCUs covers.
        public func extent(lines: Int, samplesPerLine: Int) -> (width: Int, height: Int) {
            ((samplesPerLine - 1) * columnStep + (columnOffsets.max() ?? 0) + 1,
             (lines - 1) * rowStep + (rowOffsets.max() ?? 0) + 1)
        }
    }

    /// A compact L1-resident combined Huffman lookup table: for every code whose Huffman bits and
    /// extra difference bits fit within `fastBits`, a single lookup yields both the signed difference
    /// (bits 8..31) and total bits consumed (bits 0..6, bit 7 = 0, positive Int8). Codes fitting in
    /// `fastBits` whose extra bits spill store `-codeLen` in bits 0..7 (bit 7 = 1, negative Int8) and
    /// `category` in bits 8..15. Entries with low byte `0x80` (bit 7 = 1, Int8 == -128) fall back to
    /// canonical decoding for lengths > `fastBits` or invalid codes.
    final class HuffmanTable: @unchecked Sendable {
        static let fastBits = 14
        static let fastSize = 1 << fastBits
        static let fastShift = UInt64(64 - fastBits)
        static let longSentinel: Int32 = 0x80

        let fast: UnsafeMutablePointer<Int32>
        let minCode: [Int32]
        let maxCode: [Int32]
        let valOffset: [Int32]
        let symbols: [UInt8]

        /// From DHT's 16 code counts and its symbols, the canonical codes of T.81 Annex C.
        init(counts: UnsafePointer<UInt8>, symbols: UnsafePointer<UInt8>, symbolCount: Int) throws {
            fast = .allocate(capacity: Self.fastSize)
            fast.initialize(repeating: Self.longSentinel, count: Self.fastSize)
            var minC = [Int32](repeating: 0, count: 17)
            var maxC = [Int32](repeating: -1, count: 17)
            var valO = [Int32](repeating: 0, count: 17)
            var syms = [UInt8](repeating: 0, count: symbolCount)
            for i in 0..<symbolCount { syms[i] = symbols[i] }

            var code = 0
            var k = 0
            for length in 1...16 {
                let count = Int(counts[length - 1])
                if count > 0 {
                    minC[length] = Int32(code)
                    valO[length] = Int32(k - code)
                }
                for _ in 0..<count {
                    // A code that does not fit in `length` bits means the counts are not a prefix code.
                    guard code < 1 << length else {
                        fast.deallocate()
                        throw DecodeError.malformed("Huffman counts overflow")
                    }
                    let sym = Int(syms[k])
                    if length <= Self.fastBits {
                        let extra = (sym == 0 || sym == 16) ? 0 : sym
                        let total = length + extra
                        if total <= Self.fastBits {
                            if sym == 0 {
                                let first = code << (Self.fastBits - length)
                                let span = 1 << (Self.fastBits - length)
                                (fast + first).update(repeating: Int32(length), count: span)
                            } else if sym == 16 {
                                let first = code << (Self.fastBits - length)
                                let span = 1 << (Self.fastBits - length)
                                let entry = (Int32(32768) &<< 8) | Int32(length)
                                (fast + first).update(repeating: entry, count: span)
                            } else {
                                let half = 1 << (sym - 1)
                                let full = 1 << sym
                                let span = 1 << (Self.fastBits - total)
                                let codeBase = code << (Self.fastBits - length)
                                let shift = Self.fastBits - total
                                for bits in 0..<full {
                                    let diff = bits < half ? bits - full + 1 : bits
                                    let entry = (Int32(diff) &<< 8) | Int32(total)
                                    let first = codeBase | (bits << shift)
                                    (fast + first).update(repeating: entry, count: span)
                                }
                            }
                        } else {
                            let first = code << (Self.fastBits - length)
                            let span = 1 << (Self.fastBits - length)
                            let entry = (Int32(sym) << 8) | Int32(UInt8(bitPattern: Int8(-length)))
                            (fast + first).update(repeating: entry, count: span)
                        }
                    }
                    code += 1
                    k += 1
                }
                if count > 0 {
                    maxC[length] = Int32(code - 1)
                }
                code <<= 1
            }
            self.minCode = minC
            self.maxCode = maxC
            self.valOffset = valO
            self.symbols = syms
        }

        deinit { fast.deallocate() }
    }

    /// Cached parsed DHT entries from an earlier tile, keyed by raw DHT table bytes inside the same file buffer.
    struct DHTCache: @unchecked Sendable {
        struct Entry {
            let base: UnsafePointer<UInt8>
            let count: Int
            let table: HuffmanTable
        }
        var t0: Entry?
        var t1: Entry?
        var t2: Entry?
        var t3: Entry?

        @inline(__always)
        func match(destination: Int, bytes: UnsafePointer<UInt8>, count: Int) -> HuffmanTable? {
            let entry: Entry?
            switch destination {
            case 0: entry = t0
            case 1: entry = t1
            case 2: entry = t2
            default: entry = t3
            }
            guard let entry, entry.count == count, memcmp(entry.base, bytes, count) == 0 else { return nil }
            return entry.table
        }

        mutating func store(destination: Int, base: UnsafePointer<UInt8>, count: Int, table: HuffmanTable) {
            let entry = Entry(base: base, count: count, table: table)
            switch destination {
            case 0: t0 = entry
            case 1: t1 = entry
            case 2: t2 = entry
            default: t3 = entry
            }
        }
    }

    /// Pre-parses the DHT tables of one tile so subsequent tiles with identical DHT bytes share them.
    static func parseDHTCache(_ bytes: UnsafeRawBufferPointer) -> DHTCache? {
        let n = bytes.count
        guard n >= 4, let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
              base[0] == 0xFF, base[1] == 0xD8 else { return nil }
        var cache = DHTCache()
        var found = false
        var i = 2
        while i + 1 < n {
            guard base[i] == 0xFF else { return nil }
            let marker = base[i + 1]
            if marker == 0xFF { i += 1; continue }
            guard i + 3 < n else { return nil }
            let length = Int(base[i + 2]) << 8 | Int(base[i + 3])
            guard length >= 2, i + 2 + length <= n else { return nil }
            let segment = i + 4
            let segmentEnd = i + 2 + length
            if marker == 0xC4 {
                var k = segment
                while k < segmentEnd {
                    guard k + 17 <= segmentEnd else { return nil }
                    let tableClass = Int(base[k] >> 4), destination = Int(base[k] & 15)
                    guard tableClass == 0, destination < 4 else { return nil }
                    var total = 0
                    for j in 0..<16 { total += Int(base[k + 1 + j]) }
                    guard total <= 256, k + 17 + total <= segmentEnd else { return nil }
                    for j in 0..<total {
                        guard base[k + 17 + j] <= 16 else { return nil }
                    }
                    guard let table = try? HuffmanTable(counts: base + k + 1, symbols: base + k + 17, symbolCount: total) else { return nil }
                    cache.store(destination: destination, base: base + k, count: 17 + total, table: table)
                    found = true
                    k += 17 + total
                }
            } else if marker == 0xDA || marker == 0xD9 {
                break
            }
            i = segmentEnd
        }
        return found ? cache : nil
    }

    /// Reads the markers up to the scan: SOI, DHT, SOF3, DRI and SOS, skipping APPn and COM.
    public static func header(_ bytes: UnsafeRawBufferPointer) throws -> Header {
        let n = bytes.count
        guard n >= 4, let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
              base[0] == 0xFF, base[1] == 0xD8 else { throw DecodeError.notJPEG }
        var tables = [HuffmanTable?](repeating: nil, count: 4)
        var frame: (precision: Int, lines: Int, samples: Int, components: [Component])?
        var restartInterval = 0
        var i = 2
        while true {
            // Markers may be preceded by any number of 0xFF fill bytes (B.1.1.2).
            guard i + 1 < n else { throw DecodeError.truncated }
            guard base[i] == 0xFF else { throw DecodeError.malformed("expected a marker at byte \(i)") }
            let marker = base[i + 1]
            if marker == 0xFF { i += 1; continue }
            guard i + 3 < n else { throw DecodeError.truncated }
            let length = Int(base[i + 2]) << 8 | Int(base[i + 3])
            guard length >= 2, i + 2 + length <= n else { throw DecodeError.truncated }
            let segment = i + 4
            let segmentEnd = i + 2 + length
            switch marker {
            case 0xC4:  // DHT
                var k = segment
                while k < segmentEnd {
                    guard k + 17 <= segmentEnd else { throw DecodeError.malformed("short DHT") }
                    let tableClass = Int(base[k] >> 4), destination = Int(base[k] & 15)
                    guard tableClass == 0, destination < 4 else { throw DecodeError.malformed("DHT class \(tableClass) destination \(destination)") }
                    var total = 0
                    for j in 0..<16 { total += Int(base[k + 1 + j]) }
                    guard total <= 256, k + 17 + total <= segmentEnd else { throw DecodeError.malformed("DHT symbols overrun") }
                    // A lossless difference category is 0 to 16 (Table H.2).
                    for j in 0..<total {
                        guard base[k + 17 + j] <= 16 else { throw DecodeError.malformed("difference category above 16") }
                    }
                    tables[destination] = try HuffmanTable(counts: base + k + 1, symbols: base + k + 17, symbolCount: total)
                    k += 17 + total
                }
            case 0xC3:  // SOF3, lossless, Huffman
                guard length >= 8 else { throw DecodeError.malformed("short SOF3") }
                let precision = Int(base[segment])
                let lines = Int(base[segment + 1]) << 8 | Int(base[segment + 2])
                let samples = Int(base[segment + 3]) << 8 | Int(base[segment + 4])
                let count = Int(base[segment + 5])
                guard (2...16).contains(precision) else { throw DecodeError.unsupported("precision \(precision)") }
                guard lines > 0, samples > 0 else { throw DecodeError.unsupported("a frame of \(samples) by \(lines)") }
                guard (1...4).contains(count), length == 8 + 3 * count else { throw DecodeError.malformed("SOF3 with \(count) components") }
                var components: [Component] = []
                components.reserveCapacity(count)
                for c in 0..<count {
                    let cBase = segment + 6 + 3 * c
                    let sampling = base[cBase + 1]
                    let h = Int(sampling >> 4), v = Int(sampling & 15)
                    guard h == 1, v == 1 else { throw DecodeError.unsupported("component sampling \(h) by \(v)") }
                    components.append(Component(id: base[cBase], horizontalSampling: h, verticalSampling: v, table: -1))
                }
                frame = (precision, lines, samples, components)
            case 0xDD:  // DRI
                guard length == 4 else { throw DecodeError.malformed("DRI length \(length)") }
                restartInterval = Int(base[segment]) << 8 | Int(base[segment + 1])
            case 0xDA:  // SOS
                guard var frame else { throw DecodeError.malformed("SOS before SOF3") }
                // One component at least: the count, its selector and table, and three bytes.
                guard length >= 8 else { throw DecodeError.malformed("SOS length \(length)") }
                let count = Int(base[segment])
                guard count == frame.components.count, length == 6 + 2 * count else {
                    throw DecodeError.unsupported("a scan of \(count) of \(frame.components.count) components")
                }
                for c in 0..<count {
                    let id = base[segment + 1 + 2 * c]
                    let table = Int(base[segment + 2 + 2 * c] >> 4)
                    guard let index = frame.components.firstIndex(where: { $0.id == id }), index == c else {
                        throw DecodeError.unsupported("scan components out of frame order")
                    }
                    guard table < 4, tables[table] != nil else { throw DecodeError.malformed("component \(c) has no Huffman table") }
                    frame.components[c].table = table
                }
                let predictor = Int(base[segment + 1 + 2 * count])
                let pointTransform = Int(base[segment + 3 + 2 * count] & 15)
                guard (1...7).contains(predictor) else { throw DecodeError.unsupported("predictor \(predictor)") }
                guard pointTransform < frame.precision else { throw DecodeError.malformed("point transform \(pointTransform)") }
                if restartInterval > 0, restartInterval % frame.samples != 0 {
                    throw DecodeError.unsupported("a restart interval of \(restartInterval) MCUs in lines of \(frame.samples)")
                }
                return Header(precision: frame.precision, lines: frame.lines, samplesPerLine: frame.samples,
                              components: frame.components, predictor: predictor, pointTransform: pointTransform,
                              restartInterval: restartInterval, scanOffset: segmentEnd, tables: tables)
            case 0xC0...0xCF where marker != 0xC8 && marker != 0xCC:
                throw DecodeError.unsupported(String(format: "SOF%d", Int(marker) - 0xC0))
            case 0xD9:
                throw DecodeError.malformed("EOI before the scan")
            default:
                break  // APPn, COM, DQT and the like carry nothing a lossless scan needs
            }
            i = segmentEnd
        }
    }

    /// Validated fast-path header metadata for a 4-component Bayer quad predictor-1 tile sharing one DHT table.
    struct FastTileInfo: @unchecked Sendable {
        let scanOffset: Int
        let end: Int
        let precision: Int
        let lines: Int
        let samplesPerLine: Int
        let table: HuffmanTable
    }

    /// Whether the four component IDs of a frame differ: a scan names each by its ID, so a repeated
    /// one is a scan out of the frame's order, as `header` finds it.
    @inline(__always)
    static func distinct(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
        a != b && a != c && a != d && b != c && b != d && c != d
    }

    /// Zero-allocation header parser for the 4-way interleaved Bayer quad fast path.
    /// Returns `nil` if the tile uses multiple tables or a table other than `cachedDHT`'s, predictor != 1, pointTransform != 0,
    /// restartInterval != 0, or fails validation (caller falls back to `decodeBayerQuadTile` for
    /// full decoding or exact error reporting).
    static func parseFastBayerQuadTile(_ bytes: UnsafeRawBufferPointer, cachedDHT: DHTCache?,
                                       tileWidth: Int, tileHeight: Int) -> FastTileInfo? {
        let n = bytes.count
        guard n >= 4, let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
              base[0] == 0xFF, base[1] == 0xD8 else { return nil }
        var t0: HuffmanTable? = nil
        var t1: HuffmanTable? = nil
        var t2: HuffmanTable? = nil
        var t3: HuffmanTable? = nil
        var hasFrame = false
        var precision = 0, lines = 0, samples = 0, componentCount = 0
        var id0: UInt8 = 0, id1: UInt8 = 0, id2: UInt8 = 0, id3: UInt8 = 0
        var restartInterval = 0
        var i = 2
        while true {
            guard i + 1 < n, base[i] == 0xFF else { return nil }
            let marker = base[i + 1]
            if marker == 0xFF { i += 1; continue }
            guard i + 3 < n else { return nil }
            let length = Int(base[i + 2]) << 8 | Int(base[i + 3])
            guard length >= 2, i + 2 + length <= n else { return nil }
            let segment = i + 4
            let segmentEnd = i + 2 + length
            switch marker {
            case 0xC4:
                var k = segment
                while k < segmentEnd {
                    guard k + 17 <= segmentEnd else { return nil }
                    let tableClass = Int(base[k] >> 4), destinationIdx = Int(base[k] & 15)
                    guard tableClass == 0, destinationIdx < 4 else { return nil }
                    var total = 0
                    for j in 0..<16 { total += Int(base[k + 1 + j]) }
                    guard total <= 256, k + 17 + total <= segmentEnd else { return nil }
                    // Four tiles decode together only on one shared table, the cached one; a table
                    // built here could never be shared, so the tile goes to the decoder that builds it.
                    guard let table = cachedDHT?.match(destination: destinationIdx, bytes: base + k, count: 17 + total) else { return nil }
                    switch destinationIdx {
                    case 0: t0 = table
                    case 1: t1 = table
                    case 2: t2 = table
                    default: t3 = table
                    }
                    k += 17 + total
                }
            case 0xC3:
                guard length >= 8 else { return nil }
                precision = Int(base[segment])
                lines = Int(base[segment + 1]) << 8 | Int(base[segment + 2])
                samples = Int(base[segment + 3]) << 8 | Int(base[segment + 4])
                componentCount = Int(base[segment + 5])
                guard (2...16).contains(precision), lines > 0, samples > 0, samples <= 1024,
                      componentCount == 4, length == 20 else { return nil }
                for c in 0..<4 {
                    let cBase = segment + 6 + 3 * c
                    guard base[cBase + 1] == 0x11 else { return nil }
                    switch c {
                    case 0: id0 = base[cBase]
                    case 1: id1 = base[cBase]
                    case 2: id2 = base[cBase]
                    default: id3 = base[cBase]
                    }
                }
                hasFrame = true
            case 0xDD:
                guard length == 4 else { return nil }
                restartInterval = Int(base[segment]) << 8 | Int(base[segment + 1])
            case 0xDA:
                guard hasFrame, length == 14, base[segment] == 4,
                      samples * 2 == tileWidth, lines * 2 == tileHeight,
                      base[segment + 1] == id0, base[segment + 3] == id1,
                      base[segment + 5] == id2, base[segment + 7] == id3,
                      Self.distinct(id0, id1, id2, id3) else { return nil }
                let idx0 = Int(base[segment + 2] >> 4)
                guard idx0 == Int(base[segment + 4] >> 4),
                      idx0 == Int(base[segment + 6] >> 4),
                      idx0 == Int(base[segment + 8] >> 4) else { return nil }
                let table: HuffmanTable?
                switch idx0 {
                case 0: table = t0
                case 1: table = t1
                case 2: table = t2
                case 3: table = t3
                default: table = nil
                }
                guard let table else { return nil }
                let predictor = Int(base[segment + 9])
                let pointTransform = Int(base[segment + 11] & 15)
                guard predictor == 1, pointTransform == 0, restartInterval == 0 else { return nil }
                return FastTileInfo(scanOffset: segmentEnd, end: n, precision: precision,
                                    lines: lines, samplesPerLine: samples, table: table)
            case 0xC0...0xCF where marker != 0xC8 && marker != 0xCC:
                return nil
            case 0xD9:
                return nil
            default:
                break
            }
            i = segmentEnd
        }
    }

    /// Removes JPEG 0xFF 0x00 byte stuffing from `src[0..<count]` into `out`, stopping at any
    /// marker or EOF, and writes `padBytes` zero bytes after the logical stream so speculative
    /// 8-byte loads throughout a scanline never read out of bounds. Returns logical byte count.
    @inline(__always)
    private static func unstuffScanData(src: UnsafePointer<UInt8>, count: Int,
                                        into out: UnsafeMutablePointer<UInt8>, padBytes: Int) -> Int {
        var i = 0, o = 0
        let limit = count &- 8
        while i <= limit {
            let raw = UnsafeRawPointer(src + i).loadUnaligned(as: UInt64.self)
            if (~raw &- 0x0101_0101_0101_0101) & raw & 0x8080_8080_8080_8080 == 0 {
                UnsafeMutableRawPointer(out + o).storeBytes(of: raw, as: UInt64.self)
                i &+= 8; o &+= 8
                continue
            }
            let b = src[i]
            if b != 0xFF {
                out[o] = b; i &+= 1; o &+= 1
            } else if i &+ 1 < count && src[i &+ 1] == 0 {
                out[o] = 0xFF; i &+= 2; o &+= 1
            } else {
                break
            }
        }
        if i > limit {
            while i < count {
                let b = src[i]
                if b != 0xFF {
                    out[o] = b; i &+= 1; o &+= 1
                } else if i &+ 1 < count && src[i &+ 1] == 0 {
                    out[o] = 0xFF; i &+= 2; o &+= 1
                } else {
                    break
                }
            }
        }
        memset(out + o, 0, padBytes)
        return o
    }

    /// Cold path for one 4-component MCU on an already-unstuffed byte buffer.
    @inline(never)
    private static func decodeUnstuffedMCUSlow(ptr: UnsafePointer<UInt8>, bitPos: Int, table: HuffmanTable)
        -> (d0: Int, d1: Int, d2: Int, d3: Int, bitPos: Int, invalid: Bool) {
        let fast = UnsafePointer(table.fast)
        var cur = bitPos
        var invalid = false
        @inline(__always)
        func one() -> Int {
            let raw = UnsafeRawPointer(ptr + (cur >> 3)).loadUnaligned(as: UInt64.self)
            let buf = UInt64(bigEndian: raw) &<< UInt64(cur & 7)
            let entry = fast[Int(truncatingIfNeeded: buf &>> HuffmanTable.fastShift)]
            let n = Int(Int8(truncatingIfNeeded: entry))
            if n > 0 {
                cur &+= n
                return Int(entry >> 8)
            }
            if n != -128 {
                let codeLen = -n
                let category = Int((entry >> 8) & 0xFF)
                let bits = Int(truncatingIfNeeded: (buf &<< UInt64(codeLen)) &>> UInt64(64 &- category))
                cur &+= codeLen &+ category
                return bits < (1 &<< (category &- 1)) ? bits &- (1 &<< category) &+ 1 : bits
            }
            for len in (HuffmanTable.fastBits + 1)...16 {
                let prefix = Int32(truncatingIfNeeded: buf &>> UInt64(64 &- len))
                if prefix <= table.maxCode[len] && prefix >= table.minCode[len] {
                    let category = Int(table.symbols[Int(table.valOffset[len] &+ prefix)])
                    cur &+= len
                    if category == 0 { return 0 }
                    if category == 16 { return 32768 }
                    let bits = Int(truncatingIfNeeded: (buf &<< UInt64(len)) &>> UInt64(64 &- category))
                    cur &+= category
                    return bits < (1 &<< (category &- 1)) ? bits &- (1 &<< category) &+ 1 : bits
                }
            }
            invalid = true
            return 0
        }
        let d0 = one(), d1 = one(), d2 = one(), d3 = one()
        return (d0, d1, d2, d3, cur, invalid)
    }

    /// Decodes 4 independent Bayer-quad predictor-1 tiles simultaneously on one CPU core,
    /// interleaving their table lookups to hide L1D load latency and eliminate per-MCU 0xFF checks.
    /// Returns `true` on success; returns `false` if any tile overran or had an invalid code
    /// (caller re-decodes those 4 tiles individually to produce exact per-tile error reporting).
    static func decodeBayerQuadP1Quad(
        src0: UnsafePointer<UInt8>, len0: Int, dst0: UnsafeMutablePointer<UInt16>,
        src1: UnsafePointer<UInt8>, len1: Int, dst1: UnsafeMutablePointer<UInt16>,
        src2: UnsafePointer<UInt8>, len2: Int, dst2: UnsafeMutablePointer<UInt16>,
        src3: UnsafePointer<UInt8>, len3: Int, dst3: UnsafeMutablePointer<UInt16>,
        sc0: UnsafeMutablePointer<UInt8>, sc1: UnsafeMutablePointer<UInt8>,
        sc2: UnsafeMutablePointer<UInt8>, sc3: UnsafeMutablePointer<UInt8>,
        precision: Int, lines: Int, samplesPerLine: Int,
        table: HuffmanTable, pitch: Int
    ) -> Bool {
        let padBytes = samplesPerLine * 16 + 32
        let m0 = unstuffScanData(src: src0, count: len0, into: sc0, padBytes: padBytes) &<< 3
        let m1 = unstuffScanData(src: src1, count: len1, into: sc1, padBytes: padBytes) &<< 3
        let m2 = unstuffScanData(src: src2, count: len2, into: sc2, padBytes: padBytes) &<< 3
        let m3 = unstuffScanData(src: src3, count: len3, into: sc3, padBytes: padBytes) &<< 3
        let pA = UnsafePointer(sc0), pB = UnsafePointer(sc1), pC = UnsafePointer(sc2), pD = UnsafePointer(sc3)
        let fast = UnsafePointer(table.fast)
        let fastShift = HuffmanTable.fastShift
        let up = 2 &* pitch
        let initial = 1 << (precision - 1)
        var bA = 0, bB = 0, bC = 0, bD = 0
        var pa0 = initial, pa1 = initial, pa2 = initial, pa3 = initial
        var pb0 = initial, pb1 = initial, pb2 = initial, pb3 = initial
        var pc0 = initial, pc1 = initial, pc2 = initial, pc3 = initial
        var pd0 = initial, pd1 = initial, pd2 = initial, pd3 = initial

        for y in 0..<lines {
            let sa = decodeUnstuffedMCUSlow(ptr: pA, bitPos: bA, table: table)
            let sb = decodeUnstuffedMCUSlow(ptr: pB, bitPos: bB, table: table)
            let sc = decodeUnstuffedMCUSlow(ptr: pC, bitPos: bC, table: table)
            let sd = decodeUnstuffedMCUSlow(ptr: pD, bitPos: bD, table: table)
            if sa.invalid || sb.invalid || sc.invalid || sd.invalid { return false }
            bA = sa.bitPos; bB = sb.bitPos; bC = sc.bitPos; bD = sd.bitPos
            var a0 = (pa0 &+ sa.d0) & 0xFFFF, a1 = (pa1 &+ sa.d1) & 0xFFFF, a2 = (pa2 &+ sa.d2) & 0xFFFF, a3 = (pa3 &+ sa.d3) & 0xFFFF
            var b0 = (pb0 &+ sb.d0) & 0xFFFF, b1 = (pb1 &+ sb.d1) & 0xFFFF, b2 = (pb2 &+ sb.d2) & 0xFFFF, b3 = (pb3 &+ sb.d3) & 0xFFFF
            var c0 = (pc0 &+ sc.d0) & 0xFFFF, c1 = (pc1 &+ sc.d1) & 0xFFFF, c2 = (pc2 &+ sc.d2) & 0xFFFF, c3 = (pc3 &+ sc.d3) & 0xFFFF
            var d0 = (pd0 &+ sd.d0) & 0xFFFF, d1 = (pd1 &+ sd.d1) & 0xFFFF, d2 = (pd2 &+ sd.d2) & 0xFFFF, d3 = (pd3 &+ sd.d3) & 0xFFFF
            pa0 = a0; pa1 = a1; pa2 = a2; pa3 = a3
            pb0 = b0; pb1 = b1; pb2 = b2; pb3 = b3
            pc0 = c0; pc1 = c1; pc2 = c2; pc3 = c3
            pd0 = d0; pd1 = d1; pd2 = d2; pd3 = d3

            let yOff = y &* up
            let ra0 = PackedQuadRow(dst0 + yOff)
            let ra1 = PackedQuadRow(dst0 + yOff + pitch)
            let rb0 = PackedQuadRow(dst1 + yOff)
            let rb1 = PackedQuadRow(dst1 + yOff + pitch)
            let rc0 = PackedQuadRow(dst2 + yOff)
            let rc1 = PackedQuadRow(dst2 + yOff + pitch)
            let rd0 = PackedQuadRow(dst3 + yOff)
            let rd1 = PackedQuadRow(dst3 + yOff + pitch)
            ra0[0] = UInt32(truncatingIfNeeded: a0) | (UInt32(truncatingIfNeeded: a1) &<< 16)
            ra1[0] = UInt32(truncatingIfNeeded: a2) | (UInt32(truncatingIfNeeded: a3) &<< 16)
            rb0[0] = UInt32(truncatingIfNeeded: b0) | (UInt32(truncatingIfNeeded: b1) &<< 16)
            rb1[0] = UInt32(truncatingIfNeeded: b2) | (UInt32(truncatingIfNeeded: b3) &<< 16)
            rc0[0] = UInt32(truncatingIfNeeded: c0) | (UInt32(truncatingIfNeeded: c1) &<< 16)
            rc1[0] = UInt32(truncatingIfNeeded: c2) | (UInt32(truncatingIfNeeded: c3) &<< 16)
            rd0[0] = UInt32(truncatingIfNeeded: d0) | (UInt32(truncatingIfNeeded: d1) &<< 16)
            rd1[0] = UInt32(truncatingIfNeeded: d2) | (UInt32(truncatingIfNeeded: d3) &<< 16)

            for x in 1..<samplesPerLine {
                let wA = UInt64(bigEndian: UnsafeRawPointer(pA + (bA >> 3)).loadUnaligned(as: UInt64.self)) &<< UInt64(bA & 7)
                let wB = UInt64(bigEndian: UnsafeRawPointer(pB + (bB >> 3)).loadUnaligned(as: UInt64.self)) &<< UInt64(bB & 7)
                let wC = UInt64(bigEndian: UnsafeRawPointer(pC + (bC >> 3)).loadUnaligned(as: UInt64.self)) &<< UInt64(bC & 7)
                let wD = UInt64(bigEndian: UnsafeRawPointer(pD + (bD >> 3)).loadUnaligned(as: UInt64.self)) &<< UInt64(bD & 7)

                let ea0 = fast[Int(truncatingIfNeeded: wA &>> fastShift)]
                let eb0 = fast[Int(truncatingIfNeeded: wB &>> fastShift)]
                let ec0 = fast[Int(truncatingIfNeeded: wC &>> fastShift)]
                let ed0 = fast[Int(truncatingIfNeeded: wD &>> fastShift)]
                let wa1 = wA &<< UInt64(truncatingIfNeeded: ea0)
                let wb1 = wB &<< UInt64(truncatingIfNeeded: eb0)
                let wc1 = wC &<< UInt64(truncatingIfNeeded: ec0)
                let wd1 = wD &<< UInt64(truncatingIfNeeded: ed0)

                let ea1 = fast[Int(truncatingIfNeeded: wa1 &>> fastShift)]
                let eb1 = fast[Int(truncatingIfNeeded: wb1 &>> fastShift)]
                let ec1 = fast[Int(truncatingIfNeeded: wc1 &>> fastShift)]
                let ed1 = fast[Int(truncatingIfNeeded: wd1 &>> fastShift)]
                let wa2 = wa1 &<< UInt64(truncatingIfNeeded: ea1)
                let wb2 = wb1 &<< UInt64(truncatingIfNeeded: eb1)
                let wc2 = wc1 &<< UInt64(truncatingIfNeeded: ec1)
                let wd2 = wd1 &<< UInt64(truncatingIfNeeded: ed1)

                let ea2 = fast[Int(truncatingIfNeeded: wa2 &>> fastShift)]
                let eb2 = fast[Int(truncatingIfNeeded: wb2 &>> fastShift)]
                let ec2 = fast[Int(truncatingIfNeeded: wc2 &>> fastShift)]
                let ed2 = fast[Int(truncatingIfNeeded: wd2 &>> fastShift)]
                let wa3 = wa2 &<< UInt64(truncatingIfNeeded: ea2)
                let wb3 = wb2 &<< UInt64(truncatingIfNeeded: eb2)
                let wc3 = wc2 &<< UInt64(truncatingIfNeeded: ec2)
                let wd3 = wd2 &<< UInt64(truncatingIfNeeded: ed2)

                let ea3 = fast[Int(truncatingIfNeeded: wa3 &>> fastShift)]
                let eb3 = fast[Int(truncatingIfNeeded: wb3 &>> fastShift)]
                let ec3 = fast[Int(truncatingIfNeeded: wc3 &>> fastShift)]
                let ed3 = fast[Int(truncatingIfNeeded: wd3 &>> fastShift)]

                if ((ea0 | ea1 | ea2 | ea3) & 0x80) == 0 {
                    bA &+= (Int(ea0 & 0x7F) &+ Int(ea1 & 0x7F)) &+ (Int(ea2 & 0x7F) &+ Int(ea3 & 0x7F))
                    a0 &+= Int(ea0 >> 8); a1 &+= Int(ea1 >> 8); a2 &+= Int(ea2 >> 8); a3 &+= Int(ea3 >> 8)
                } else {
                    let s = decodeUnstuffedMCUSlow(ptr: pA, bitPos: bA, table: table)
                    if s.invalid { return false }
                    bA = s.bitPos; a0 &+= s.d0; a1 &+= s.d1; a2 &+= s.d2; a3 &+= s.d3
                }
                if ((eb0 | eb1 | eb2 | eb3) & 0x80) == 0 {
                    bB &+= (Int(eb0 & 0x7F) &+ Int(eb1 & 0x7F)) &+ (Int(eb2 & 0x7F) &+ Int(eb3 & 0x7F))
                    b0 &+= Int(eb0 >> 8); b1 &+= Int(eb1 >> 8); b2 &+= Int(eb2 >> 8); b3 &+= Int(eb3 >> 8)
                } else {
                    let s = decodeUnstuffedMCUSlow(ptr: pB, bitPos: bB, table: table)
                    if s.invalid { return false }
                    bB = s.bitPos; b0 &+= s.d0; b1 &+= s.d1; b2 &+= s.d2; b3 &+= s.d3
                }
                if ((ec0 | ec1 | ec2 | ec3) & 0x80) == 0 {
                    bC &+= (Int(ec0 & 0x7F) &+ Int(ec1 & 0x7F)) &+ (Int(ec2 & 0x7F) &+ Int(ec3 & 0x7F))
                    c0 &+= Int(ec0 >> 8); c1 &+= Int(ec1 >> 8); c2 &+= Int(ec2 >> 8); c3 &+= Int(ec3 >> 8)
                } else {
                    let s = decodeUnstuffedMCUSlow(ptr: pC, bitPos: bC, table: table)
                    if s.invalid { return false }
                    bC = s.bitPos; c0 &+= s.d0; c1 &+= s.d1; c2 &+= s.d2; c3 &+= s.d3
                }
                if ((ed0 | ed1 | ed2 | ed3) & 0x80) == 0 {
                    bD &+= (Int(ed0 & 0x7F) &+ Int(ed1 & 0x7F)) &+ (Int(ed2 & 0x7F) &+ Int(ed3 & 0x7F))
                    d0 &+= Int(ed0 >> 8); d1 &+= Int(ed1 >> 8); d2 &+= Int(ed2 >> 8); d3 &+= Int(ed3 >> 8)
                } else {
                    let s = decodeUnstuffedMCUSlow(ptr: pD, bitPos: bD, table: table)
                    if s.invalid { return false }
                    bD = s.bitPos; d0 &+= s.d0; d1 &+= s.d1; d2 &+= s.d2; d3 &+= s.d3
                }
                ra0[x] = UInt32(truncatingIfNeeded: a0 & 0xFFFF) | (UInt32(truncatingIfNeeded: a1 & 0xFFFF) &<< 16)
                ra1[x] = UInt32(truncatingIfNeeded: a2 & 0xFFFF) | (UInt32(truncatingIfNeeded: a3 & 0xFFFF) &<< 16)
                rb0[x] = UInt32(truncatingIfNeeded: b0 & 0xFFFF) | (UInt32(truncatingIfNeeded: b1 & 0xFFFF) &<< 16)
                rb1[x] = UInt32(truncatingIfNeeded: b2 & 0xFFFF) | (UInt32(truncatingIfNeeded: b3 & 0xFFFF) &<< 16)
                rc0[x] = UInt32(truncatingIfNeeded: c0 & 0xFFFF) | (UInt32(truncatingIfNeeded: c1 & 0xFFFF) &<< 16)
                rc1[x] = UInt32(truncatingIfNeeded: c2 & 0xFFFF) | (UInt32(truncatingIfNeeded: c3 & 0xFFFF) &<< 16)
                rd0[x] = UInt32(truncatingIfNeeded: d0 & 0xFFFF) | (UInt32(truncatingIfNeeded: d1 & 0xFFFF) &<< 16)
                rd1[x] = UInt32(truncatingIfNeeded: d2 & 0xFFFF) | (UInt32(truncatingIfNeeded: d3 & 0xFFFF) &<< 16)
            }
            if bA > m0 || bB > m1 || bC > m2 || bD > m3 { return false }
        }
        return true
    }

    /// Zero-allocation fast path for 4-component Bayer quad tiles (Sony lossless L), sharing parsed
    /// DHT tables across tiles when their bytes match. Falls back to the general decoder for
    /// non-predictor-1, point-transformed, or restart-interval tiles.
    static func decodeBayerQuadTile(_ bytes: UnsafeRawBufferPointer, cachedDHT: DHTCache?,
                                    into destination: UnsafeMutablePointer<UInt16>, pitch: Int,
                                    tileWidth: Int, tileHeight: Int) throws {
        let n = bytes.count
        guard n >= 4, let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
              base[0] == 0xFF, base[1] == 0xD8 else { throw DecodeError.notJPEG }
        var t0: HuffmanTable? = nil
        var t1: HuffmanTable? = nil
        var t2: HuffmanTable? = nil
        var t3: HuffmanTable? = nil
        var hasFrame = false
        var precision = 0, lines = 0, samples = 0, componentCount = 0
        var id0: UInt8 = 0, id1: UInt8 = 0, id2: UInt8 = 0, id3: UInt8 = 0
        var restartInterval = 0
        var i = 2
        while true {
            guard i + 1 < n else { throw DecodeError.truncated }
            guard base[i] == 0xFF else { throw DecodeError.malformed("expected a marker at byte \(i)") }
            let marker = base[i + 1]
            if marker == 0xFF { i += 1; continue }
            guard i + 3 < n else { throw DecodeError.truncated }
            let length = Int(base[i + 2]) << 8 | Int(base[i + 3])
            guard length >= 2, i + 2 + length <= n else { throw DecodeError.truncated }
            let segment = i + 4
            let segmentEnd = i + 2 + length
            switch marker {
            case 0xC4:
                var k = segment
                while k < segmentEnd {
                    guard k + 17 <= segmentEnd else { throw DecodeError.malformed("short DHT") }
                    let tableClass = Int(base[k] >> 4), destinationIdx = Int(base[k] & 15)
                    guard tableClass == 0, destinationIdx < 4 else {
                        throw DecodeError.malformed("DHT class \(tableClass) destination \(destinationIdx)")
                    }
                    var total = 0
                    for j in 0..<16 { total += Int(base[k + 1 + j]) }
                    guard total <= 256, k + 17 + total <= segmentEnd else { throw DecodeError.malformed("DHT symbols overrun") }
                    let table: HuffmanTable
                    if let cached = cachedDHT?.match(destination: destinationIdx, bytes: base + k, count: 17 + total) {
                        table = cached
                    } else {
                        for j in 0..<total {
                            guard base[k + 17 + j] <= 16 else { throw DecodeError.malformed("difference category above 16") }
                        }
                        table = try HuffmanTable(counts: base + k + 1, symbols: base + k + 17, symbolCount: total)
                    }
                    switch destinationIdx {
                    case 0: t0 = table
                    case 1: t1 = table
                    case 2: t2 = table
                    default: t3 = table
                    }
                    k += 17 + total
                }
            case 0xC3:
                guard length >= 8 else { throw DecodeError.malformed("short SOF3") }
                precision = Int(base[segment])
                lines = Int(base[segment + 1]) << 8 | Int(base[segment + 2])
                samples = Int(base[segment + 3]) << 8 | Int(base[segment + 4])
                componentCount = Int(base[segment + 5])
                guard (2...16).contains(precision) else { throw DecodeError.unsupported("precision \(precision)") }
                guard lines > 0, samples > 0 else { throw DecodeError.unsupported("a frame of \(samples) by \(lines)") }
                guard (1...4).contains(componentCount), length == 8 + 3 * componentCount else {
                    throw DecodeError.malformed("SOF3 with \(componentCount) components")
                }
                for c in 0..<componentCount {
                    let cBase = segment + 6 + 3 * c
                    let sampling = base[cBase + 1]
                    let h = Int(sampling >> 4), v = Int(sampling & 15)
                    guard h == 1, v == 1 else { throw DecodeError.unsupported("component sampling \(h) by \(v)") }
                    switch c {
                    case 0: id0 = base[cBase]
                    case 1: id1 = base[cBase]
                    case 2: id2 = base[cBase]
                    default: id3 = base[cBase]
                    }
                }
                hasFrame = true
            case 0xDD:
                guard length == 4 else { throw DecodeError.malformed("DRI length \(length)") }
                restartInterval = Int(base[segment]) << 8 | Int(base[segment + 1])
            case 0xDA:
                guard hasFrame else { throw DecodeError.malformed("SOS before SOF3") }
                guard length >= 8 else { throw DecodeError.malformed("SOS length \(length)") }
                let count = Int(base[segment])
                guard count == componentCount, length == 6 + 2 * count else {
                    throw DecodeError.unsupported("a scan of \(count) of \(componentCount) components")
                }
                guard componentCount == 4, samples * 2 == tileWidth, lines * 2 == tileHeight else {
                    throw DecodeError.unsupported(
                        "a tile of \(componentCount) components, \(samples) by \(lines), in \(tileWidth) by \(tileHeight)")
                }
                guard tileWidth <= pitch else { throw DecodeError.unsupported("a frame wider than its destination") }
                func tableFor(_ idx: Int) -> HuffmanTable? {
                    switch idx {
                    case 0: return t0
                    case 1: return t1
                    case 2: return t2
                    case 3: return t3
                    default: return nil
                    }
                }
                guard base[segment + 1] == id0, base[segment + 3] == id1,
                      base[segment + 5] == id2, base[segment + 7] == id3, distinct(id0, id1, id2, id3) else {
                    throw DecodeError.unsupported("scan components out of frame order")
                }
                guard let ct0 = tableFor(Int(base[segment + 2] >> 4)),
                      let ct1 = tableFor(Int(base[segment + 4] >> 4)),
                      let ct2 = tableFor(Int(base[segment + 6] >> 4)),
                      let ct3 = tableFor(Int(base[segment + 8] >> 4)) else {
                    throw DecodeError.malformed("component has no Huffman table")
                }
                let predictor = Int(base[segment + 9])
                let pointTransform = Int(base[segment + 11] & 15)
                guard (1...7).contains(predictor) else { throw DecodeError.unsupported("predictor \(predictor)") }
                guard pointTransform < precision else { throw DecodeError.malformed("point transform \(pointTransform)") }
                if restartInterval > 0, restartInterval % samples != 0 {
                    throw DecodeError.unsupported("a restart interval of \(restartInterval) MCUs in lines of \(samples)")
                }
                if predictor == 1 && pointTransform == 0 && restartInterval == 0 {
                    try scanBayerQuadP1(base: base, scanOffset: segmentEnd, end: n,
                                        precision: precision, lines: lines, samplesPerLine: samples,
                                        t0: ct0, t1: ct1, t2: ct2, t3: ct3,
                                        into: destination, pitch: pitch)
                    return
                }
                let header = Header(
                    precision: precision, lines: lines, samplesPerLine: samples,
                    components: [
                        Component(id: id0, horizontalSampling: 1, verticalSampling: 1, table: Int(base[segment + 2] >> 4)),
                        Component(id: id1, horizontalSampling: 1, verticalSampling: 1, table: Int(base[segment + 4] >> 4)),
                        Component(id: id2, horizontalSampling: 1, verticalSampling: 1, table: Int(base[segment + 6] >> 4)),
                        Component(id: id3, horizontalSampling: 1, verticalSampling: 1, table: Int(base[segment + 8] >> 4)),
                    ],
                    predictor: predictor, pointTransform: pointTransform, restartInterval: restartInterval,
                    scanOffset: segmentEnd, tables: [t0, t1, t2, t3])
                try decode(bytes, header: header, into: destination, pitch: pitch, layout: .bayerQuad)
                return
            case 0xC0...0xCF where marker != 0xC8 && marker != 0xCC:
                throw DecodeError.unsupported(String(format: "SOF%d", Int(marker) - 0xC0))
            case 0xD9:
                throw DecodeError.malformed("EOI before the scan")
            default:
                break
            }
            i = segmentEnd
        }
    }

    /// Specialized inner loop for 4-component Bayer quad predictor-1 tiles with zero point transform
    /// and no restart intervals: keeps bit-buffer state and all 4 running predictors in local scalar
    /// registers (preventing struct stack-spilling across cold slow-path calls) and shares one table
    /// pointer register when all four components use the same DHT table.
    private static func scanBayerQuadP1(base: UnsafePointer<UInt8>, scanOffset: Int, end: Int,
                                        precision: Int, lines: Int, samplesPerLine: Int,
                                        t0: HuffmanTable, t1: HuffmanTable, t2: HuffmanTable, t3: HuffmanTable,
                                        into destination: UnsafeMutablePointer<UInt16>, pitch: Int) throws {
        if t0 === t1 && t1 === t2 && t2 === t3 && (UInt(bitPattern: destination) & 3) == 0 && (pitch & 1) == 0 {
            try scanBayerQuadP1SingleTable(base: base, scanOffset: scanOffset, end: end,
                                           precision: precision, lines: lines, samplesPerLine: samplesPerLine,
                                           table: t0, into: destination, pitch: pitch)
            return
        }
        try scanBayerQuadP1MultiTable(base: base, scanOffset: scanOffset, end: end,
                                      precision: precision, lines: lines, samplesPerLine: samplesPerLine,
                                      t0: t0, t1: t1, t2: t2, t3: t3, into: destination, pitch: pitch)
    }

    /// Cold path for decoding one 4-component MCU when the 8-byte window contains a 0xFF byte,
    /// approaches EOF, or any component falls outside the single-lookup combined fast table.
    /// Reads unstuffed logical bytes from `(pos, bitOff)`, decodes 4 differences, and maps the
    /// exact ending bit offset back to `(newPos, newBitOff)` in the raw JPEG byte stream.
    @inline(never)
    private static func decodeMCUSlow(base: UnsafePointer<UInt8>, end: Int,
                                      bitPos: Int, table: HuffmanTable)
        -> (d0: Int, d1: Int, d2: Int, d3: Int, bitPos: Int, invalid: Bool, overran: Bool) {
        let fast = UnsafePointer(table.fast)
        var srcPos = bitPos >> 3
        let startBitOff = bitPos & 7

        // Load up to 18 logical (unstuffed) bytes: 4 worst-case 31-bit symbols + 7-bit offset <= 131 bits (17 bytes).
        var logicalBytes: (UInt64, UInt64, UInt64) = (0, 0, 0)
        var srcPositions: (Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var realBytes = 0
        var atMarker = false

        withUnsafeMutableBytes(of: &logicalBytes) { lb in
            withUnsafeMutablePointer(to: &srcPositions) { sp in
                let dst = lb.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let posArr = UnsafeMutableRawPointer(sp).assumingMemoryBound(to: Int.self)
                for idx in 0..<18 {
                    posArr[idx] = srcPos
                    if !atMarker && srcPos < end {
                        let b = base[srcPos]
                        if b != 0xFF {
                            dst[idx] = b
                            srcPos &+= 1
                            realBytes = idx &+ 1
                        } else if srcPos + 1 < end && base[srcPos + 1] == 0 {
                            dst[idx] = 0xFF
                            srcPos &+= 2
                            realBytes = idx &+ 1
                        } else {
                            atMarker = true
                            dst[idx] = 0
                        }
                    } else {
                        dst[idx] = 0
                    }
                }
            }
        }

        var cursor = startBitOff
        var invalid = false

        func decodeOne(_ ptr: UnsafePointer<UInt8>) -> Int {
            let byteIdx = cursor >> 3
            let raw = UnsafeRawPointer(ptr + byteIdx).loadUnaligned(as: UInt64.self)
            let buf = UInt64(bigEndian: raw) &<< UInt64(cursor & 7)
            let entry = fast[Int(truncatingIfNeeded: buf &>> HuffmanTable.fastShift)]
            let n = Int(Int8(truncatingIfNeeded: entry))
            if n > 0 {
                cursor &+= n
                return Int(entry >> 8)
            }
            if n != -128 {
                let codeLen = -n
                let category = Int((entry >> 8) & 0xFF)
                let after = buf &<< UInt64(codeLen)
                let bits = Int(truncatingIfNeeded: after &>> UInt64(64 &- category))
                cursor &+= codeLen &+ category
                return bits < (1 &<< (category &- 1)) ? bits &- (1 &<< category) &+ 1 : bits
            }
            for len in (HuffmanTable.fastBits + 1)...16 {
                let prefix = Int32(truncatingIfNeeded: buf &>> UInt64(64 &- len))
                if prefix <= table.maxCode[len] && prefix >= table.minCode[len] {
                    let category = Int(table.symbols[Int(table.valOffset[len] &+ prefix)])
                    cursor &+= len
                    if category == 0 { return 0 }
                    if category == 16 { return 32768 }
                    let after = buf &<< UInt64(len)
                    let bits = Int(truncatingIfNeeded: after &>> UInt64(64 &- category))
                    cursor &+= category
                    return bits < (1 &<< (category &- 1)) ? bits &- (1 &<< category) &+ 1 : bits
                }
            }
            invalid = true
            return 0
        }

        let (d0, d1, d2, d3) = withUnsafeBytes(of: &logicalBytes) { lb -> (Int, Int, Int, Int) in
            let ptr = lb.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return (decodeOne(ptr), decodeOne(ptr), decodeOne(ptr), decodeOne(ptr))
        }
        let overran = cursor > realBytes &* 8
        let endIdx = min(cursor >> 3, 17)
        let newSrcPos = withUnsafePointer(to: &srcPositions) { sp in
            UnsafeRawPointer(sp).assumingMemoryBound(to: Int.self)[endIdx]
        }
        let newBitPos = (newSrcPos &<< 3) | (cursor & 7)
        return (d0, d1, d2, d3, newBitPos, invalid, overran)
    }

    private static func scanBayerQuadP1SingleTable(base: UnsafePointer<UInt8>, scanOffset: Int, end: Int,
                                                   precision: Int, lines: Int, samplesPerLine: Int,
                                                   table: HuffmanTable,
                                                   into destination: UnsafeMutablePointer<UInt16>, pitch: Int) throws {
        let fast = UnsafePointer(table.fast)
        let up = 2 &* pitch
        let initial = 1 << (precision - 1)
        var prev0 = initial, prev1 = initial, prev2 = initial, prev3 = initial
        var bitPos = scanOffset &<< 3
        let fastBitLimit = (end &- 8) &<< 3
        var invalid = false
        var overran = false

        for y in 0..<lines {
            if invalid { throw DecodeError.malformed("invalid Huffman code") }
            var p0: Int, p1: Int, p2: Int, p3: Int
            do {
                let raw = bitPos <= fastBitLimit ? UnsafeRawPointer(base + (bitPos >> 3)).loadUnaligned(as: UInt64.self) : ~0
                if bitPos <= fastBitLimit && (~raw &- 0x0101_0101_0101_0101) & raw & 0x8080_8080_8080_8080 == 0 {
                    let b0 = UInt64(bigEndian: raw) &<< UInt64(bitPos & 7)
                    let e0 = fast[Int(truncatingIfNeeded: b0 &>> HuffmanTable.fastShift)]
                    let b1 = b0 &<< UInt64(truncatingIfNeeded: e0)
                    let e1 = fast[Int(truncatingIfNeeded: b1 &>> HuffmanTable.fastShift)]
                    let b2 = b1 &<< UInt64(truncatingIfNeeded: e1)
                    let e2 = fast[Int(truncatingIfNeeded: b2 &>> HuffmanTable.fastShift)]
                    let b3 = b2 &<< UInt64(truncatingIfNeeded: e2)
                    let e3 = fast[Int(truncatingIfNeeded: b3 &>> HuffmanTable.fastShift)]
                    if ((e0 | e1 | e2 | e3) & 0x80) == 0 {
                        bitPos &+= (Int(e0 & 0x7F) &+ Int(e1 & 0x7F)) &+ (Int(e2 & 0x7F) &+ Int(e3 & 0x7F))
                        p0 = (prev0 &+ Int(e0 >> 8)) & 0xFFFF
                        p1 = (prev1 &+ Int(e1 >> 8)) & 0xFFFF
                        p2 = (prev2 &+ Int(e2 >> 8)) & 0xFFFF
                        p3 = (prev3 &+ Int(e3 >> 8)) & 0xFFFF
                    } else {
                        let s = decodeMCUSlow(base: base, end: end, bitPos: bitPos, table: table)
                        bitPos = s.bitPos; if s.invalid { invalid = true }; if s.overran { overran = true }
                        p0 = (prev0 &+ s.d0) & 0xFFFF; p1 = (prev1 &+ s.d1) & 0xFFFF
                        p2 = (prev2 &+ s.d2) & 0xFFFF; p3 = (prev3 &+ s.d3) & 0xFFFF
                    }
                } else {
                    let s = decodeMCUSlow(base: base, end: end, bitPos: bitPos, table: table)
                    bitPos = s.bitPos; if s.invalid { invalid = true }; if s.overran { overran = true }
                    p0 = (prev0 &+ s.d0) & 0xFFFF; p1 = (prev1 &+ s.d1) & 0xFFFF
                    p2 = (prev2 &+ s.d2) & 0xFFFF; p3 = (prev3 &+ s.d3) & 0xFFFF
                }
            }
            prev0 = p0; prev1 = p1; prev2 = p2; prev3 = p3

            let row0 = destination + y &* up
            let row1 = row0 + pitch
            let r0 = PackedQuadRow(row0)
            let r1 = PackedQuadRow(row1)
            r0[0] = UInt32(truncatingIfNeeded: p0) | (UInt32(truncatingIfNeeded: p1) &<< 16)
            r1[0] = UInt32(truncatingIfNeeded: p2) | (UInt32(truncatingIfNeeded: p3) &<< 16)

            for x in 1..<samplesPerLine {
                if bitPos <= fastBitLimit {
                    let raw = UnsafeRawPointer(base + (bitPos >> 3)).loadUnaligned(as: UInt64.self)
                    if (~raw &- 0x0101_0101_0101_0101) & raw & 0x8080_8080_8080_8080 == 0 {
                        let b0 = UInt64(bigEndian: raw) &<< UInt64(bitPos & 7)
                        let e0 = fast[Int(truncatingIfNeeded: b0 &>> HuffmanTable.fastShift)]
                        let b1 = b0 &<< UInt64(truncatingIfNeeded: e0)
                        let e1 = fast[Int(truncatingIfNeeded: b1 &>> HuffmanTable.fastShift)]
                        let b2 = b1 &<< UInt64(truncatingIfNeeded: e1)
                        let e2 = fast[Int(truncatingIfNeeded: b2 &>> HuffmanTable.fastShift)]
                        let b3 = b2 &<< UInt64(truncatingIfNeeded: e2)
                        let e3 = fast[Int(truncatingIfNeeded: b3 &>> HuffmanTable.fastShift)]
                        if ((e0 | e1 | e2 | e3) & 0x80) == 0 {
                            bitPos &+= (Int(e0 & 0x7F) &+ Int(e1 & 0x7F)) &+ (Int(e2 & 0x7F) &+ Int(e3 & 0x7F))
                            p0 &+= Int(e0 >> 8)
                            p1 &+= Int(e1 >> 8)
                            p2 &+= Int(e2 >> 8)
                            p3 &+= Int(e3 >> 8)
                            r0[x] = UInt32(truncatingIfNeeded: p0 & 0xFFFF) | (UInt32(truncatingIfNeeded: p1 & 0xFFFF) &<< 16)
                            r1[x] = UInt32(truncatingIfNeeded: p2 & 0xFFFF) | (UInt32(truncatingIfNeeded: p3 & 0xFFFF) &<< 16)
                            continue
                        }
                    }
                }
                let s = decodeMCUSlow(base: base, end: end, bitPos: bitPos, table: table)
                bitPos = s.bitPos; if s.invalid { invalid = true }; if s.overran { overran = true }
                p0 &+= s.d0; p1 &+= s.d1; p2 &+= s.d2; p3 &+= s.d3
                r0[x] = UInt32(truncatingIfNeeded: p0 & 0xFFFF) | (UInt32(truncatingIfNeeded: p1 & 0xFFFF) &<< 16)
                r1[x] = UInt32(truncatingIfNeeded: p2 & 0xFFFF) | (UInt32(truncatingIfNeeded: p3 & 0xFFFF) &<< 16)
            }
        }
        if invalid { throw DecodeError.malformed("invalid Huffman code") }
        if overran { throw DecodeError.truncated }
    }

    private static func scanBayerQuadP1MultiTable(base: UnsafePointer<UInt8>, scanOffset: Int, end: Int,
                                                  precision: Int, lines: Int, samplesPerLine: Int,
                                                  t0: HuffmanTable, t1: HuffmanTable, t2: HuffmanTable, t3: HuffmanTable,
                                                  into destination: UnsafeMutablePointer<UInt16>, pitch: Int) throws {
        var reader = BitReader(base: base, position: scanOffset, end: end)
        let f0 = UnsafePointer(t0.fast), f1 = UnsafePointer(t1.fast)
        let f2 = UnsafePointer(t2.fast), f3 = UnsafePointer(t3.fast)
        let up = 2 &* pitch
        let initial = 1 << (precision - 1)
        var prev0 = initial, prev1 = initial, prev2 = initial, prev3 = initial

        for y in 0..<lines {
            if reader.invalid { throw DecodeError.malformed("invalid Huffman code") }
            reader.ensureFull()
            var p0 = (prev0 &+ reader.differenceFirst(f0, t0)) & 0xFFFF
            var p1 = (prev1 &+ reader.differenceSecond(f1, t1)) & 0xFFFF
            reader.ensureFull()
            var p2 = (prev2 &+ reader.differenceFirst(f2, t2)) & 0xFFFF
            var p3 = (prev3 &+ reader.differenceSecond(f3, t3)) & 0xFFFF
            prev0 = p0; prev1 = p1; prev2 = p2; prev3 = p3

            let row0 = destination + y &* up
            let row1 = row0 + pitch
            row0[0] = UInt16(truncatingIfNeeded: p0)
            row0[1] = UInt16(truncatingIfNeeded: p1)
            row1[0] = UInt16(truncatingIfNeeded: p2)
            row1[1] = UInt16(truncatingIfNeeded: p3)
            var col = 2
            for _ in 1..<samplesPerLine {
                reader.ensureFull()
                p0 &+= reader.differenceFirst(f0, t0)
                p1 &+= reader.differenceSecond(f1, t1)
                reader.ensureFull()
                p2 &+= reader.differenceFirst(f2, t2)
                p3 &+= reader.differenceSecond(f3, t3)
                row0[col] = UInt16(truncatingIfNeeded: p0)
                row0[col &+ 1] = UInt16(truncatingIfNeeded: p1)
                row1[col] = UInt16(truncatingIfNeeded: p2)
                row1[col &+ 1] = UInt16(truncatingIfNeeded: p3)
                col &+= 2
            }
        }
        if reader.invalid { throw DecodeError.malformed("invalid Huffman code") }
        if reader.overran { throw DecodeError.truncated }
    }

    /// Decodes the scan into `destination`, which must hold
    /// `layout.extent(lines:samplesPerLine:)` pixels at `pitch` samples a row from its origin.
    public static func decode(_ bytes: UnsafeRawBufferPointer, header: Header,
                              into destination: UnsafeMutablePointer<UInt16>, pitch: Int, layout: Layout) throws {
        let count = header.components.count
        guard layout.columnOffsets.count >= count, layout.rowOffsets.count >= count else {
            throw DecodeError.unsupported("a layout for \(layout.columnOffsets.count) of \(count) components")
        }
        let extent = layout.extent(lines: header.lines, samplesPerLine: header.samplesPerLine)
        guard extent.width <= pitch else { throw DecodeError.unsupported("a frame wider than its destination") }
        guard let base = bytes.baseAddress, header.scanOffset <= bytes.count else { throw DecodeError.truncated }

        // The tables stay alive in `header` for the whole decode; the loop takes raw pointers.
        let tables = header.components.map { header.tables[$0.table]! }
        let offsets = (0..<count).map { layout.rowOffsets[$0] * pitch + layout.columnOffsets[$0] }
        let reader = BitReader(base: base.assumingMemoryBound(to: UInt8.self), position: header.scanOffset, end: bytes.count)
        let overran = try withExtendedLifetime(tables) {
            try offsets.withUnsafeBufferPointer { offsets in
                try scan(header, reader, tables: tables, offsets: offsets, into: destination, pitch: pitch, layout: layout)
            }
        }
        guard !overran else { throw DecodeError.truncated }

        // The predictors work on the transformed samples; the output is shifted back up.
        if header.pointTransform > 0 {
            let shift = UInt16(header.pointTransform)
            for y in 0..<header.lines {
                for x in 0..<header.samplesPerLine {
                    let mcu = destination + y * layout.rowStep * pitch + x * layout.columnStep
                    for c in 0..<count { mcu[offsets[c]] <<= shift }
                }
            }
        }
    }

    /// The scan's samples, line by line: each difference added to its prediction (H.1.2.1).
    /// Returns whether the stream ran out before the last sample.
    private static func scan(_ header: Header, _ start: BitReader, tables: [HuffmanTable],
                             offsets: UnsafeBufferPointer<Int>, into destination: UnsafeMutablePointer<UInt16>,
                             pitch: Int, layout: Layout) throws -> Bool {
        var reader = start
        let count = offsets.count
        let left = layout.columnStep
        let up = layout.rowStep &* pitch
        let initial = 1 << (header.precision - header.pointTransform - 1)
        let predictor = header.predictor
        let linesPerInterval = header.restartInterval > 0 ? header.restartInterval / header.samplesPerLine : Int.max
        // The unrolled loop below keeps each component's last sample in a register instead of
        // reading it back. That is the same value only while no other component writes over it
        // before it is read: no two components at one offset, and none one MCU to the left of
        // another. A layout that breaks that, which `.bayerQuad` never does, reads it back.
        let ownSamples = count == 4 && (0..<4).allSatisfy { c in
            (0..<4).allSatisfy { d in c == d || (offsets[d] != offsets[c] && offsets[d] != offsets[c] &- left) }
        }
        var restarts = 0
        for y in 0..<header.lines {
            if reader.invalid { throw DecodeError.malformed("invalid Huffman code") }
            var firstLine = y == 0
            if y > 0, y % linesPerInterval == 0 {
                try reader.restart(expecting: restarts)
                restarts += 1
                firstLine = true
            }
            let row = destination + y &* up
            // The first sample of a line predicts from the line above, or from nothing on the
            // first line of the scan or of a restart interval.
            for c in 0..<count {
                let sample = row + offsets[c]
                let prediction = firstLine ? initial : Int(sample[-up])
                sample.pointee = UInt16(truncatingIfNeeded: prediction &+ reader.difference(tables[c]))
            }
            if (firstLine || predictor == 1) && ownSamples && linesPerInterval == Int.max {
                // One-dimensional over the four interleaved components of a Bayer quad, unrolled.
                // Not across restart intervals: it reads further ahead, which would step over
                // bytes before an RST marker that the reader below refuses.
                let (t0, t1, t2, t3) = (tables[0], tables[1], tables[2], tables[3])
                let (f0, f1, f2, f3) = (UnsafePointer(t0.fast), UnsafePointer(t1.fast), UnsafePointer(t2.fast), UnsafePointer(t3.fast))
                let (o0, o1, o2, o3) = (offsets[0], offsets[1], offsets[2], offsets[3])
                var p0 = Int(row[o0]), p1 = Int(row[o1]), p2 = Int(row[o2]), p3 = Int(row[o3])
                var mcu = row + left
                for _ in 1..<max(1, header.samplesPerLine) {
                    reader.ensureFull()
                    p0 &+= reader.differenceFirst(f0, t0)
                    p1 &+= reader.differenceSecond(f1, t1)
                    reader.ensureFull()
                    p2 &+= reader.differenceFirst(f2, t2)
                    p3 &+= reader.differenceSecond(f3, t3)
                    mcu[o0] = UInt16(truncatingIfNeeded: p0)
                    mcu[o1] = UInt16(truncatingIfNeeded: p1)
                    mcu[o2] = UInt16(truncatingIfNeeded: p2)
                    mcu[o3] = UInt16(truncatingIfNeeded: p3)
                    mcu += left
                }
                continue
            }
            if firstLine || predictor == 1 {
                // One-dimensional: the sample to the left.
                for x in 1..<max(1, header.samplesPerLine) {
                    let mcu = row + x &* left
                    for c in 0..<count {
                        let sample = mcu + offsets[c]
                        sample.pointee = UInt16(truncatingIfNeeded: Int(sample[-left]) &+ reader.difference(tables[c]))
                    }
                }
                continue
            }
            for x in 1..<max(1, header.samplesPerLine) {
                let mcu = row + x &* left
                for c in 0..<count {
                    let sample = mcu + offsets[c]
                    let a = Int(sample[-left]), b = Int(sample[-up]), d = Int(sample[-up - left])
                    let prediction: Int
                    switch predictor {
                    case 2: prediction = b
                    case 3: prediction = d
                    case 4: prediction = a &+ b &- d
                    case 5: prediction = a &+ ((b &- d) >> 1)
                    case 6: prediction = b &+ ((a &- d) >> 1)
                    default: prediction = (a &+ b) >> 1
                    }
                    // Modulo 2^16 (H.2.1).
                    sample.pointee = UInt16(truncatingIfNeeded: prediction &+ reader.difference(tables[c]))
                }
            }
        }
        if reader.invalid { throw DecodeError.malformed("invalid Huffman code") }
        return reader.overran
    }
}

/// Entropy-coded bits, most significant first, with the 0xFF 0x00 stuffing taken out.
///
/// At a marker, or at the end of the bytes, it feeds zeros and remembers whether any of them
/// were used, which is a truncated stream.
struct BitReader {
    private let base: UnsafePointer<UInt8>
    private(set) var position: Int
    private let end: Int
    /// Unread bits, left-aligned.
    private var buffer: UInt64 = 0
    private var available = 0
    private var atMarker = false
    private var zeroBytes = 0
    /// Set when the bits matched no code of the table.
    private(set) var invalid = false

    init(base: UnsafePointer<UInt8>, position: Int, end: Int) {
        self.base = base
        self.position = position
        self.end = end
    }

    /// True when a decode used bits that were not in the stream.
    var overran: Bool { zeroBytes * 8 > available }

    /// Ensures `available >= 57` by topping up with 8 bytes whenever `available <= 56`.
    @inline(__always)
    mutating func ensureFull() {
        if available <= 56 { refill() }
    }

    /// Tops the buffer up past 56 bits. Called when `available <= 56`, loading eight bytes at a time
    /// when none of them is 0xFF and falling back out-of-line for byte stuffing or EOF.
    @inline(__always)
    private mutating func refill() {
        if !atMarker && position &+ 8 <= end {
            let raw = UnsafeRawPointer(base + position).loadUnaligned(as: UInt64.self)
            if (~raw &- 0x0101_0101_0101_0101) & raw & 0x8080_8080_8080_8080 == 0 {
                let word = UInt64(bigEndian: raw)
                let bytes = (64 &- available) >> 3
                let bits = bytes &<< 3
                // Masking shifts throughout: bytes is 1...8, so 64 - bits is 0...56 and 64 - available - bits is 0...7.
                buffer |= (word &>> UInt64(64 &- bits)) &<< UInt64(64 &- available &- bits)
                available &+= bits
                position &+= bytes
                return
            }
        }
        refillSlow()
    }

    @inline(never)
    private mutating func refillSlow() {
        while available <= 56 {
            var byte: UInt64 = 0
            if !atMarker && position < end {
                let b = base[position]
                if b != 0xFF {
                    byte = UInt64(b)
                    position &+= 1
                } else if position + 1 < end && base[position + 1] == 0 {
                    byte = 0xFF
                    position &+= 2
                } else {
                    atMarker = true
                    zeroBytes &+= 1
                }
            } else {
                zeroBytes &+= 1
            }
            buffer |= byte &<< UInt64(56 &- available)
            available &+= 8
        }
    }

    /// First of a pair of decodes when `available >= 57`; leaves `available >= 32` for the second.
    @inline(__always)
    mutating func differenceFirst(_ fast: UnsafePointer<Int32>, _ table: LosslessJPEG.HuffmanTable) -> Int {
        let entry = fast[Int(truncatingIfNeeded: buffer &>> LosslessJPEG.HuffmanTable.fastShift)]
        let n = Int(Int8(truncatingIfNeeded: entry))
        if n > 0 {
            buffer &<<= UInt64(n)
            available &-= n
            return Int(entry >> 8)
        }
        if n != -128 {
            let codeLen = -n
            let category = Int((entry >> 8) & 0xFF)
            buffer &<<= UInt64(codeLen)
            available &-= codeLen
            let bits = Int(truncatingIfNeeded: buffer &>> UInt64(64 &- category))
            buffer &<<= UInt64(category)
            available &-= category
            if available < 32 { refill() }
            return bits < (1 &<< (category &- 1)) ? bits &- (1 &<< category) &+ 1 : bits
        }
        let d = differenceLong(table)
        if available <= 56 { refill() }
        return d
    }

    /// Second of a pair of decodes when `available >= 32`.
    @inline(__always)
    mutating func differenceSecond(_ fast: UnsafePointer<Int32>, _ table: LosslessJPEG.HuffmanTable) -> Int {
        let entry = fast[Int(truncatingIfNeeded: buffer &>> LosslessJPEG.HuffmanTable.fastShift)]
        let n = Int(Int8(truncatingIfNeeded: entry))
        if n > 0 {
            buffer &<<= UInt64(n)
            available &-= n
            return Int(entry >> 8)
        }
        if n != -128 {
            let codeLen = -n
            let category = Int((entry >> 8) & 0xFF)
            buffer &<<= UInt64(codeLen)
            available &-= codeLen
            let bits = Int(truncatingIfNeeded: buffer &>> UInt64(64 &- category))
            buffer &<<= UInt64(category)
            available &-= category
            return bits < (1 &<< (category &- 1)) ? bits &- (1 &<< category) &+ 1 : bits
        }
        return differenceLong(table)
    }

    /// One Huffman-coded difference category and its extra bits, as the signed difference (H.1.2.2).
    /// A bit pattern that is no code sets `invalid` and reads as 0; the caller checks once a line.
    @inline(__always)
    mutating func difference(_ table: LosslessJPEG.HuffmanTable) -> Int {
        if available < 32 { refill() }
        return differenceSecond(UnsafePointer(table.fast), table)
    }

    @inline(never)
    private mutating func differenceLong(_ table: LosslessJPEG.HuffmanTable) -> Int {
        for len in (LosslessJPEG.HuffmanTable.fastBits + 1)...16 {
            let prefix = Int32(truncatingIfNeeded: buffer &>> UInt64(64 &- len))
            if prefix <= table.maxCode[len] && prefix >= table.minCode[len] {
                let category = Int(table.symbols[Int(table.valOffset[len] &+ prefix)])
                buffer &<<= UInt64(len)
                available &-= len
                if category == 0 { return 0 }
                if category == 16 { return 32768 }
                let bits = Int(truncatingIfNeeded: buffer &>> UInt64(64 &- category))
                buffer &<<= UInt64(category)
                available &-= category
                return bits < (1 &<< (category &- 1)) ? bits &- (1 &<< category) &+ 1 : bits
            }
        }
        invalid = true
        return 0
    }

    /// The end of a restart interval: drop the padding bits and step over RSTn, where n counts
    /// the restarts so far modulo 8 (F.1.2.3, H.1.1).
    mutating func restart(expecting count: Int) throws {
        guard !overran else { throw LosslessJPEG.DecodeError.truncated }
        // Bits pulled into the buffer past the interval's end are padding; anything the buffer
        // had not reached yet would be data the interval did not use.
        buffer = 0
        available = 0
        atMarker = false
        zeroBytes = 0
        while position < end, base[position] == 0xFF, position + 1 < end, base[position + 1] == 0xFF { position += 1 }
        guard position + 1 < end, base[position] == 0xFF else { throw LosslessJPEG.DecodeError.malformed("no RST marker where a restart interval ends") }
        let marker = Int(base[position + 1])
        guard marker == 0xD0 + count % 8 else {
            throw LosslessJPEG.DecodeError.malformed(String(format: "RST%d where RST%d was due", marker - 0xD0, count % 8))
        }
        position += 2
    }
}

/// A row of 16-bit samples written two at a time, a quad's top or bottom pair as one 32-bit store.
/// The mosaic is bound to `UInt16`, so the store goes through raw memory, which may hold any
/// trivial type, rather than a `UInt32` pointer into it; it compiles to the same single store.
private struct PackedQuadRow {
    let base: UnsafeMutableRawPointer

    @inline(__always)
    init(_ row: UnsafeMutablePointer<UInt16>) { base = UnsafeMutableRawPointer(row) }

    /// The pair at samples `2 * index` and `2 * index + 1`, the first in the low half: the
    /// Macs this runs on are little-endian.
    @inline(__always)
    subscript(index: Int) -> UInt32 {
        get { base.loadUnaligned(fromByteOffset: index &<< 2, as: UInt32.self) }
        nonmutating set { base.storeBytes(of: newValue, toByteOffset: index &<< 2, as: UInt32.self) }
    }
}
