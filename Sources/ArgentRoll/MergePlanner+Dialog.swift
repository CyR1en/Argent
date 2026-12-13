import ArgentCore
import CoreGraphics
import Foundation
import Metal

// What the merge dialog needs of a plan beyond writing it (docs/bracket-merge-plan.md, 4.2; package E2): a member's own
// decode for press and hold, a plan that no longer holds its members' decodes for Merge Brackets…, which holds a plan a
// bracket, the moved mask as bytes for Show, and the merged picture through a stock as the sheet renders a decode.

extension MergePlanner.Plan {
    /// `member`'s own decode, as the plan read it: `MergePlanner.fitLongSide` long, before the lens stage, at its own
    /// exposure. What the dialog shows while a member is pressed and held. `nil` for a plan without its decodes
    /// (`withoutDecodes`).
    public func decode(of member: URL) -> LinearFrame? {
        guard let url = MergePlanner.member(member, in: session.members)?.url else { return nil }
        return session.decodes[url]
    }

    /// Whether the plan still holds its members' decodes, so `MergePlanner.replan` can make another plan from it.
    public var holdsDecodes: Bool { !session.decodes.isEmpty }

    /// The same plan without its members' decodes, 22 MB each at `MergePlanner.fitLongSide`: everything `MergeWriter.write`
    /// reads, and the preview and the moved mask, but nothing `replan` can work from. Merge Brackets… holds one plan a
    /// bracket until it merges them, so a roll of nine brackets of five holds nine previews rather than 45 decodes.
    public func withoutDecodes() -> MergePlanner.Plan {
        let light = MergePlanner.Session(members: session.members, verified: session.verified, decodes: [:],
                                         exposures: session.exposures, fitBase: session.fitBase, fits: session.fits,
                                         failures: session.failures, id: session.id, editing: session.editing)
        return MergePlanner.Plan(document: document, documentURL: documentURL, members: members, frame: frame, status: status,
                                 leftOut: leftOut, preview: preview, moved: moved, movedRegions: movedRegions,
                                 ceilingStops: ceilingStops, editing: editing, session: light)
    }

    /// The moved mask (`moved`) as one byte a pixel, the picture's top row first, `preview`'s size: 255 where something
    /// moved or a member was left out of a region. Its texture is in shared memory (`BracketMerge`), so this is a copy, made
    /// on the caller's thread once the merge that wrote it has finished, as `MergePlanner` returns only then.
    public func movedCoverage() -> (bytes: [UInt8], width: Int, height: Int)? {
        (moved?.texture).flatMap(Self.coverage)
    }

    /// An `r8Unorm` texture of a frame's as one byte a pixel, the picture's top row first. A frame texture holds the
    /// picture's bottom in row 0 (`MaskCoverage`), so the rows come back in reverse: the flip at download, as a mask's
    /// coverage has it. Read as it lies, the red of Show was drawn upside down over the picture.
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
    /// `frame`, a decode held elsewhere (a merge plan's merged picture or a member's own), through `stock` with `settings`,
    /// upright, its longer side at most `maxPixelSize`, in `space`: what `film` does with a decode of its own, the same
    /// renderer and the same resize and colour conversion, on the GPU `frame`'s texture is on. Not cached. When `patches`
    /// is provided and `settings` carries active removals, `LensStage` composites those removals into a copy of `frame`
    /// without mutating the caller's texture.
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
