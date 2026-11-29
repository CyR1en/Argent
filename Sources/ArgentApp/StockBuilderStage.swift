import ArgentCore
import ArgentRoll
import SwiftUI

/// The Stock Builder in the workspace: one frame as large as the workspace allows, as the frame view shows it, with the frame
/// as it develops now left of a divider and the stock being made right of it. Nothing of the builder's covers the photograph;
/// its controls are in the inspector's column (`StockBuilderPanel`), and a dock under the frame moves to another frame, turns
/// the split off and zooms.
///
/// The photograph is the frame view's own: fitted by `FrameLayout`, zoomed by `FrameZoom` (a pinch, a smart zoom or a double
/// click to the raw's own pixels, a scroll or a drag to move it), and rendered at the pixels it covers, so the stock is judged
/// on the picture a develop gives. Space shows the whole frame as it develops now; the arrows try the stock on the frames
/// either side.
struct StockBuilderStage: View {
    let session: StockBuilderSession
    @Environment(RollModel.self) private var model
    @Environment(\.displayScale) private var displayScale
    @Environment(\.controlActiveState) private var activeState
    @FocusState private var focused: Bool
    /// The raw's own longer side in pixels, for the source version it was read for.
    @State private var fullPixels: FrameNativeSize?
    /// A drag's movement so far, while one moves the zoomed frame.
    @State private var dragged: CGSize?

