import ArgentCore
import ArgentRoll
import SwiftUI

/// What a cell's pictures depend on, so it reloads when any of it changes. The frame is part
/// of it because the stock panel shows whichever frame is selected in the same cells.
struct PreviewRequest: Equatable {
    var frame: URL
    var pixelSize: Int
    /// The source decode long side for cropped frame-view renders when it differs from `pixelSize`.
    var decodePixels: Int? = nil
    var source: SourceStamp? = nil
    /// The frame view's decode at this size has been refined (`FilmPreviews.refineFrame`).
    var refined = false
    /// A neutral raw's colour space, which follows the film's; nil for an embedded JPEG, which keeps its own.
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

    /// Even a cache hit checks the files of a merge. Keep those reads off the main actor.
    /// A missing result invalidates the source. A valid source can still have no embedded JPEG.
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
    /// The colour space a develop is to write, which the film is shown in.
    var space: OutputSpace
    var pixelSize: Int
    /// The source decode long side for cropped frame-view renders when it differs from `pixelSize`.
    var decodePixels: Int? = nil
    /// The frame's auto-development measurement has arrived; a film waits for it.
    var analyzed = true
    var source: SourceStamp? = nil
    /// The frame view's decode at this size has been refined (`FilmPreviews.refineFrame`).
    var refined = false
    var developTrimGeneration = 0
    var cropped = true
    /// Committing the preview needs a fresh visible Auto baseline even if the picture is already cached.
    var isStockPreview = false
    /// Clearing the last crop edit can reuse the exact same uncropped preview. The new
    /// request still has to register it as the visible automatic baseline for the next edit.
    var hasManualCrop = false

    /// A merge may have a different base since the roll opened. Read any missing headers off the
    /// main actor and size the shared decode from the same frame we will look up and render.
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

    /// Resolve, render and verify on the worker, including the last file check after a resize.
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

/// The previous photograph stays opaque while the new one fades in. A failed resize can
/// keep the same stock, but a failed stock change must reveal the camera preview instead.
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

    /// A camera JPEG and a cropped film can have different aspect ratios. After the fade
    /// only the film may be visible, even if the JPEG arrives later.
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

/// One frame in a 3:2 well: its embedded preview at once, then its film render crossfading
/// over it as it completes, 400 ms the first time and 200 ms when the stock or the settings
/// change. Portrait frames sit upright inside the well, on its bed, so every frame keeps its
/// whole picture and the sheet keeps one rhythm. A frame whose file gives no preview says so
/// quietly in its well rather than waiting on a placeholder that never fills. The selection and
/// hover outlines are the caller's (`wellOutline`). A film already made comes up with no crossfade.
struct FrameCell: View {
    let frame: Frame
    let width: CGFloat
    /// The stock to render through, or `nil` for the embedded preview alone.
    let stock: Int?
    var priority: Operation.QueuePriority = .normal
    /// A stock sample only shows its own film. It shares the open frame's decode when available.
    var isStockSample = false
    /// The well's bed; the contact sheet leaves it out on the gray surround, which is then the
    /// bed itself.
    var showsBed = true
    /// Whether it is on screen, for a cell that waits to be used again (`SheetGrid`): waiting, it asks
    /// for no pictures and lets go of those it was waiting for.
    var isActive = true

    @Environment(RollModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var preview: CGImage?
    @State private var layers = FilmLayers()
    @State private var filmGeneration = 0
    @State private var shownSource: FrameSourceRequest?
    /// The preview was asked for and the file gave none: missing, unreadable or without an
    /// embedded JPEG. Only what the load returned; a film arriving still covers it.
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
            // A merged frame just made shows its base's film as the sheet showed it, and its own crossfades over it as any
            // first film does (docs/bracket-merge-plan.md, 4.3).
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
            // A frame's film waits for its auto-development measurement, from the sheet's decode
            // whichever cell asks, or for its failure, which prints at the fallback aim; the
            // arrival changes this task's id and runs it again. Until the roll settles the film is
            // at the frame's own aim, and moves once, to the settled one (RollModel+Auto).
            if !request.analyzed {
                // All swatches share the roll's measurement. Only the photograph needs to ask for it.
                if !isStockSample { await model.analyze(frame, priority: priority) }
                return
            }
            // A film for a new thumbnail size waits while the sheet's cells glide to that size: put up at once it would
            // be at its full size in a cell still on its way there. The film it replaces grows with the cell meanwhile.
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
            // A tucked-away shelf still holds this picture. Reopening it must not crossfade it with itself.
            guard rendered.image !== layers.image else {
                if layers.stock != request.stockKey { layers.show(rendered, stock: request.stockKey) }
                return
            }
            // Cached pictures in cells scrolling into view appear immediately.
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
    /// Records a picture put up for `SheetProbe`; the stock panel's tiles, which follow the frame view,
    /// are not the sheet's.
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

    /// What a hidden picture holds until it has one of its own.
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

/// A well whose file gave no preview: a thin symbol, and where the well has room, "No preview",
/// both quiet, so a sheet of good frames is not shouted over by one bad file.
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

/// The ring round a well, a few points outside it with a sliver of the surface showing between:
/// the selection a 2 pt ring (`Graphite.selection`), a hovered well a quiet 1 pt line,
/// both stronger with Increase Contrast. `outset` is from the well's edge to the ring's outer edge.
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
