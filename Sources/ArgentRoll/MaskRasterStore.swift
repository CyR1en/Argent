import ArgentCore
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Smart masks' seeds: the pinned rasters a smart selection names (`SmartSelection.raster`), kept in the recipe library beside the
/// journal, in `Masks/v1`. A seed is a measurement stored with the edit, so a saved edit never runs a model again (masking-plan
/// section 3): it lives in Application Support's library, never in Caches, which the system may purge.
public struct MaskRasterStore: Sendable {
    public static let folderName = "Masks/v1"
    public static let packExtension = "argentmasks"
    public static let orphanAge: TimeInterval = 7 * 86_400
    public static let temporaryAge: TimeInterval = 86_400

    public let library: URL
    public let folder: URL

    public init(library: URL) {
        self.library = library
        folder = library.appendingPathComponent(Self.folderName, isDirectory: true)
    }

    public enum Failure: Error, Sendable, Equatable, LocalizedError, CustomStringConvertible {
        case missing(RasterID)
        case damaged(RasterID)
        case unwritable(String)
        case notAPack(String)

        public var errorDescription: String? {
            switch self {
            case .missing(let id): return "A mask’s selection (\(id.hex.prefix(12))) is missing from the library"
            case .damaged(let id): return "A mask’s selection (\(id.hex.prefix(12))) is damaged"
            case .unwritable(let why): return "A mask’s selection could not be saved: \(why)"
            case .notAPack(let name): return "\(name) is not a mask pack this build reads"
            }
        }
        public var description: String { errorDescription ?? "A mask’s selection cannot be used" }
    }

    private static let kind = ContentStore.Kind(folderName: folderName, fileExtension: "png", packMagic: packMagic)
    private var content: ContentStore { ContentStore(library: library, kind: Self.kind) }