    var body: some View {
        ZStack(alignment: .bottom) {
            // The photographs' surround, neutral in every theme, or the proofing gray where the roll asks for it.
            (model.graySurround ? Palette.gray18 : Graphite.photoSurround)
                .contentShape(Rectangle())
                .onTapGesture { focused = true }
            if let frame = session.frame {
                photograph(frame)
                    .padding(.bottom, Graphite.Metric.dockBand)
                    .id(frame.url)
                    .transition(.opacity)
                StockBuilderDock(session: session)
            } else {
                empty
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.roll?.folder) { session.follow(model.roll?.frames ?? [], selected: model.selectedFrame) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Stock Builder")
    }

    /// With no roll open there is nothing to try the stock on; it can still be mixed and saved.
    private var empty: some View {
        VStack(spacing: Graphite.Metric.s) {
            Image(systemName: "photo")
                .font(.system(size: 28, weight: .ultraLight))
                .foregroundStyle(Graphite.tertiaryText)
                .padding(.bottom, Graphite.Metric.xs)
                .accessibilityHidden(true)
            Text("No frame to try this stock on")
                .font(Graphite.Typeface.sectionTitle)
                .foregroundStyle(Graphite.text)
            Text("Open a roll and select a frame to see the stock as you mix it. It can be saved without one.")
                .font(Graphite.Typeface.body)
                .foregroundStyle(Graphite.secondaryText)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func photograph(_ frame: Frame) -> some View {
        let request = FrameSourceRequest(frame: frame.url, source: model.sourceStamp(for: frame))
        return GeometryReader { geometry in
            let layout = FrameLayout(area: geometry.size, origin: geometry.frame(in: .global).origin, displayScale: displayScale)
            let room = layout.zoomRoom(frame, fullPixels: fullPixels?.pixels(for: request))
            StockBuilderPicture(session: session, frame: frame, layout: layout, room: room)
                .onChange(of: room, initial: true) { session.reframe(to: room) }
        }
        .background {
            TrackpadEvents(magnify: { session.pinch(by: $0, at: $1, ended: $2) },
                           smartMagnify: { session.toggleZoom(at: $0) },
                           scroll: { session.pan(by: $0, ended: $1) })
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 3)
            .onChanged { value in
                let last = dragged ?? .zero
                dragged = value.translation
                session.pan(by: CGSize(width: value.translation.width - last.width, height: value.translation.height - last.height),
                            ended: false)
            }
            .onEnded { value in
                let last = dragged ?? .zero
                dragged = nil
                session.pan(by: CGSize(width: value.translation.width - last.width, height: value.translation.height - last.height),
                            ended: true)
            })
        .pointerStyle(session.zoom.isZoomed ? (dragged == nil ? .grabIdle : .grabActive) : nil)
        .gesture(SpatialTapGesture(count: 2).onEnded { session.toggleZoom(at: $0.location) })
        .onTapGesture { focused = true }
        .task(id: request) {
            guard let dimensions = await FrameNativeSize.load(request), !Task.isCancelled else { return }
            fullPixels = dimensions
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            guard press.modifiers.intersection([.shift, .control, .option, .command]).isEmpty else { return .ignored }
            session.stepFrame(by: press.key == .rightArrow ? 1 : -1)
            return .handled
        }
        // The frame as it develops now while Space is down, the stock again when it comes up; the key's release always ends it.
        .onKeyPress(keys: [.space], phases: [.down, .repeat, .up]) { press in
            session.isHoldingBefore = press.phase != .up
            return .handled
        }
        .onAppear { focused = true }
        // A key-up that goes to another window would leave the frame as it develops now showing.
        .onChange(of: activeState) {
            if activeState != .key { session.isHoldingBefore = false }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(frame.name), through \(session.shownName)")
        .accessibilityHint("Hold Space for the frame as it develops now. Left and right arrows try the stock on other frames. Double-click to zoom.")
    }
}

/// The stage's two pictures in the frame view's geometry, their divider and their names, and what renders them.
private struct StockBuilderPicture: View {
    let session: StockBuilderSession
    let frame: Frame
    let layout: FrameLayout
    let room: FrameZoom.Room
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// What the frame's own film is rendered for: the frame view's request, less what only the frame view asks.
    private struct BeforeRequest: Equatable {
        var frame: FrameSourceRequest
        var settings: DevelopSettings
        var space: OutputSpace
        var pixels: Int
    }

    /// What the stock's picture is rendered for. A baked look is printed at the frame's own aim, so it follows that too.
    private struct AfterRequest: Equatable {
        var frame: FrameSourceRequest
        var recipe: CustomStockSpec
        var isBaseMissing: Bool
        var space: OutputSpace
        var pixels: Int
        /// A develop holds the decode's refinement back (`StockBuilderSession.renderAfter`). Fitted, the pixels are the same
        /// during one and after it, so this is what renders the picture again, refined, once the develop ends, as the frame
        /// view's own refinement waits on it (`RefineRequest`).
        var isDeveloping: Bool
        var aim: PrintAim?
        var controls: RollControls?
        var manual: ManualEdit?
    }

    var body: some View {
        let isDeveloping = model.isDeveloping, space = model.output.space
        let pixels = FrameGeometry.renderPixels(layout: layout, zoom: session.zoom, room: room, frame: frame, isDeveloping: isDeveloping)
        let rendered = [session.after, session.before].compactMap { $0 }.map { CGSize(width: $0.width, height: $0.height) }
        let geometry = FrameGeometry.make(layout: layout, zoom: session.zoom, room: room, frame: frame,
                                          isDeveloping: isDeveloping, rendered: rendered)
        let split = SplitGeometry(geometry)
        let both = session.before != nil && session.after != nil
        let splits = session.isSplit && both && !session.isHoldingBefore
        let source = FrameSourceRequest(frame: frame.url, source: model.sourceStamp(for: frame))
        let stock = model.stockIndex(for: frame)
        let baked = session.isBaked
        ZStack {
            pictures(beforeWidth: splits ? split.neutralWidth(at: session.split) : nil)
                .frame(width: geometry.picture.width, height: geometry.picture.height)
                .background { shadow }
                .position(geometry.center)
            if splits {
                SplitDivider(geometry: split, standing: Binding(get: { session.split }, set: { session.split = $0 }),
                             sides: .init(help: "Drag to move the divider between the frame as it develops now and the stock you are making.",
                                          leading: session.beforeName,
                                          hint: "Moves the line between the frame as it develops now on the left and the stock you are making on the right."))
                    .transition(.opacity)
            }
            StockBuilderTags(session: session, geometry: split, splits: splits)
        }
        .frame(width: layout.area.width, height: layout.area.height)
        .coordinateSpace(.named(FramePictureSpace.name))
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: splits)
        // A workspace on its way to another width, as the panel comes, moves none of this with it (`FramePicture`).
        .transaction(value: layout.area) { $0.animation = nil }
        .task(id: BeforeRequest(frame: source, settings: model.settings(for: frame, stock: stock), space: space, pixels: pixels)) {
            await session.loadBefore(pixels: pixels, space: space)
        }
        .task(id: AfterRequest(frame: source, recipe: session.recipe, isBaseMissing: session.isBaseMissing, space: space, pixels: pixels,
                               isDeveloping: isDeveloping, aim: baked ? model.printAim(for: frame) : nil, controls: baked ? model.controls(for: frame) : nil,
                               manual: baked ? model.manualEdits[frame.url] : nil)) {
            await session.renderAfter(pixels: pixels, space: space)
        }
    }

    /// The stock's picture, and over it the frame as it develops now: the whole of it while Space is down or the stock's is
    /// not made yet, and left of the divider while split.
    @ViewBuilder private func pictures(beforeWidth: CGFloat?) -> some View {
        ZStack {
            if session.before == nil, session.after == nil {
                RoundedRectangle(cornerRadius: Metrics.cornerRadius).fill(Graphite.placeholder)
                    .transaction { $0.animation = nil }
            }
            if let after = session.after {
                picture(after).transition(.opacity)
            }
            if let before = session.before {
                if session.isHoldingBefore || session.after == nil {
                    picture(before)
                } else if let beforeWidth {
                    picture(before).mask(alignment: .leading) { Rectangle().frame(width: beforeWidth) }
                }
            }
        }
        .animation(reduceMotion ? nil : Motion.stateChange, value: session.after == nil)
    }

    private func picture(_ image: CGImage) -> some View {
        Image(decorative: image, scale: layout.displayScale)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: Metrics.cornerRadius))
    }

    /// A soft shadow that lifts the photograph off its surround.
    private var shadow: some View {
        RoundedRectangle(cornerRadius: Metrics.cornerRadius)
            .fill(Color.black.opacity(0.9))
            .shadow(color: Color.black.opacity(Graphite.isDark ? 0.38 : 0.2), radius: 22, y: 3)
            .shadow(color: Color.black.opacity(Graphite.isDark ? 0.3 : 0.14), radius: 4)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The names over the stage's photograph, as the frame view's comparison has its own (`CompareTagsOverlay`): each side of the
/// split by the stock it shows, one name while Space shows the whole frame as it develops now, and what the picture waits
/// for while there is none.
private struct StockBuilderTags: View {
    let session: StockBuilderSession
    let geometry: SplitGeometry
    let splits: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let height: CGFloat = 26

    private enum Shown: Equatable {
        case none
        case split(before: String, after: String)
        case single(String, busy: Bool)
        case notice(String)
    }

    private var shown: Shown {
        if let message = session.previewMessage { return .notice(message) }
        if session.after == nil { return .single("Preparing \(session.shownName)…", busy: true) }
        if session.isHoldingBefore { return .single(session.beforeName, busy: false) }
        return splits ? .split(before: session.beforeName, after: session.shownName) : .none
    }

    var body: some View {
        let top = geometry.tagY(height: Self.height, belowBar: Graphite.Metric.edge)
        let shown = shown
        ZStack(alignment: .topLeading) {
            switch shown {
            case .none:
                EmptyView()
            case .split(let before, let after):
                let centers = geometry.tagCenters(at: session.split)
                Group {
                    if let left = centers.neutral { OverlayTag(text: before).fixedSize().position(x: left, y: top) }
                    if let right = centers.film { OverlayTag(text: after).fixedSize().position(x: right, y: top) }
                    // As the frame view's split says how to see the whole of its other side.
                    OverlayTag(text: "Hold Space for the whole frame as it develops now")
                        .fixedSize()
                        .position(x: geometry.area.width / 2, y: geometry.hintY(height: Self.height))
                        .accessibilityHidden(true)
                }
                .transition(.arrives)
            case .single(let text, let busy):
                tag(text, busy: busy)
                    .position(x: geometry.area.width / 2, y: top)
                    .transition(.arrives)
            case .notice(let text):
                notice(text)
                    .position(x: geometry.area.width / 2, y: geometry.area.height / 2)
                    .transition(.arrives)
            }
        }
        .frame(width: geometry.area.width, height: geometry.area.height, alignment: .topLeading)
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : (shown == .none ? Graphite.Motion.quick : Graphite.Motion.arrive), value: shown)
    }

    @ViewBuilder private func tag(_ text: String, busy: Bool) -> some View {
        if busy {
            // An OverlayTag with a spinner in place of its symbol.
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
                Text(verbatim: text)
            }
            .font(Graphite.Typeface.small)
            .foregroundStyle(Graphite.text)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .graphiteFloating(cornerRadius: 7)
            .fixedSize()
            .accessibilityElement(children: .combine)
            .accessibilityLabel(text)
        } else {
            OverlayTag(text: text).fixedSize()
        }
    }

    /// Why there is no picture, in the middle of where it would be.
    private func notice(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Graphite.Metric.s) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 12))
                .foregroundStyle(Graphite.secondaryText)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(Graphite.Typeface.label)
                .foregroundStyle(Graphite.text)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: 380)
        .graphiteFloating(cornerRadius: 10)
        .accessibilityElement(children: .combine)
    }
}

