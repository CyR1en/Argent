import ArgentCore
import CoreGraphics
import Foundation
import Metal

extension MergePlanner.Plan {
    public func decode(of member: URL) -> LinearFrame? {
        guard let url = MergePlanner.member(member, in: session.members)?.url else { return nil }
        return session.decodes[url]
    }

    public var holdsDecodes: Bool { !session.decodes.isEmpty }

    public func withoutDecodes() -> MergePlanner.Plan {
        let light = MergePlanner.Session(members: session.members, verified: session.verified, decodes: [:],
                                         exposures: session.exposures, fitBase: session.fitBase, fits: session.fits,
                                         failures: session.failures, id: session.id, editing: session.editing)
        return MergePlanner.Plan(document: document, documentURL: documentURL, members: members, frame: frame, status: status,
                                 leftOut: leftOut, preview: preview, moved: moved, movedRegions: movedRegions,
                                 ceilingStops: ceilingStops, editing: editing, session: light)
    }

    public func movedCoverage() -> (bytes: [UInt8], width: Int, height: Int)? {
        (moved?.texture).flatMap(Self.coverage)
    }

    static func coverage(of texture: MTLTexture) -> (bytes: [UInt8], width: Int, height: Int)? {
        guard texture.pixelFormat == .r8Unorm, texture.storageMode != .private else { return nil }
        let width = texture.width, height = texture.height
        var stored = [UInt8](repeating: 0, count: width * height)
        stored.withUnsafeMutableBytes { buffer in
            texture.getBytes(buffer.baseAddress!, bytesPerRow: width, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        var bytes = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let from = (height - 1 - y) * width
            bytes.replaceSubrange(y * width..<(y + 1) * width, with: stored[from..<from + width])
        }
        return (bytes, width, height)
    }
}

extension FilmPreviews {
    public static func film(of frame: LinearFrame, stock: Stock, settings: DevelopSettings, space: OutputSpace,
                            maxPixelSize: Int, gpu: GPU, patches: (any RemovalPatchSource)? = nil) throws -> CGImage {
        let input: LinearFrame
        let removals = settings.manual.adjustments.removals
        if let patches, removals.contains(where: \.isOn) {
            input = try LensStage(gpu: gpu, patches: patches).correct(frame, with: ResolvedLensCorrection.identity.removing(removals))
        } else {
            input = frame
        }
        let renderer = try FilmRenderer(gpu: gpu, stock: stock)
        let rendered = try renderer.render(input, settings: settings, mayHoldGrainStrips: true)
        return try withExtendedLifetime(rendered) {
            try displayImage(rendered.image.texture, space: space, gamut: settings.outputGamut, maxPixelSize: maxPixelSize, gpu: gpu,
                             resize: try AreaResize(gpu: gpu), context: gpu.ciContext, ownsTexture: true)
        }
    }
}
