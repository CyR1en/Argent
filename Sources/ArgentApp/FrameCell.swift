import ArgentCore
import ArgentRoll
import SwiftUI

struct PreviewRequest: Equatable {
    var frame: URL
    var pixelSize: Int
    var decodePixels: Int? = nil
    var source: SourceStamp? = nil
    var refined = false
    var space: OutputSpace? = nil
    var lens: LensSettings = .default
    var developTrimGeneration = 0
    var geometry: GeometrySettings = .identity
    var cropped = true
}

struct FrameSourceRequest: Hashable {
    var frame: URL
    var source: SourceStamp?
    var members: [URL: SourceStamp] = [:]

    var isCurrent: Bool {
        guard let source, SourceStamp.of(frame) == source else { return false }
        return members.allSatisfy { SourceStamp.of($0.key) == $0.value }
    }

    func matches(_ snapshot: FrameHeaders.Snapshot) -> Bool {
        frame == snapshot.frame.url && source == snapshot.source && members.count == snapshot.members.count
            && snapshot.members.allSatisfy { members[$0.url] == $0.source }
    }

    @concurrent func thumbnail(for candidate: Frame, pixels: Int, using loader: ThumbnailLoader,
                               arriving: CGImage?) async -> (image: CGImage?, immediate: Bool)? {
        guard !Task.isCancelled, candidate.url == frame, source != nil else { return nil }
        if let ready = arriving ?? loader.cached(candidate, maxPixelSize: pixels) {
            return isCurrent ? (ready, true) : nil
        }
        guard isCurrent, !Task.isCancelled else { return nil }
        let loaded = await loader.thumbnail(for: candidate, maxPixelSize: pixels)
        guard !Task.isCancelled, isCurrent else { return nil }
        return (loaded, false)
    }
}

struct FilmRequest: Equatable {
    struct StockKey: Equatable {
        var id: String
        var digest: String
    }

    var frame: URL
    var stock: Int
    var stockKey: StockKey?
    var settings: DevelopSettings
    var space: OutputSpace
    var pixelSize: Int
    var decodePixels: Int? = nil
    var analyzed = true
    var source: SourceStamp? = nil
    var refined = false
    var developTrimGeneration = 0
    var cropped = true
    var isStockPreview = false
    var hasManualCrop = false

    @concurrent func cellSource(for candidate: Frame, sharing layout: FrameLayout?) async
        -> (snapshot: FrameHeaders.Snapshot, frameViewSide: Int?)? {
        guard !Task.isCancelled, let source, candidate.url == frame,
              let snapshot = FrameHeaders.shared.current(candidate, matching: source) else { return nil }
        let frame = snapshot.frame, geometry = settings.geometry
        let side = layout.map {
            FilmPreviews.frameDecodeSide(forPixels: $0.pixels(frame, geometry: geometry), frame: frame, geometry: geometry)
        }
        return (snapshot, side)
    }

    @concurrent func cellPicture(for candidate: Frame, version: FrameSourceRequest, sharing layout: FrameLayout?,
                                 films: FilmPreviews, stockOverride: (stock: Stock, digest: String)?,
                                 priority: Operation.QueuePriority, glide: (previous: ObjectIdentifier, until: CFTimeInterval)?) async
        -> (picture: FilmPreviews.FilmPicture?, cached: Bool)? {
        guard let source = await cellSource(for: candidate, sharing: layout),
              !Task.isCancelled, version.matches(source.snapshot) else { return nil }
        let frame = source.snapshot.frame
        let cached = films.cachedSheetPicture(frame, stock: stock, stockOverride: stockOverride,
                                              settings: settings, space: space, maxPixelSize: pixelSize)
        let picture: FilmPreviews.FilmPicture?
        if let cached {
            picture = cached
        } else {
            picture = await films.sheetPicture(frame, stock: stock, stockOverride: stockOverride,
                                               settings: settings, space: space, maxPixelSize: pixelSize,
                                               priority: priority, frameViewSide: source.frameViewSide)
        }
        if let glide, let picture, ObjectIdentifier(picture.image) != glide.previous {
            let remaining = glide.until - CACurrentMediaTime()
            if remaining > 0 {
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return nil }
            }
        }
        guard !Task.isCancelled, source.snapshot.isCurrent else { return nil }
        if let picture, !version.matches(picture.snapshot) { return nil }
        return (picture, cached != nil)
    }
}

struct FilmLayers {
    enum Underlay {
        case film(FilmPreviews.FilmPicture)
        case preview(CGImage)

        var image: CGImage {
            switch self {
            case .film(let picture): picture.image
            case .preview(let image): image
            }
        }
    }

    private(set) var picture: FilmPreviews.FilmPicture?
    var image: CGImage? { picture?.image }
    private(set) var stock: FilmRequest.StockKey?
    var outgoing: Underlay?

