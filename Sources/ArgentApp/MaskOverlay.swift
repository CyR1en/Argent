import ArgentCore
import ArgentRoll
import CoreGraphics
import QuartzCore
import SwiftUI

protocol MaskCoverageField: Sendable {
    func raster(of components: [MaskComponent], width: Int, height: Int) -> [UInt8]
    func raster(of components: [MaskComponent], width: Int, height: Int, on frame: Frame?, lens: MaskEditor.PictureLens?) -> [UInt8]
    func sharpRaster(of request: MaskOverlaySharpRequest) async -> RegionCoverage?
    func raster(of request: MaskOverlayRequest) -> [UInt8]
}

extension MaskCoverageField {
    func raster(of components: [MaskComponent], width: Int, height: Int, on frame: Frame?, lens: MaskEditor.PictureLens?) -> [UInt8] {
        raster(of: components, width: width, height: height)
    }

    func sharpRaster(of request: MaskOverlaySharpRequest) async -> RegionCoverage? { nil }

    func raster(of request: MaskOverlayRequest) -> [UInt8] {
        if request.geometry.isIdentity {
            return raster(of: request.components, width: request.width, height: request.height, on: request.frame, lens: request.lens)
        }
        let portrait = request.sourcePortrait ?? request.frame?.info.isPortrait ?? false
        let outputLong = max(request.width, request.height)
        let maxSource = outputLong <= MaskOverlayRequest.draftLongSide ? 1024 : 2048
        let sourceLong = GeometryCoverageWarp.sourceRasterLongSide(outputLongSide: outputLong, geometry: request.geometry, maximumLongSide: maxSource)
        let (srcW, srcH) = GeometryCoverageWarp.sourceDimensions(portrait: portrait, longSide: sourceLong)
        guard let resolved = try? ResolvedGeometry(request.geometry, sourceWidth: srcW, sourceHeight: srcH, applyCrop: true),
              !resolved.isIdentity else {
            return raster(of: request.components, width: request.width, height: request.height, on: request.frame, lens: request.lens)
        }
        let source = raster(of: request.components, width: srcW, height: srcH, on: request.frame, lens: request.lens)
        return GeometryCoverageWarp.warp(source, sourceWidth: srcW, sourceHeight: srcH, resolved: resolved,
                                         outputWidth: request.width, outputHeight: request.height)
    }
}

struct MaskCoverageReference: MaskCoverageField {
    var shapes: (any MaskSeedProvider)?
    var lens: MaskLens?

    func raster(of components: [MaskComponent], width: Int, height: Int) -> [UInt8] {
        guard width > 0, height > 0 else { return [] }
        var readable = components.filter {
            switch $0.shape {
            case .linear, .radial: true
            case .brush(let paint): !paint.strokes.contains { $0.followEdges && $0.measured == nil }
            case .smart: false
            }
        }
        guard !readable.isEmpty else { return [UInt8](repeating: 0, count: width * height) }
        readable[0].operation = .add
        guard let values = try? MaskCoverage.reference(Mask(components: readable), width: width, height: height, shapes: shapes, lens: lens) else {
            return [UInt8](repeating: 0, count: width * height)
        }
        return values.map { UInt8(min(255, max(0, $0 * 255 + 0.5))) }
    }
}

enum MaskOverlayColour: String, CaseIterable, Sendable {
    case red, green, white, black

    static let storageKey = "maskOverlayColour"
    static let opacity = 0.5
    static let firmOpacity = 0.65

    var title: String {
        switch self {
        case .red: "Red"
        case .green: "Green"
        case .white: "White"
        case .black: "Black"
        }
    }

    var color: Color {
        switch self {
        case .red: Color(red: 0.95, green: 0.11, blue: 0.1)
        case .green: Color(red: 0.13, green: 0.82, blue: 0.27)
        case .white: .white
        case .black: .black
        }
    }