/// The stage's dock: which frame the stock is tried on, the split, and the zoom. Glass over the foot of the workspace, as the
/// frame view's own dock is.
private struct StockBuilderDock: View {
    let session: StockBuilderSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            frames
            DockDivider(height: 22)
            Button {
                session.isSplit.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.split.2x1").font(.system(size: 13, weight: .regular))
                    Text("Split")
                }
            }
            .buttonStyle(.graphite(.quiet, size: .small, isOn: session.isSplit))
            .help("Show the frame as it develops now left of a divider. Hold Space to see the whole of it.")
            .accessibilityLabel("Split comparison")
            .accessibilityValue(session.isSplit ? "On" : "Off")
            DockDivider(height: 22)
            GraphiteSegmented(selection: Binding(get: { session.magnification }, set: { level in
                session.zoom(level == .actual ? .actualSize : .fit)
            }), segments: [
                .init(value: .fit, title: "Fit", accessibilityLabel: "Zoom to fit", help: "Fit the frame in the workspace."),
                .init(value: .actual, title: "100%", accessibilityLabel: "Actual size",
                      help: "The RAW’s own pixels, where grain and halation show as a develop prints them. Double-click the photograph for the same about the pointer."),
            ], size: .regular)
            .fixedSize()
        }
        .hoverGlide()
        .padding(.horizontal, 8)
        .frame(height: Graphite.Metric.dockHeight)
        .fixedSize()
        .graphiteFloating(cornerRadius: Graphite.Metric.dockRadius)
        .padding(.horizontal, Graphite.Metric.dockInset)
        .padding(.bottom, Graphite.Metric.dockInset)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Stock Builder dock")
    }

    /// The frame the stock is tried on, among those the roll shows: one back, where it stands, one on.
    private var frames: some View {
        HStack(spacing: 2) {
            step(-1, symbol: "chevron.left", help: "Try the stock on the frame before (Left Arrow).", label: "Previous frame")
            Text(verbatim: session.position.map { "\($0.index) of \($0.count)" } ?? "–")
                .font(Graphite.Typeface.number)
                .foregroundStyle(Graphite.text)
                .lineLimit(1)
                .contentTransition(.numericText())
                .frame(minWidth: 58)
                .animation(reduceMotion ? nil : Graphite.Motion.quick, value: session.position?.index)
                .accessibilityLabel(session.position.map { "Frame \($0.index) of \($0.count)" } ?? "No frame")
            step(1, symbol: "chevron.right", help: "Try the stock on the next frame (Right Arrow).", label: "Next frame")
        }
    }

    private func step(_ by: Int, symbol: String, help: String, label: String) -> some View {
        Button {
            session.stepFrame(by: by)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 12)
        }
        .buttonStyle(.graphite(.quiet, size: .small))
        .disabled(!session.canStep(by: by))
        .help(help)
        .accessibilityLabel(label)
    }
}