    func underlay(preview: CGImage?) -> CGImage? {
        outgoing?.image ?? (picture == nil ? preview : nil)
    }

    mutating func show(_ picture: FilmPreviews.FilmPicture, stock: FilmRequest.StockKey?) {
        self.picture = picture
        self.stock = stock
    }

    @discardableResult
    mutating func discardIfStockChanged(to requested: FilmRequest.StockKey?) -> Bool {
        guard image != nil, stock == nil || stock != requested else { return false }
        self = FilmLayers()
        return true
    }
}

extension RollModel {
    func filmStockKey(at index: Int) -> FilmRequest.StockKey? {
        _ = stockVersion
        guard let stock = films?.stocks[safe: index], stockDigests.indices.contains(index) else { return nil }
        return FilmRequest.StockKey(id: stock.id, digest: stockDigests[index])
    }

    func filmStockKey(for frame: Frame, at index: Int) -> FilmRequest.StockKey? {
        if let archived = previewStock(for: frame, stock: index) {
            return FilmRequest.StockKey(id: archived.stock.id, digest: archived.digest)
        }
        return filmStockKey(at: index)
    }
}

struct FrameCell: View {
    let frame: Frame
    let width: CGFloat
    let stock: Int?
    var priority: Operation.QueuePriority = .normal
    var isStockSample = false
    var showsBed = true
    var isActive = true

