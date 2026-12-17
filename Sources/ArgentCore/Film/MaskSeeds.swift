import Foundation

public struct MaskSeeds: Sendable, Equatable {
    public static let none = MaskSeeds()

    public let rasters: [RasterID: MaskRaster]

    public init(_ rasters: [MaskRaster] = []) {
        self.rasters = Dictionary(rasters.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public subscript(ref: RasterRef) -> MaskRaster? {
        guard let raster = rasters[ref.id], raster.width == ref.width, raster.height == ref.height else { return nil }
        return raster
    }

    public var byteCount: Int { rasters.values.reduce(0) { $0 + $1.plane.count } }

    public static func byteCount(of refs: [RasterRef]) -> Int {
        Dictionary(refs.map { ($0.id, $0.width * $0.height) }, uniquingKeysWith: { first, _ in first }).values.reduce(0, +)
    }

    public static func needs(_ manual: ManualRenderSettings) -> Needs {
        guard manual.hasEffectiveMasks else { return Needs(rasters: [], pending: []) }
        var rasters: [RasterRef] = [], seen = Set<RasterID>(), pending: [SmartKind] = []
        for mask in manual.adjustments.masks.masks where mask.isEnabled {
            for component in mask.components {
                if case .brush(let paint) = component.shape {
                    for raster in paint.strokes.compactMap(\.measured?.raster) where seen.insert(raster.id).inserted { rasters.append(raster) }
                }
                guard case .smart(let selection) = component.shape else { continue }
                if let raster = selection.raster {
                    if seen.insert(raster.id).inserted { rasters.append(raster) }
                } else {
                    pending.append(selection.kind)
                }
            }
        }
        return Needs(rasters: rasters, pending: pending)
    }

    public struct Needs: Sendable, Equatable {
        public let rasters: [RasterRef]
        public let pending: [SmartKind]
        public var isEmpty: Bool { rasters.isEmpty && pending.isEmpty }
    }
}
