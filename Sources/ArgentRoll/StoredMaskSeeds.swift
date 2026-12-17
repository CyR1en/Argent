import ArgentCore
import Foundation

public final class StoredMaskSeeds: MaskSeedProvider, @unchecked Sendable {
    public static let defaultMaximumBytes = 12 << 20

    public let store: MaskRasterStore
    private let lock = NSLock()
    private let limit: Int
    private var kept: [(id: RasterID, raster: MaskRaster)] = []

    public init(store: MaskRasterStore, maximumBytes: Int = StoredMaskSeeds.defaultMaximumBytes) {
        self.store = store
        self.limit = maximumBytes
    }

    public func seed(for ref: RasterRef) throws -> MaskRaster {
        if let raster = lock.withLock({ () -> MaskRaster? in
            guard let index = kept.lastIndex(where: { $0.id == ref.id && $0.raster.width == ref.width && $0.raster.height == ref.height })
            else { return nil }
            let entry = kept.remove(at: index)
            kept.append(entry)
            return entry.raster
        }) { return raster }
        let raster = try store.load(ref)
        lock.withLock {
            kept.append((ref.id, raster))
            var held = kept.reduce(0) { $0 + $1.raster.plane.count }
            while held > limit, kept.count > 1 { held -= kept.removeFirst().raster.plane.count }
        }
        return raster
    }

    var keptCount: Int { lock.withLock { kept.count } }
}