    private static func inOwnWords<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let failure as ContentStore.Failure {
            switch failure {
            case .unwritable(let why): throw Failure.unwritable(why)
            case .notAPack(let name): throw Failure.notAPack(name)
            }
        }
    }

    public func url(for id: RasterID) -> URL {
        folder.appendingPathComponent(String(id.hex.prefix(2)), isDirectory: true).appendingPathComponent(id.hex).appendingPathExtension("png")
    }

    public func contains(_ id: RasterID) -> Bool {
        ((try? url(for: id).resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) > 0
    }

    public func missing(_ refs: [RasterRef]) -> [RasterRef] {
        var seen = Set<RasterID>()
        return refs.filter { seen.insert($0.id).inserted && (try? load($0)) == nil }
    }

    @discardableResult
    public func store(_ raster: MaskRaster) throws -> RasterRef {
        let ref = raster.ref
        if keepIfSound(ref) { return ref }
        let png: Data
        do { png = try Self.png(raster) } catch { throw Failure.unwritable("its picture could not be encoded") }
        try Self.durableWrite(png, to: url(for: ref.id), library: library, fault: .rasterBeforeRename)
        return ref
    }

    public func load(_ ref: RasterRef) throws -> MaskRaster {
        let file = url(for: ref.id)
        guard FileManager.default.fileExists(atPath: file.path) else { throw Failure.missing(ref.id) }
        guard let data = try? Data(contentsOf: file) else { throw Failure.damaged(ref.id) }
        guard !data.isEmpty else { throw Failure.missing(ref.id) }
        guard let raster = Self.decode(data), raster.width == ref.width, raster.height == ref.height, raster.identity == ref.id else {
            throw Failure.damaged(ref.id)
        }
        return raster
    }

    public func seeds(_ refs: [RasterRef]) throws -> MaskSeeds {
        var seen = Set<RasterID>(), loaded: [MaskRaster] = []
        for ref in refs where seen.insert(ref.id).inserted { loaded.append(try load(ref)) }
        return MaskSeeds(loaded)
    }

    public func keepAlive(_ ids: [RasterID]) { content.keepAlive(ids.map(\.hex)) }

    private func keepIfSound(_ ref: RasterRef) -> Bool {
        content.keepIfSound(ref.id.hex) { (try? load(ref)) != nil }
    }

    static let packMagic = Data("ARGENT-MASKS-1\n".utf8)
    static let packMaximumEntries = ContentStore.packMaximumEntries
    static let packEntryBytes = ContentStore.packEntryBytes

    public func writePack(_ refs: [RasterRef], to url: URL) throws { try writePack(refs, to: url, fault: nil) }

    func writePack(_ refs: [RasterRef], to url: URL, fault: MaskWriteFault?) throws {
        var unique: [RasterRef] = [], seen = Set<RasterID>()
        for ref in refs where seen.insert(ref.id).inserted { unique.append(ref) }
        let byName = Dictionary(uniqueKeysWithValues: unique.map { ($0.id.hex, $0) })
        try Self.inOwnWords {
            try content.writePack(unique.map(\.id.hex), to: url, fault: fault) { hex in _ = try load(byName[hex]!) }
        }
    }

    public static func packEntries(at url: URL) throws -> [(id: RasterID, length: Int)]? {
        try inOwnWords { try ContentStore.packEntries(at: url, magic: packMagic) }?.map { (RasterID(hex: $0.hex)!, $0.length) }
    }

    public struct PackImport: Sendable, Equatable {
        public var added: [RasterID] = []
        public var damaged: [RasterID] = []
    }

    @discardableResult
    public func importPack(from url: URL, wanted: Set<RasterID>? = nil) throws -> PackImport {
        var result = PackImport()
        _ = try Self.inOwnWords {
            try content.readPack(at: url, wanted: wanted.map { Set($0.map(\.hex)) }) { hex, blob in
                let id = RasterID(hex: hex)!
                guard let raster = Self.decode(blob), raster.identity == id else { result.damaged.append(id); return }
                if keepIfSound(raster.ref) { return }
                try Self.durableWrite(blob, to: self.url(for: id), library: library, fault: .rasterBeforeRename)
                result.added.append(id)
            }
        }
        return result
    }

    public struct Sweep: Sendable, Equatable {
        public var removed: [String] = []
        public var skipped: String?
    }

    public static func sweep(library: URL, keeping: Set<RasterID> = [], now: Date = Date()) -> Sweep {
        let named: Set<RasterID>
        do { named = try namedRasters(in: library) } catch {
            return Sweep(skipped: "a recipe in the library could not be read: \(error.localizedDescription)")
        }
        return Sweep(removed: MaskRasterStore(library: library).collectGarbage(keeping: named.union(keeping), now: now))
    }

    public static func namedRasters(in library: URL) throws -> Set<RasterID> {
        try RecipeWriter.namedAssetIDs(in: library) { recipe in
            RecipeWriter.rasterRefs(of: recipe).map(\.id)
        }
    }

    public func collectGarbage(keeping live: Set<RasterID>, now: Date = Date()) -> [String] {
        content.collectGarbage(keeping: Set(live.map(\.hex)), orphanAge: Self.orphanAge, temporaryAge: Self.temporaryAge, now: now)
    }

    static func durableWrite(_ data: Data, to url: URL, library: URL, fault: MaskWriteFault?) throws {
        try inOwnWords { try ContentStore.durableWrite(data, to: url, library: library, fault: fault) }
    }

    static func png(_ raster: MaskRaster) throws -> Data {
        guard let provider = CGDataProvider(data: Data(raster.plane) as CFData),
              let image = CGImage(width: raster.width, height: raster.height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: raster.width,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw Failure.unwritable("its picture could not be made")
        }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure.unwritable("no PNG encoder")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure.unwritable("the PNG could not be written") }
        return out as Data
    }

    /// The plane of a one-picture 8-bit gray PNG, its bytes as stored: read from the decoded image's own buffer and never drawn, so no
    /// colour conversion can touch a value. Anything else is `nil`, and so damaged to `load`.
    static func decode(_ data: Data) -> MaskRaster? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options), CGImageSourceGetCount(source) == 1,
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let image = CGImageSourceCreateImageAtIndex(source, 0, options) else { return nil }
        let width = image.width, height = image.height, rowBytes = image.bytesPerRow
        guard RasterRef.sideRange.contains(width), RasterRef.sideRange.contains(height), image.bitsPerComponent == 8,
              image.bitsPerPixel == 8, image.colorSpace?.model == .monochrome, image.alphaInfo == .none, rowBytes >= width,
              let pixels = image.dataProvider?.data, CFDataGetLength(pixels) >= rowBytes * (height - 1) + width,
              let base = CFDataGetBytePtr(pixels) else { return nil }
        var plane = [UInt8](repeating: 0, count: width * height)
        plane.withUnsafeMutableBytes { out in
            for row in 0..<height { memcpy(out.baseAddress! + row * width, base + row * rowBytes, width) }
        }
        return try? MaskRaster(width: width, height: height, plane: plane)
    }

}

enum MaskWriteFault: Hashable, Sendable {
    case rasterBeforeRename
    case packBesideRaw
    case sidecarBesideRaw
}

final class MaskWriteFaults: @unchecked Sendable {
    static let shared = MaskWriteFaults()
    struct Crash: Error, LocalizedError {
        let fault: MaskWriteFault
        var errorDescription: String? { "a test stopped the write at \(fault)" }
    }
    private let lock = NSLock()
    private var faults: [String: Set<MaskWriteFault>] = [:]

    private static func key(_ library: URL) -> String { library.standardizedFileURL.path }

    func inject(_ fault: MaskWriteFault, library: URL) { _ = lock.withLock { faults[Self.key(library), default: []].insert(fault) } }
    func clear(library: URL) { lock.withLock { faults[Self.key(library)] = nil } }
    func isSet(_ fault: MaskWriteFault, library: URL) -> Bool {
        lock.withLock { faults.isEmpty ? false : faults[Self.key(library)]?.contains(fault) == true }
    }
    func check(_ fault: MaskWriteFault, library: URL) throws {
        if isSet(fault, library: library) { throw Crash(fault: fault) }
    }
}