    @Environment(RollModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var preview: CGImage?
    @State private var layers = FilmLayers()
    @State private var filmGeneration = 0
    @State private var shownSource: FrameSourceRequest?
    @State private var previewFailed = false

    private var pixelSize: Int { Metrics.pixelSize(forWidth: width, scale: displayScale) }

    private var filmRequest: FilmRequest? {
        guard isActive, let stock else { return nil }
        return FilmRequest(frame: frame.url, stock: stock, stockKey: model.filmStockKey(for: frame, at: stock),
                           settings: model.settings(for: frame, stock: stock), space: model.output.space,
                           pixelSize: pixelSize, analyzed: model.isMeasured(frame), source: model.sourceStamp(for: frame),
                           developTrimGeneration: model.developTrimGeneration)
    }

    var body: some View {
        let request = filmRequest
        let version = model.pictureSource(for: frame)
        let cellGeometry = model.manualAdjustments(for: frame).geometry
        let aspect = FrameAspect.ratio(for: frame, geometry: cellGeometry)
        let isCurrent = shownSource == version
        let film = layers.image, underlay = layers.underlay(preview: preview)
        let showsUnderlay = isCurrent && underlay != nil, showsFilm = isCurrent && film != nil, showsFailure = isCurrent && previewFailed
        // One structure whatever is up, the pictures hidden rather than left out: a recycled cell takes
        // its next frame's pictures without SwiftUI building or tearing down any of its views, which is
        // what makes it cheap (`SheetGrid`).
        ZStack {
            RoundedRectangle(cornerRadius: Graphite.Metric.thumbnailRadius, style: .continuous)
                .fill(showsBed ? Graphite.well : Color.clear)
            RoundedRectangle(cornerRadius: Graphite.Metric.thumbnailRadius, style: .continuous)
                .fill(showsFailure ? Graphite.well : Graphite.placeholder)
                .aspectRatio(aspect, contentMode: .fit)
                .overlay {
                    if showsFailure, !showsFilm { NoPreview(width: width) }
                }
                .opacity(showsUnderlay || showsFilm ? 0 : 1)
            picture(underlay ?? Self.noPicture)
                .opacity(showsUnderlay ? 1 : 0)
            picture(film ?? Self.noPicture)
                .opacity(showsFilm ? 1 : 0)
                .id(filmGeneration)
                .transition(.opacity)
        }
        .frame(width: width, height: width * 2 / 3)
        .contentShape(Rectangle())
        .task(id: isActive && !isStockSample ? PreviewRequest(frame: frame.url, pixelSize: pixelSize, source: model.sourceStamp(for: frame)) : nil) {
            guard isActive, !isStockSample else { return }
            resetPicturesIfNeeded(version)
            model.cellPixelSizes.insert(pixelSize)
            let arriving = model.arrivingPicture(for: frame, pixelSize: pixelSize)
            let result = await version.thumbnail(for: frame, pixels: pixelSize, using: model.thumbnails, arriving: arriving)
            guard !Task.isCancelled, shownSource == version, model.pictureSource(for: frame) == version else { return }
            guard let result else { invalidatePictures(); return }
            withAnimation(reduceMotion || result.immediate ? nil : Motion.stateChange) {
                preview = result.image
                previewFailed = result.image == nil
            }
            #if DEBUG
            if arriving == nil, result.image != nil { noteShown(preview: true) }
            #endif
        }
        .task(id: request) {
            guard isActive else { return }
            resetPicturesIfNeeded(version)
            guard let request, let films = model.films else {
                layers = FilmLayers()
                return
            }
            if !request.analyzed {
                if !isStockSample { await model.analyze(frame, priority: priority) }
                return
            }
            let glide = reduceMotion ? nil : layers.image.map {
                (previous: ObjectIdentifier($0), until: model.sizeStepChanged + SheetGridController.sizeGlide)
            }
            let stock = request.stock
            let result = await request.cellPicture(for: frame, version: version, sharing: isStockSample ? model.frameLayout : nil,
                                                   films: films, stockOverride: model.previewStock(for: frame, stock: stock),
                                                   priority: priority, glide: glide)
            guard !Task.isCancelled, shownSource == version, model.pictureSource(for: frame) == version,
                  model.filmStockKey(for: frame, at: stock) == request.stockKey else { return }
            guard let result else { invalidatePictures(); return }
            guard let rendered = result.picture else {
                layers.discardIfStockChanged(to: request.stockKey)
                if isStockSample, layers.image == nil { previewFailed = true }
                return
            }
            if isStockSample { previewFailed = false }
            guard rendered.image !== layers.image else {
                if layers.stock != request.stockKey { layers.show(rendered, stock: request.stockKey) }
                return
            }
            let replaces = layers.image != nil
            let isReturning = result.cached && !replaces
            let arrival = isStockSample ? Graphite.Motion.quick : (replaces ? Motion.stateChange : Motion.filmArrives)
            let animation = reduceMotion || isReturning ? nil : arrival
            show(rendered, stock: request.stockKey, animation: animation)
            if frame.isMerged, !isStockSample { model.forgetArrivingPicture(for: frame) }
            #if DEBUG
            noteShown(preview: false, stock: request.stock, settings: request.settings)
            #endif
        }
        .id(version.members)
    }

    private func show(_ picture: FilmPreviews.FilmPicture, stock: FilmRequest.StockKey?, animation: Animation?) {
        let previous = layers.picture.map(FilmLayers.Underlay.film) ?? preview.map(FilmLayers.Underlay.preview)
        guard let previous, let animation else {
            layers.outgoing = nil
            withAnimation(animation) { layers.show(picture, stock: stock) }
            return
        }
        let generation = filmGeneration &+ 1
        layers.outgoing = previous
        withAnimation(animation) {
            layers.show(picture, stock: stock)
            filmGeneration = generation
        } completion: {
            if filmGeneration == generation { layers.outgoing = nil }
        }
    }

    #if DEBUG
    private func noteShown(preview: Bool, stock: Int = 0, settings: DevelopSettings = DevelopSettings()) {
        guard !isStockSample else { return }
        if preview { SheetProbe.previews[frame.url] = (pixelSize, CACurrentMediaTime()) }
        else { SheetProbe.films[frame.url] = (stock, settings, CACurrentMediaTime()) }
    }
    #endif

    private func invalidatePictures() {
        preview = nil
        layers = FilmLayers()
        previewFailed = true
    }

    private func resetPicturesIfNeeded(_ source: FrameSourceRequest) {
        guard source != shownSource else { return }
        shownSource = source
        preview = nil
        layers = FilmLayers()
        previewFailed = false
    }

    private static let noPicture: CGImage = {
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        return context!.makeImage()!
    }()

    private func picture(_ image: CGImage) -> some View {
        Image(decorative: image, scale: displayScale)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: Graphite.Metric.thumbnailRadius, style: .continuous))
    }
}

struct NoPreview: View {
    let width: CGFloat

    var body: some View {
        VStack(spacing: 5) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: width < 140 ? 15 : 19, weight: .light))
            if width >= 140 {
                Text("No preview")
                    .font(Graphite.Typeface.caption)
            }
        }
        .foregroundStyle(Graphite.tertiaryText)
        .help("Argent could not read a preview from this file. It may be missing, unreadable or still being copied.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("No preview")
    }
}

struct WellOutline: ViewModifier {
    var isSelected: Bool
    var isHovered = false
    var outset: CGFloat = 3
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.overlay {
            if isSelected || isHovered {
                RoundedRectangle(cornerRadius: Graphite.Metric.thumbnailRadius + outset, style: .continuous)
                    .strokeBorder(isSelected ? Graphite.selection : Graphite.ink(contrast == .increased ? 0.7 : 0.3),
                                  lineWidth: isSelected ? Graphite.Metric.selectionWidth : 1)
                    .padding(-outset)
                    .allowsHitTesting(false)
            }
        }
    }
}

extension View {
    func wellOutline(isSelected: Bool, isHovered: Bool = false, outset: CGFloat = 3) -> some View {
        modifier(WellOutline(isSelected: isSelected, isHovered: isHovered, outset: outset))
    }
}
