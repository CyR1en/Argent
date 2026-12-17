import Darwin
import Foundation

public struct SonyUncompressedRaw: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var stripOffsets: [Int]
    public var stripByteCounts: [Int]
    public var cfa: [Int]
    public var blackLevels: [Int]
    public var whiteLevel: Int
    public var cropOrigin: ARWLayout.Point
    public var cropSize: ARWLayout.Size
    public var validSize: ARWLayout.Size
    public var lens: SonyLensCorrection? = nil

    public var mosaicLayout: BayerMosaicLayout {
        BayerMosaicLayout(pitch: width, cropOrigin: cropOrigin, cropSize: cropSize, validSize: validSize,
                          cfa: cfa, blackLevels: blackLevels, whiteLevel: whiteLevel)
    }

    public enum ReadError: Error, CustomStringConvertible, Equatable {
        case notUncompressed
        case unsupported(String)

        public var description: String {
            switch self {
            case .notUncompressed: return "not an uncompressed Bayer raw"
            case .unsupported(let what): return "unsupported uncompressed layout: \(what)"
            }
        }
    }

    public static func read(from url: URL) throws -> SonyUncompressedRaw {
        let reader = try TIFFReader(url: url)
        return try parse(reader)
    }

    static func parse(_ reader: TIFFReader) throws -> SonyUncompressedRaw {
        let ifd0 = try reader.readIFD(at: reader.firstIFDOffset)
        let subIFDs = try ifd0[0x014A].map { try reader.integers($0) } ?? []
        for offset in subIFDs {
            let ifd = try reader.readIFD(at: offset)
            let subfileType = try ifd[0x00FE].flatMap { try reader.firstInteger($0) } ?? 0
            guard subfileType == 0, ifd[0x0103] != nil else { continue }
            return try parseRawIFD(ifd, reader: reader)
        }
        throw ARWLayout.ReadError.noRawIFD
    }

    static func parseRawIFD(_ ifd: [UInt16: TIFFReader.Entry], reader: TIFFReader) throws -> SonyUncompressedRaw {
        guard let compressionEntry = ifd[0x0103] else { throw ARWLayout.ReadError.noRawIFD }
        func values(_ tag: UInt16) throws -> [Int] { try ifd[tag].map { try reader.integers($0) } ?? [] }
        func value(_ tag: UInt16) throws -> Int? { try ifd[tag].flatMap { try reader.firstInteger($0) } }

        let compression = try reader.firstInteger(compressionEntry) ?? 0
        let photometric = try value(0x0106) ?? 0
        guard compression == 1, photometric == 32803 else { throw ReadError.notUncompressed }
        // The samples are read as the Mac holds them.
        guard reader.littleEndian else { throw ReadError.unsupported("big-endian samples") }

        let width = try value(0x0100) ?? 0, height = try value(0x0101) ?? 0
        let samples = try value(0x0115) ?? 1
        let bits = try value(0x0102) ?? 0
        guard samples == 1 else { throw ReadError.unsupported("\(samples) samples a pixel") }
        // 14-bit samples in 16-bit words, as the a7 IV writes them; Sony's packed 12-bit raws are other bodies'.
        guard bits == 14 else { throw ReadError.unsupported("\(bits) bits a sample") }
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0 else {
            throw ReadError.unsupported("a \(width) by \(height) frame")
        }
        guard width <= SonyLosslessRaw.largestSide, height <= SonyLosslessRaw.largestSide else {
            throw ReadError.unsupported("a stored frame of \(width) by \(height)")
        }
        let offsets = try values(0x0111), counts = try values(0x0117)
        guard !offsets.isEmpty, offsets.count == counts.count,
              offsets.allSatisfy({ $0 > 0 }), counts.allSatisfy({ $0 > 0 && $0 % 2 == 0 })
        else { throw ReadError.unsupported("\(offsets.count) strip offsets and \(counts.count) byte counts") }
        guard counts.reduce(0, +) == width * height * 2 else {
            throw ReadError.unsupported("strips of \(counts.reduce(0, +)) bytes for \(width) by \(height) samples")
        }
        guard zip(offsets, counts).allSatisfy({ UInt64($0) + UInt64($1) <= reader.fileSize }) else {
            throw ARWLayout.ReadError.truncated
        }

        let repeatDim = try values(0x828D)
        let pattern = try values(0x828E)
        guard repeatDim == [2, 2], pattern.count == 4, Set(pattern) == [0, 1, 2],
              pattern.filter({ $0 == 1 }).count == 2, pattern[0] != 1 ? pattern[3] != 1 : pattern[3] == 1
        else { throw ReadError.unsupported("CFA \(repeatDim) \(pattern)") }

        let black = try values(0x7310)
        guard black.count == 4 else { throw ReadError.unsupported("\(black.count) black levels") }
        guard let white = try value(0xC61D), black.allSatisfy({ $0 >= 0 && $0 < white }), white < 1 << bits else {
            throw ReadError.unsupported("black \(black) and white \(try value(0xC61D) ?? -1)")
        }

        let origin = try values(0xC61F), size = try values(0xC620)
        guard origin.count == 2, size.count == 2 else { throw ReadError.unsupported("no crop") }
        let crop = (origin: ARWLayout.Point(x: origin[0], y: origin[1]), size: ARWLayout.Size(width: size[0], height: size[1]))
        let valid = try values(0x7038)
        let validSize = valid.count == 2 ? ARWLayout.Size(width: valid[0], height: valid[1])
            : Self.validSize(cropOrigin: crop.origin, cropSize: crop.size, width: width, height: height)
        let raw = SonyUncompressedRaw(
            width: width, height: height, stripOffsets: offsets, stripByteCounts: counts, cfa: pattern,
            blackLevels: black, whiteLevel: white, cropOrigin: crop.origin, cropSize: crop.size, validSize: validSize,
            lens: SonyLensCorrection.parse(ifd, reader: reader))
        guard raw.validSize.width <= width, raw.validSize.height <= height, raw.cropSize.width > 0, raw.cropSize.height > 0,
              raw.cropOrigin.x >= 0, raw.cropOrigin.y >= 0,
              raw.cropOrigin.x + raw.cropSize.width <= raw.validSize.width,
              raw.cropOrigin.y + raw.cropSize.height <= raw.validSize.height
        else { throw ReadError.unsupported("crop \(origin) \(size) outside the valid \(raw.validSize.width) by \(raw.validSize.height)") }
        return raw
    }

    static func validSize(cropOrigin: ARWLayout.Point, cropSize: ARWLayout.Size, width: Int, height: Int) -> ARWLayout.Size {
        ARWLayout.Size(width: min(width, cropSize.width + 2 * cropOrigin.x), height: min(height, cropSize.height + 2 * cropOrigin.y))
    }

    public var byteCount: Int { stripByteCounts.reduce(0, +) }

    public func readSamples(from descriptor: Int32, into destination: UnsafeMutableRawPointer) throws {
        var at = 0
        let parallelThreshold = 4 * 1024 * 1024
        for (offset, count) in zip(stripOffsets, stripByteCounts) {
            if count >= parallelThreshold {
                let workers = min(12, max(1, ProcessInfo.processInfo.activeProcessorCount))
                let chunk = (((count + workers - 1) / workers) + 4095) & ~4095
                let box = UncheckedRawTarget(pointer: destination + at)
                let errorBox = StripFailure()
                DispatchQueue.concurrentPerform(iterations: workers) { w in
                    let start = w * chunk
                    guard start < count else { return }
                    let len = min(chunk, count - start)
                    var done = 0
                    while done < len {
                        let n = pread(descriptor, box.pointer + start + done, len - done, off_t(offset + start + done))
                        if n < 0 {
                            if errno == EINTR { continue }
                            errorBox.record(w, .system(errno))
                            return
                        }
                        if n == 0 {
                            errorBox.record(w, .short)
                            return
                        }
                        done += n
                    }
                }
                if let failure = errorBox.first { throw failure }
            } else {
                var done = 0
                while done < count {
                    let n = pread(descriptor, destination + at + done, count - done, off_t(offset + done))
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw ReadFailure.system(errno)
                    }
                    if n == 0 { throw ReadFailure.short }
                    done += n
                }
            }
            at += count
        }
    }

    public func unpack(_ file: UnsafeRawBufferPointer, into destination: UnsafeMutableRawPointer) throws {
        var at = 0
        for (offset, count) in zip(stripOffsets, stripByteCounts) {
            guard offset <= file.count - count else { throw ReadFailure.short }
            memcpy(destination + at, file.baseAddress! + offset, count)
            at += count
        }
    }

    public enum ReadFailure: Error, CustomStringConvertible, Equatable {
        case system(Int32)
        case short

        public var description: String {
            switch self {
            case .system(let code): return "read failed: \(String(cString: strerror(code)))"
            case .short: return "the file ends inside its samples"
            }
        }
    }
}

private struct UncheckedRawTarget: @unchecked Sendable {
    let pointer: UnsafeMutableRawPointer
}

private final class StripFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var failure: (Int, SonyUncompressedRaw.ReadFailure)?

    func record(_ index: Int, _ error: SonyUncompressedRaw.ReadFailure) {
        lock.withLock {
            if failure == nil || index < failure!.0 { failure = (index, error) }
        }
    }

    var first: SonyUncompressedRaw.ReadFailure? { lock.withLock { failure?.1 } }
}