    var next: MaskOverlayColour {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

enum MaskOverlayVisibility {
    struct Inputs: Equatable {
        var standsDown = false
        var isAdjusting = false
        var isPlacing = false
        var isHovering = false
        var hasSelection = false
        var isOn = false
        var justPlaced = false
    }

    enum Shown: Equatable { case nothing, selection, hovered }

    static func shown(_ inputs: Inputs) -> Shown {
        if inputs.standsDown || inputs.isAdjusting { return .nothing }
        if inputs.isPlacing { return .selection }
        if inputs.isHovering { return .hovered }
        return inputs.hasSelection && (inputs.isOn || inputs.justPlaced) ? .selection : .nothing
    }
}

struct MaskOverlayRequest: Hashable, Sendable {
    static let draftLongSide = 512
    static let settledLongSide = 1024

    var components: [MaskComponent]
    var width: Int
    var height: Int
    var frame: Frame?
    var lens: MaskEditor.PictureLens?
    var geometry: GeometrySettings = .identity
    var sourcePortrait: Bool? = nil

    init(components: [MaskComponent], picture size: CGSize, longSide: Int, frame: Frame? = nil,
         lens: MaskEditor.PictureLens? = nil, geometry: GeometrySettings = .identity, sourcePortrait: Bool? = nil) {
        self.components = components
        self.frame = frame
        self.lens = lens
        if geometry.isIdentity {
            self.geometry = .identity
            self.sourcePortrait = nil
        } else {
            self.geometry = geometry
            self.sourcePortrait = sourcePortrait ?? frame?.info.isPortrait
        }
        let long = max(size.width, size.height), side = CGFloat(longSide)
        width = long > 0 ? max(1, Int((size.width / long * side).rounded())) : longSide
        height = long > 0 ? max(1, Int((size.height / long * side).rounded())) : longSide
    }

    static func == (a: Self, b: Self) -> Bool {
        a.components == b.components && a.width == b.width && a.height == b.height && a.frame?.url == b.frame?.url
            && a.lens == b.lens && a.geometry == b.geometry && a.sourcePortrait == b.sourcePortrait
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(components)
        hasher.combine(width)
        hasher.combine(height)
        hasher.combine(frame?.url)
        hasher.combine(lens)
        hasher.combine(geometry)
        hasher.combine(sourcePortrait)
    }
}

struct MaskOverlayDecode: Hashable, Sendable {
    var pixels: Int?
    var decodePixels: Int? = nil
    var refined: Bool
}

struct MaskOverlaySharpRequest: Hashable, Sendable {
    var components: [MaskComponent]
    var perPixel: Bool
    var version: String
    var frame: Frame
    var fractions: CGRect
    var decode: MaskOverlayDecode
    var lens: MaskEditor.PictureLens? = nil
    var geometry: GeometrySettings = .identity

    static func == (a: Self, b: Self) -> Bool {
        a.components == b.components && a.perPixel == b.perPixel && a.version == b.version && a.frame.url == b.frame.url
            && a.fractions == b.fractions && a.decode == b.decode && a.lens == b.lens && a.geometry == b.geometry
    }

    func showsSamePlace(as other: Self) -> Bool {
        components == other.components && perPixel == other.perPixel && version == other.version && frame.url == other.frame.url
            && fractions == other.fractions && lens == other.lens && geometry == other.geometry
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(components)
        hasher.combine(perPixel)
        hasher.combine(version)
        hasher.combine(frame.url)
        hasher.combine(fractions.minX)
        hasher.combine(fractions.minY)
        hasher.combine(fractions.width)
        hasher.combine(fractions.height)
        hasher.combine(decode)
        hasher.combine(lens)
        hasher.combine(geometry)
    }
}

@MainActor @Observable
final class MaskOverlayStore {
    static let keptRasters = 4
    static let keptThumbnails = 48

    private(set) var image: CGImage?
    private(set) var isLive = false
    private(set) var sharp: Sharp?

    struct Sharp: Equatable {
        let request: MaskOverlaySharpRequest
        let image: CGImage
        let fractions: CGRect
    }
    static let sharpSettle: CFTimeInterval = 0.25

    @ObservationIgnored var refreshesPerSecond = 120
    @ObservationIgnored let field: any MaskCoverageField
    @ObservationIgnored private let clock: () -> CFTimeInterval
    @ObservationIgnored private var wanted: MaskOverlayRequest?
    @ObservationIgnored private var published: MaskOverlayRequest?
    @ObservationIgnored private var lastPublished: CFTimeInterval = -.infinity
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var kept: [(request: MaskOverlayRequest, image: CGImage)] = []
    private struct ThumbnailKey: Hashable {
        let components: [MaskComponent]
        let portrait: Bool
        let geometry: GeometrySettings

        init(components: [MaskComponent], portrait: Bool, geometry: GeometrySettings = .identity) {
            self.components = components
            self.portrait = portrait
            self.geometry = geometry
        }
    }
    @ObservationIgnored private var thumbnails: [ThumbnailKey: CGImage?] = [:]
    @ObservationIgnored private var thumbnailTasks: [ThumbnailKey: Task<Void, Never>] = [:]
    private(set) var thumbnailsArrived = 0

    @ObservationIgnored private var wantedSharp: MaskOverlaySharpRequest?
    @ObservationIgnored private var refusedSharp: MaskOverlaySharpRequest?
    @ObservationIgnored private var sharpDeadline: CFTimeInterval = 0
    @ObservationIgnored private var sharpTimer: Task<Void, Never>?
    @ObservationIgnored private var sharpWorker: Task<Void, Never>?
    @ObservationIgnored var sharpSettleInterval = MaskOverlayStore.sharpSettle

    @ObservationIgnored private(set) var rasterCount = 0
    @ObservationIgnored private(set) var publishCount = 0
    var isSharpWaiting: Bool { wantedSharp != nil && wantedSharp != sharp?.request && wantedSharp != refusedSharp }
    @ObservationIgnored private(set) var sharpCount = 0
    @ObservationIgnored private(set) var sharpSeconds: CFTimeInterval = 0

    init(field: any MaskCoverageField = MaskSeedCoverage(), clock: @escaping () -> CFTimeInterval = CACurrentMediaTime) {
        self.field = field
        self.clock = clock
    }

    static func publishInterval(refreshesPerSecond: Int) -> CFTimeInterval {
        2 / CFTimeInterval(max(1, refreshesPerSecond))
    }

    func want(_ request: MaskOverlayRequest?) {
        guard request != wanted else { return }
        wanted = request
        guard !isLive else { return }
        guard let request else {
            published = nil
            image = nil
            return
        }
        if let kept = kept.first(where: { $0.request == request })?.image {
            publish(kept, of: request)
            return
        }
        pump()
    }

    func showLive(_ live: CGImage) {
        isLive = true
        image = live
        lastPublished = clock()
        publishCount += 1
    }

    func endLive(keeping last: CGImage?, for request: MaskOverlayRequest?) {
        guard isLive else { return }
        isLive = false
        if let last, let request {
            kept.removeAll { $0.request == request }
            kept.append((request, last))
            if kept.count > Self.keptRasters { kept.removeFirst(kept.count - Self.keptRasters) }
            image = last
            published = request
        } else {
            published = nil
            image = nil
        }
        if let wanted, let found = kept.first(where: { $0.request == wanted })?.image {
            publish(found, of: wanted)
        } else {
            pump()
        }
    }

    func wantSharp(_ request: MaskOverlaySharpRequest?) {
        guard request != wantedSharp else { return }
        wantedSharp = request
        if refusedSharp != request { refusedSharp = nil }
        if let sharp, sharp.request != request, !(request.map(sharp.request.showsSamePlace) ?? false) { self.sharp = nil }
        guard request != nil else {
            sharpTimer?.cancel()
            sharpTimer = nil
            return
        }
        sharpDeadline = clock() + sharpSettleInterval
        guard sharpTimer == nil else { return }
        sharpTimer = Task { [weak self] in
            while let self {
                let wait = self.sharpDeadline - self.clock()
                guard wait > 0 else { break }
                try? await Task.sleep(for: .seconds(wait))
                if Task.isCancelled { return }
            }
            self?.sharpTimer = nil
            self?.pumpSharp()
        }
    }

    private func pumpSharp() {
        guard sharpWorker == nil, sharpTimer == nil, let request = wantedSharp, request != sharp?.request, request != refusedSharp else { return }
        let field = field, began = clock()
        sharpWorker = Task { [weak self] in
            let made = await Task.detached(priority: .userInitiated) { () -> (CGImage, CGRect)? in
                guard let region = await field.sharpRaster(of: request),
                      let image = Self.image(of: region.values, width: region.width, height: region.height) else { return nil }
                return (image, region.fractions)
            }.value
            guard let self else { return }
            self.sharpWorker = nil
            if let made {
                if self.wantedSharp == request {
                    self.sharp = Sharp(request: request, image: made.0, fractions: made.1)
                    self.sharpCount += 1
                    self.sharpSeconds = self.clock() - began
                }
            } else {
                self.refusedSharp = request
            }
            self.pumpSharp()
        }
    }

    func settle() async {
        while let running = worker ?? sharpTimer ?? sharpWorker ?? thumbnailTasks.values.first { await running.value }
    }

    private func pump() {
        guard worker == nil, let request = wanted, request != published else { return }
        rasterCount += 1
        let field = field
        worker = Task { [weak self] in
            let made = await Task.detached(priority: .userInitiated) {
                Self.image(of: field.raster(of: request), width: request.width, height: request.height)
            }.value
            guard let self else { return }
            let interval = Self.publishInterval(refreshesPerSecond: self.refreshesPerSecond)
            let wait = self.lastPublished + interval - self.clock()
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            self.worker = nil
            guard !self.isLive else { return }
            if let made {
                self.keep(made, of: request)
                if self.wanted != nil { self.publish(made, of: request) }
            }
            self.pump()
        }
    }

    private func publish(_ image: CGImage, of request: MaskOverlayRequest) {
        self.image = image
        published = request
        lastPublished = clock()
        publishCount += 1
    }

    private func keep(_ image: CGImage, of request: MaskOverlayRequest) {
        guard max(request.width, request.height) == MaskOverlayRequest.settledLongSide else { return }
        kept.removeAll { $0.request == request }
        kept.append((request, image))
        if kept.count > Self.keptRasters { kept.removeFirst(kept.count - Self.keptRasters) }
    }

    func thumbnail(of components: [MaskComponent], portrait: Bool, geometry: GeometrySettings = .identity) -> CGImage? {
        let key = ThumbnailKey(components: components, portrait: portrait, geometry: geometry)
        if let kept = thumbnails[key] { return kept }
        let field = field
        guard Self.readsLibrary(components) else {
            let made = Self.thumbnailImage(of: components, portrait: portrait, geometry: geometry, field: field)
            keep(thumbnail: made, for: key)
            return made
        }
        _ = thumbnailsArrived
        guard thumbnailTasks[key] == nil else { return nil }
        thumbnailTasks[key] = Task { [weak self] in
            let made = await Task.detached(priority: .userInitiated) {
                Self.thumbnailImage(of: components, portrait: portrait, geometry: geometry, field: field)
            }.value
            guard let self else { return }
            self.thumbnailTasks[key] = nil
            self.keep(thumbnail: made, for: key)
            self.thumbnailsArrived += 1
        }
        return nil
    }

    nonisolated private static func thumbnailImage(of components: [MaskComponent], portrait: Bool, geometry: GeometrySettings,
                                                   field: any MaskCoverageField) -> CGImage? {
        let (srcW, srcH) = portrait ? (96, 144) : (144, 96)
        guard !geometry.isIdentity,
              let resolved = try? ResolvedGeometry(geometry, sourceWidth: srcW, sourceHeight: srcH, applyCrop: true),
              !resolved.isIdentity else {
            let width = portrait ? 48 : 72, height = portrait ? 72 : 48
            return Self.image(of: field.raster(of: components, width: width, height: height), width: width, height: height)
        }
        let aspect = CGFloat(resolved.outputWidth) / CGFloat(resolved.outputHeight)
        let outW: Int, outH: Int
        if aspect >= 72.0 / 48.0 {
            outW = 72
            outH = max(1, Int((72.0 / aspect).rounded()))
        } else {
            outW = max(1, Int((48.0 * aspect).rounded()))
            outH = 48
        }
        let source = field.raster(of: components, width: srcW, height: srcH)
        let warped = GeometryCoverageWarp.warp(source, sourceWidth: srcW, sourceHeight: srcH, resolved: resolved,
                                               outputWidth: outW, outputHeight: outH)
        return Self.image(of: warped, width: outW, height: outH)
    }

    private func keep(thumbnail: CGImage?, for key: ThumbnailKey) {
        if thumbnails.count >= Self.keptThumbnails { thumbnails.removeAll() }
        thumbnails[key] = .some(thumbnail)
    }

    nonisolated static func readsLibrary(_ components: [MaskComponent]) -> Bool {
        components.contains { component in
            switch component.shape {
            case .smart(let selection): return selection.raster != nil
            case .brush(let paint): return paint.strokes.contains { $0.measured != nil }
            case .linear, .radial: return false
            }
        }
    }

    /// An 8-bit alpha-only picture: tinted by a template `Image` and five times cheaper for the app than
    /// premultiplied RGBA (measured, P0-S2). Swift needs the gray space; an sRGB one returns nil.
    nonisolated static func image(of coverage: [UInt8], width: Int, height: Int) -> CGImage? {
        guard coverage.count == width * height,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue),
              let data = context.data else { return nil }
        let row = context.bytesPerRow
        coverage.withUnsafeBytes { source in
            for y in 0..<height {
                (data + y * row).copyMemory(from: source.baseAddress! + y * width, byteCount: width)
            }
        }
        return context.makeImage()
    }
}

struct MaskOverlayView: View {
    let frame: Frame
    let geometry: FrameGeometry
    let neutralWidth: CGFloat?
    let decode: MaskOverlayDecode
    @Environment(RollModel.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let editor = model.maskEditor, store = editor.overlay
        let components = model.overlayComponents(for: frame)
        let overlayGeometry = geometry.resolvedGeometry == nil ? GeometrySettings.identity : model.geometrySettings(for: frame)
        let request = components.map {
            MaskOverlayRequest(components: $0, picture: geometry.picture.size,
                               longSide: editor.isPlacing ? MaskOverlayRequest.draftLongSide : MaskOverlayRequest.settledLongSide,
                               frame: frame, lens: editor.pictureLens(on: frame), geometry: overlayGeometry,
                               sourcePortrait: frame.info.isPortrait)
        }
        let wantedSharp = sharpRequest(components: components, editor: editor, isLive: store.isLive, overlayGeometry: overlayGeometry)
        Color.clear
            .overlay {
                if request != nil || store.isLive, let image = store.image {
                    let sharp = store.sharp.flatMap { up in wantedSharp.flatMap { up.request.showsSamePlace(as: $0) ? up : nil } }
                    drawn(sharp: sharp, coarse: image, colour: editor.overlayColour.color)
                }
            }
            .overlay {
                if let shape = editor.shapeUnderHandles(in: frame) {
                    MaskHandlesView(shape: shape, geometry: geometry)
                        .equatable()
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: request, initial: true) { _, wanted in store.want(wanted) }
            .onChange(of: wantedSharp, initial: true) { _, wanted in store.wantSharp(wanted) }
    }

    private func sharpRequest(components: [MaskComponent]?, editor: MaskEditor, isLive: Bool,
                              overlayGeometry: GeometrySettings) -> MaskOverlaySharpRequest? {
        guard let components, !isLive, !editor.isPlacing, !model.isDeveloping, model.frameZoom.isZoomed, decode.pixels != nil,
              let fractions = geometry.visibleFractions else { return nil }
        return MaskOverlaySharpRequest(components: components, perPixel: model.overlayReadsPerPixel(for: frame),
                                       version: model.manualAdjustments(for: frame).masks.version, frame: frame,
                                       fractions: fractions, decode: decode, lens: editor.pictureLens(on: frame), geometry: overlayGeometry)
    }

    @ViewBuilder private func drawn(sharp: MaskOverlayStore.Sharp?, coarse: CGImage, colour: Color) -> some View {
        let picture = geometry.picture
        ZStack(alignment: .topLeading) {
            if let sharp {
                tint(sharp.image, colour)
                    .frame(width: sharp.fractions.width * picture.width, height: sharp.fractions.height * picture.height)
                    .offset(x: sharp.fractions.minX * picture.width, y: sharp.fractions.minY * picture.height)
            } else {
                tint(coarse, colour)
                    .frame(width: picture.width, height: picture.height)
            }
        }
        .frame(width: picture.width, height: picture.height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: Metrics.cornerRadius))
        .modifier(MaskOverlayFilmSide(filmWidth: neutralWidth.map { max(0, picture.width - $0) }))
        .position(geometry.center)
    }

    private func tint(_ image: CGImage, _ colour: Color) -> some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.medium)
            .renderingMode(.template)
            .foregroundStyle(colour)
            .opacity(contrast == .increased || reduceTransparency ? MaskOverlayColour.firmOpacity : MaskOverlayColour.opacity)
    }
}

private struct MaskOverlayFilmSide: ViewModifier {
    let filmWidth: CGFloat?

    func body(content: Content) -> some View {
        if let filmWidth {
            content.mask(alignment: .trailing) { Rectangle().frame(width: filmWidth) }
        } else {
            content
        }
    }
}
