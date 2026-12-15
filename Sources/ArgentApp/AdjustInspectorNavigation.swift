import ArgentCore
import ArgentRoll
import Foundation

/// The Adjust inspector's focuses (`RollModel.adjustTab`): one kind of work each, with a page of its own on the panel and an item
/// on its spine (`AdjustSpine`). They share one starting point, save line, Compare and Reset.
enum AdjustInspectorTab: String, CaseIterable, Sendable {
    case light, color, detail, curve, masks, remove, crop, lens

    /// Whether the spine has Remove: the one switch that takes it out of the interface again.
    static let showsRemove = true
    /// The spine's groups, a hairline between each two: the whole picture's four, the two that act on a part of it, then the
    /// frame's own shape and its lens.
    static var groups: [[AdjustInspectorTab]] {
        [[.light, .color, .detail, .curve], [.masks] + (showsRemove ? [.remove] : []), [.crop, .lens]]
    }
    /// The focuses the spine shows, in its order.
    static var allCases: [AdjustInspectorTab] { groups.flatMap { $0 } }

    /// Where the focus is kept across launches.
    static let storageKey = "adjustInspectorTab"
    /// The Bool that kept it while there were two: true for Curve.
    static let legacyCurvesKey = "manualInspectorCurves"

    /// The focus last shown. The first read after the third tab came takes the old Bool's answer and
    /// moves it to the new key, so the old key is read once.
    static func stored(in defaults: UserDefaults = .standard) -> AdjustInspectorTab {
        if let raw = defaults.string(forKey: storageKey) {
            let tab = AdjustInspectorTab(rawValue: raw) ?? .light
            return tab == .remove && !showsRemove ? .light : tab
        }
        guard defaults.object(forKey: legacyCurvesKey) != nil else { return .light }
        let tab: AdjustInspectorTab = defaults.bool(forKey: legacyCurvesKey) ? .curve : .light
        defaults.set(tab.rawValue, forKey: storageKey)
        defaults.removeObject(forKey: legacyCurvesKey)
        return tab
    }

    /// The whole picture's sliders the focus holds, in its rows' order: Light's six; Color's balance, then Vibrance and
    /// Saturation; Detail's Texture, Clarity and Dehaze. None for a focus that is not made of them.
    var sliders: [ManualAdjustments.Slider] {
        switch self {
        case .light: ManualAdjustments.Control.allCases.map(ManualAdjustments.Slider.light)
        case .color: PrintBalance.Control.allCases.map(ManualAdjustments.Slider.balance) + Self.colorPresence.map(ManualAdjustments.Slider.presence)
        case .detail: Self.detailPresence.map(ManualAdjustments.Slider.presence)
        case .curve, .masks, .remove, .crop, .lens: []
        }
    }

    /// Presence's two that act on the print's colour, and its three that act on the scene's detail (`Presence.Control.placement`).
    static let colorPresence = Presence.Control.allCases.filter { $0.placement == .print }
    static let detailPresence = Presence.Control.allCases.filter { $0.placement == .scene }

    /// The focus whose page has `slider`'s row.
    static func focus(of slider: ManualAdjustments.Slider) -> AdjustInspectorTab {
        switch slider {
        case .light: .light
        case .balance: .color
        case .presence(let control): control.placement == .print ? .color : .detail
        case .lens: .lens
        case .geometry: .crop
        }
    }

    /// Whether the head shows the histogram: on the focuses that change the whole picture's tones and colours with sliders.
    /// The others have the photograph itself to work on, and the column to themselves.
    var showsHistogram: Bool { self == .light || self == .color || self == .detail }
}

extension AdjustInspectorTab {
    /// The focus's word, under its symbol on the spine and at the head of its page.
    var title: String {
        switch self {
        case .light: "Light"
        case .color: "Color"
        case .detail: "Detail"
        case .curve: "Curve"
        case .masks: "Masks"
        case .remove: "Remove"
        case .crop: "Crop"
        case .lens: "Lens"
        }
    }

    /// What VoiceOver says for its item.
    var accessibilityLabel: String {
        switch self {
        case .light: "Light adjustments"
        case .color: "Color adjustments"
        case .detail: "Detail adjustments"
        case .curve: "Curve adjustments"
        case .masks: "Mask adjustments"
        case .remove: "Remove objects"
        case .crop: "Crop and Transform"
        case .lens: "Lens adjustments"
        }
    }

    /// Its help tag: what the focus holds, and its keys.
    var help: String {
        switch self {
        case .light: "Exposure, Contrast, Highlights, Shadows, Whites and Blacks (⌥⌘1)"
        case .color: "Warmth, Magenta, Vibrance and Saturation (⌥⌘7)"
        case .detail: "Texture, Clarity and Dehaze (⌥⌘8)"
        case .curve: "Tone, Red, Green and Blue curves (⌥⌘2)"
        case .masks: "Change one part of this frame (\(MaskKeys.masksTab.chord?.symbols ?? ""), \(MaskKeys.masksTabView.chord?.symbols ?? ""))"
        case .lens: "Lens corrections (⌥⌘4)"
        case .remove: "Remove an object from this frame (\(Self.removeKey.symbols))"
        case .crop: "Crop, rotate, straighten and perspective transform (⌥⌘6, R)"
        }
    }

    /// The Remove focus's key, as its help tag says it. The key itself is the menus'.
    static let removeKey = KeyChord("q")

    /// Its symbol on the spine, over its word.
    var symbol: String {
        switch self {
        case .light: "sun.max"
        case .color: "camera.filters"
        case .detail: "triangle"
        case .curve: "point.bottomleft.forward.to.point.topright.scurvepath"
        case .masks: "circle.dashed"
        case .remove: "eraser"
        case .crop: "crop"
        case .lens: "camera.aperture"
        }
    }
}

/// What the inspector's column shows: a focus's page, or Edits, the list of everything the frame holds of its own.
enum AdjustInspectorPage: Hashable, Sendable {
    case focus(AdjustInspectorTab)
    case edits

    /// Its place down the spine, Edits last: a page comes in from the side of the spine its item is on.
    var order: Int {
        switch self {
        case .focus(let tab): AdjustInspectorTab.allCases.firstIndex(of: tab) ?? 0
        case .edits: AdjustInspectorTab.allCases.count
        }
    }

    var title: String {
        switch self {
        case .focus(let tab): tab.title
        case .edits: "Edits"
        }
    }

    /// The symbol of Edits' item, at the spine's foot.
    static let editsSymbol = "list.bullet"
    static let editsHelp = "Everything this frame holds of its own, each a click from its control (⌥⌘9)"
}

/// Where the Adjust inspector is: the focus whose page it shows, or Edits over it, and the one edit a jump from Edits was for.
struct AdjustInspectorNavigation: Equatable {
    /// The focus last open, which the inspector comes back to and keeps across launches.
    private(set) var preferredSection: AdjustInspectorTab
    /// Edits shows in place of the focus's page. No focus is open then, so none has its tool on the photograph.
    private(set) var showsEdits = false
    /// The edit a jump was for, which its row answers to once (`InspectorDestination`).
    private(set) var destination: InspectorDestination?
    /// The focus open before this one, where leaving Crop by its key goes back to.
    private(set) var previousSection: AdjustInspectorTab?
    /// Which way down the spine the last move went, 1 or -1: the side the page it opened comes in from.
    private(set) var travel = 1

    init(preferredSection: AdjustInspectorTab = .light) {
        self.preferredSection = preferredSection
    }

    /// The focus whose page shows, and whose tool the photograph has; none under Edits.
    var openSection: AdjustInspectorTab? { showsEdits ? nil : preferredSection }

    var page: AdjustInspectorPage { showsEdits ? .edits : .focus(preferredSection) }

    mutating func open(_ section: AdjustInspectorTab) {
        go(to: .focus(section))
    }

    /// Edits, over the focus that was open, which a click on the spine or a jump from a line comes back from.
    mutating func showEdits() {
        go(to: .edits)
    }

    mutating func reveal(_ item: InspectorDestination) {
        open(item.section)
        destination = item
    }

    mutating func clearDestination() {
        destination = nil
    }

    /// Out of `section`, as Crop's keys leave it: back to the focus that was open before it, or to Light.
    mutating func leave(_ section: AdjustInspectorTab) {
        guard openSection == section else { return }
        open(previousSection.flatMap { $0 == section ? nil : $0 } ?? (section == .light ? .color : .light))
    }

    private mutating func go(to next: AdjustInspectorPage) {
        destination = nil
        guard next != page else { return }
        travel = next.order >= page.order ? 1 : -1
        switch next {
        case .focus(let section):
            if section != preferredSection { previousSection = preferredSection }
            preferredSection = section
            showsEdits = false
        case .edits:
            showsEdits = true
        }
    }
}

extension RollModel {
    /// A click on the spine: `section`'s page, after a gesture under way ends on the page it began on.
    func openInspectorSection(_ section: AdjustInspectorTab, for frame: Frame) {
        guard openAdjustSection != section else { return }
        endLightAdjusting(for: frame)
        inspectorNavigation.open(section)
    }

    /// The spine's last item: the frame's edits as a list.
    func openInspectorEdits(for frame: Frame) {
        guard !inspectorNavigation.showsEdits else { return }
        endLightAdjusting(for: frame)
        inspectorNavigation.showEdits()
    }
}

/// The visible edits in each inspector focus.
struct InspectorEdits {
    /// The whole picture's sliders that are moved: Light's, Color's and Detail's, in the order of their rows.
    let sliders: [ManualAdjustments.Slider]
    let curves: [ToneCurves.Channel]
    let lens: [LensSettings.Control]
    let distortionChanged: Bool
    let masks: [Mask]
    let removals: [Removal]
    let geometry: GeometrySettings
    let geometryControls: [GeometrySettings.Control]
    /// Whether the crop is one the person made: not the whole picture, nor the crop a turned picture is left with uncropped
    /// while Constrain to Image keeps it inside (`restingCrop`, `RollModel.uncroppedGeometry`), which clearing Crop gives back.
    let isCropped: Bool
    private let values: ManualAdjustments

    /// Whether Edits has a Crop line: a crop of the person's, or an aspect lock other than the picture's own, which the line's
    /// clearing takes back with it.
    var holdsCrop: Bool { isCropped || geometry.aspectLock != .original }

    /// `restingCrop` is the crop `values` would have uncropped: the whole picture, or less where a turn and Constrain to Image
    /// keep it inside the picture.
    init(_ values: ManualAdjustments, restingCrop: GeometrySettings.CropRect = .full) {
        self.values = values
        sliders = [AdjustInspectorTab.light, .color, .detail].flatMap(\.sliders).filter { values.value(for: $0) != 0 }
        curves = ToneCurves.Channel.allCases.filter { !values.curves.curve(for: $0).isIdentity }
        lens = LensSettings.Control.allCases.filter { values.lens.value(for: $0) != $0.defaultValue }
        distortionChanged = values.lens.distortion.isOn != LensSettings.default.distortion.isOn
        masks = values.masks.masks
        removals = values.removals
        geometry = values.geometry
        geometryControls = GeometrySettings.Control.allCases.filter { values.geometry.value(for: $0) != $0.defaultValue }
        isCropped = values.geometry.straightenReference.map { !$0.isFull }
            ?? (!values.geometry.crop.isFull && !CropInteraction.isFit(values.geometry.crop, restingCrop))
    }

    var count: Int { AdjustInspectorTab.allCases.reduce(0) { $0 + count(in: $1) } }

    /// The moved sliders on `section`'s page, for the three focuses made of them.
    func sliders(in section: AdjustInspectorTab) -> [ManualAdjustments.Slider] {
        sliders.filter { AdjustInspectorTab.focus(of: $0) == section }
    }

    func count(in section: AdjustInspectorTab) -> Int {
        switch section {
        case .light, .color, .detail: return sliders(in: section).count
        case .curve: return curves.count
        case .masks: return masks.count
        case .lens:
            // A Defringe range counts once for its two ends, as it is one line of Edits.
            let ends = Self.hueRanges.flatMap { [$0.low, $0.high] }
            return lens.filter { !ends.contains($0) }.count + Self.hueRanges.filter { lens.contains($0.low) || lens.contains($0.high) }.count
                + (distortionChanged ? 1 : 0)
        case .remove: return removals.count
        case .crop:
            return (holdsCrop ? 1 : 0) + (geometry.constrainToImage ? 0 : 1) + (geometry.orientation != .identity ? 1 : 0)
                + geometryControls.count + (geometry.warpMode != .sliders ? 1 : 0)
        }
    }

    static func editCount(_ count: Int) -> String { count == 1 ? "1 edit" : "\(count) edits" }

    /// What VoiceOver says of a focus's item on the spine: what the frame holds there.
    func summary(for section: AdjustInspectorTab) -> String {
        let count = count(in: section)
        switch section {
        case .masks: return count == 0 ? "No masks" : count == 1 ? "1 mask" : "\(count) masks"
        case .remove: return count == 0 ? "No removals" : RemoveCopy.count(count)
        case .light, .color, .detail, .lens: return count == 0 ? "No edits" : Self.editCount(count)
        case .curve: return count == 0 ? "Linear" : count == 1 ? "\(curves[0].title) shaped" : "\(count) channels"
        case .crop: return count == 0 ? "Original" : Self.editCount(count)
        }
    }

    // MARK: Edits' lines

    /// One line of Edits: something the frame holds of its own, by its name and where it stands.
    struct Line: Identifiable, Hashable {
        /// What the line is of, which says where a click on it goes and what its clearing clears.
        enum Item: Hashable {
            case slider(ManualAdjustments.Slider)
            case curve(ToneCurves.Channel)
            case mask(UUID)
            case removal(UUID)
            /// The crop's rectangle, with its aspect lock.
            case crop
            /// Constrain to Image, off.
            case constrainToImage
            case orientation
            case warp
            /// Distortion's switch, away from where the file's curve puts it.
            case distortion
            /// A Defringe range, by its low end: its two ends are one line, as they are one track.
            case hueRange(low: LensSettings.Control, high: LensSettings.Control)
        }

        let item: Item
        let title: String
        let value: String
        var id: Item { item }
    }

    /// The Defringe ranges, each by its two ends and its name.
    static let hueRanges: [(low: LensSettings.Control, high: LensSettings.Control, title: String)] = [
        (.purpleHueLow, .purpleHueHigh, "Purple Hue"), (.greenHueLow, .greenHueHigh, "Green Hue"),
    ]

    /// `section`'s lines, in the order of its page. A mask's and a removal's names are the model's to say (`maskName`,
    /// `removalRows`), so they are given: `maskNames` by mask, and `removals` as the Remove page lists them.
    func lines(in section: AdjustInspectorTab, maskNames: [UUID: String] = [:], removals rows: [RemovalRowState] = []) -> [Line] {
        switch section {
        case .light, .color, .detail:
            return sliders(in: section).map { slider in
                let spec = AdjustmentSliderSpec.light(slider)
                return Line(item: .slider(slider), title: slider.title, value: spec.formatted(values.value(for: slider)) + spec.unit)
            }
        case .curve:
            return curves.map { Line(item: .curve($0), title: "\($0.title) curve", value: Self.curveDetail(values.curves.curve(for: $0))) }
        case .masks:
            return masks.map { mask in
                Line(item: .mask(mask.id), title: maskNames[mask.id] ?? "Mask", value: mask.isEnabled ? MaskSummary.line(for: mask) : "Off")
            }
        case .remove:
            return rows.filter { !$0.isPending }.map { row in
                Line(item: .removal(row.id), title: row.title, value: row.isOn ? row.caption?.text ?? "Removed" : "Off")
            }
        case .crop:
            // In the order of Crop's two faces: the crop, Constrain to Image, the turns and Straighten; then the warp and the
            // Transform sliders.
            func slider(_ control: GeometrySettings.Control) -> Line {
                let spec = AdjustmentSliderSpec.geometry(control)
                return Line(item: .slider(.geometry(control)), title: control.title, value: spec.formatted(geometry.value(for: control)) + spec.unit)
            }
            var lines: [Line] = []
            if holdsCrop {
                let kept = (geometry.crop.width * geometry.crop.height).formatted(.percent.precision(.fractionLength(0)))
                let aspect = geometry.aspectLock == .original ? nil : geometry.aspectLock == .free ? "Free aspect" : geometry.aspectLock.inspectorTitle
                lines.append(Line(item: .crop, title: "Crop", value: [isCropped ? "\(kept) kept" : nil, aspect].compactMap { $0 }.joined(separator: " · ")))
            }
            if !geometry.constrainToImage { lines.append(Line(item: .constrainToImage, title: "Constrain to Image", value: "Off")) }
            if geometry.orientation != .identity {
                lines.append(Line(item: .orientation, title: "Orientation", value: Self.orientationDetail(geometry.orientation)))
            }
            lines += geometryControls.filter { $0 == .straighten }.map(slider)
            if let mode = geometry.warpMode.inspectorTitle { lines.append(Line(item: .warp, title: "Warp", value: mode)) }
            return lines + geometryControls.filter { $0 != .straighten }.map(slider)
        case .lens:
            var lines: [Line] = []
            if distortionChanged {
                lines.append(Line(item: .distortion, title: "Distortion", value: values.lens.distortion.isOn ? "On" : "Off"))
            }
            let ends = Set(Self.hueRanges.flatMap { [$0.low, $0.high] })
            for control in LensSettings.Control.allCases where !ends.contains(control) && lens.contains(control) {
                let spec = AdjustmentSliderSpec.lensAmount(control)
                lines.append(Line(item: .slider(.lens(control)), title: Self.lensTitle(control), value: spec.formatted(values.lens.value(for: control))))
            }
            for range in Self.hueRanges where lens.contains(range.low) || lens.contains(range.high) {
                let low = values.lens.value(for: range.low), high = values.lens.value(for: range.high)
                lines.append(Line(item: .hueRange(low: range.low, high: range.high), title: range.title,
                                  value: "\(low.formatted(.number.precision(.fractionLength(0)))) to \(high.formatted(.number.precision(.fractionLength(0))))"))
            }
            return lines
        }
    }

    /// A Lens amount by a name that stands without its section's heading over it.
    static func lensTitle(_ control: LensSettings.Control) -> String {
        switch control {
        case .distortion: "Distortion Amount"
        case .vignette: "Vignetting Amount"
        case .vignetteMidpoint: "Vignetting Midpoint"
        default: control.title
        }
    }

    /// A shaped channel in a word or two: its starting shape where it is one, or that its regions are moved.
    static func curveDetail(_ curve: ChannelCurve) -> String {
        if let preset = ToneCurves.Preset.allCases.first(where: { $0.curve == curve }) { return preset.title }
        if curve.points == ChannelCurve.identity.points, !curve.regions.isIdentity { return "Regions" }
        return "Shaped"
    }

    static func orientationDetail(_ orientation: GeometrySettings.Orientation) -> String {
        let rotation: String? = switch orientation.quarterTurns {
        case 1: "90° CW"
        case 2: "180°"
        case 3: "90° CCW"
        default: nil
        }
        return [rotation, orientation.isMirrored ? "Flipped" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}

extension GeometrySettings.WarpMode {
    /// The warp in the inspector's words; none while the Transform sliders have it.
    var inspectorTitle: String? {
        switch self {
        case .sliders: nil
        case .guided: "Guided Upright"
        case .quad: "4-Corner"
        }
    }
}

/// An edit a jump was for: where it is, so its page opens on it, and which row answers (`RevealedEdit`).
enum InspectorDestination: Hashable {
    case curve(ToneCurves.Channel), mask(UUID), removal(UUID)
    /// A slider's row, on Light, Color, Detail, Lens or Crop.
    case slider(ManualAdjustments.Slider)
    /// Crop's controls that are no slider, each on the face that has it: the aspect the crop is drawn to, Constrain to Image's
    /// switch, the turns and flips, and the warp's two tools.
    case crop, constrainToImage, orientation, warp
    /// Lens's Distortion switch, on its heading, over the Amount it lets move.
    case distortion

    var section: AdjustInspectorTab {
        switch self {
        case .curve: .curve
        case .mask: .masks
        case .removal: .remove
        case .slider(let slider): AdjustInspectorTab.focus(of: slider)
        case .crop, .constrainToImage, .orientation, .warp: .crop
        case .distortion: .lens
        }
    }

    var channel: ToneCurves.Channel? {
        if case .curve(let channel) = self { return channel }
        return nil
    }

    var removal: UUID? {
        if case .removal(let id) = self { return id }
        return nil
    }

    /// The face of Crop's page that has it, for an edit of Crop's.
    var cropFace: CropFace? {
        switch self {
        case .crop, .constrainToImage, .orientation, .slider(.geometry(.straighten)): .crop
        case .warp, .slider(.geometry(_)): .perspective
        default: nil
        }
    }

    /// Where a click on `item`'s line goes.
    init(_ item: InspectorEdits.Line.Item) {
        self = switch item {
        case .slider(let slider): .slider(slider)
        case .curve(let channel): .curve(channel)
        case .mask(let id): .mask(id)
        case .removal(let id): .removal(id)
        case .crop: .crop
        case .constrainToImage: .constrainToImage
        case .orientation: .orientation
        case .warp: .warp
        case .distortion: .distortion
        case .hueRange(let low, _): .slider(.lens(low))
        }
    }
}

extension RollModel {
    func inspectorEdits(for frame: Frame) -> InspectorEdits {
        let values = manualAdjustments(for: frame)
        guard let printedLight, printedLight.frame == frame.url else { return inspectorEdits(of: values, for: frame) }
        return inspectorEdits(of: values.setting(.sliders, from: printedLight.values), for: frame)
    }

    /// Edits of `values` on `frame`, where the crop a turned picture is left with uncropped is no crop of the person's.
    func inspectorEdits(of values: ManualAdjustments, for frame: Frame) -> InspectorEdits {
        let geometry = values.geometry
        // Only a crop that is not the whole picture, kept inside it by Constrain to Image, can be the turn's own: nothing else
        // is worth solving for.
        guard geometry.constrainToImage, !geometry.crop.isFull, geometry.straightenReference == nil else { return InspectorEdits(values) }
        return InspectorEdits(values, restingCrop: restingCrop(of: geometry, for: frame))
    }

    /// The crop `geometry`'s turn and warp leave of the whole picture in its own shape (`uncroppedGeometry`), solved once for
    /// each turn: Edits, the spine's summary and each of its eight dots ask at every step of a drag of any slider, and the
    /// answer moves only with the turn, the warp and the frame's size.
    func restingCrop(of geometry: GeometrySettings, for frame: Frame) -> GeometrySettings.CropRect {
        let turn = geometry.settingCrop(.full), size = cropSourceSize(for: frame)
        let (width, height) = (size.width, size.height)
        if let memo = restingCropMemo, memo.turn == turn, memo.width == width, memo.height == height { return memo.crop }
        let crop = uncroppedGeometry(geometry, for: frame).crop
        restingCropMemo = RestingCropMemo(turn: turn, width: width, height: height, crop: crop)
        return crop
    }

    /// `geometry` with its crop back to the whole picture in the picture's own shape: fitted inside the turned and warped
    /// picture while Constrain to Image is on, as a Straighten move fits it, so a straightened frame is left no corner its
    /// picture does not cover, and the whole canvas while it is off. The turn, the warp and the constraint are kept. What
    /// Edits' Crop line clears to.
    func uncroppedGeometry(_ geometry: GeometrySettings, for frame: Frame) -> GeometrySettings {
        let full = geometry.settingCrop(.full)
        let size = cropSourceSize(for: frame)
        let original = (try? full.settingAspectLock(.original)) ?? full
        return (try? original.straightened(to: geometry.straighten, sourceWidth: size.width, sourceHeight: size.height)) ?? geometry
    }

    /// Edits' lines for `section` of `frame`, with the masks' and the removals' own names.
    func inspectorEditLines(in section: AdjustInspectorTab, of edits: InspectorEdits, for frame: Frame) -> [InspectorEdits.Line] {
        switch section {
        case .masks:
            edits.lines(in: section, maskNames: Dictionary(edits.masks.map { ($0.id, maskName($0.id, for: frame)) }) { first, _ in first })
        case .remove: edits.lines(in: section, removals: removalRows(for: frame))
        default: edits.lines(in: section)
        }
    }

    /// A line of Edits cleared: that one edit back where the frame's starting point has it, as its own control's reset does it,
    /// one undo step. A mask and a removal are deleted, since having them is the edit.
    func clearInspectorEdit(_ item: InspectorEdits.Line.Item, for frame: Frame) {
        guard canAdjust(frame) else { return }
        endLightAdjusting(for: frame)
        switch item {
        case .slider(.geometry(let control)):
            let current = geometrySettings(for: frame)
            if let cleared = try? current.setting(control, to: control.defaultValue) { clearTurn(to: cleared, from: current, for: frame) }
        case .slider(let slider):
            beginLightAdjusting(for: frame)
            moveLight(slider, to: AdjustmentSliderSpec.light(slider).defaultValue, for: frame)
            endLightAdjusting(for: frame)
        case .curve(let channel):
            if let cleared = try? manualAdjustments(for: frame).curves.setting(channel, to: .identity) { setToneCurves(cleared, for: frame) }
        case .mask(let id): deleteMask(id, for: frame)
        case .removal(let id): deleteRemoval(id, on: frame)
        case .crop:
            setGeometry(uncroppedGeometry(geometrySettings(for: frame), for: frame), for: frame)
        case .constrainToImage:
            setConstrainToImage(true, for: frame)
        case .orientation:
            setGeometry(geometrySettings(for: frame).settingOrientation(.identity), for: frame)
        case .warp:
            let current = geometrySettings(for: frame)
            if current.warpMode != .sliders, let cleared = try? current.settingWarpMode(.sliders) {
                clearTurn(to: cleared, from: current, for: frame)
            }
            letGoOfWarpTools()
        case .distortion:
            setDistortion(LensSettings.default.distortion.isOn, for: frame)
        case .hueRange(let low, let high):
            resetLensHue(low: low, high: high, for: frame)
        }
    }

    /// A saved Straighten reference distinguishes an automatic trim from an intentional one, even
    /// when both end up the same size. Older edits and perspective corrections use the visible fit.
    private func clearTurn(to cleared: GeometrySettings, from current: GeometrySettings, for frame: Frame) {
        let size = cropSourceSize(for: frame)
        let (width, height) = (size.width, size.height)
        if current.straightenReference != nil, cleared.straighten != current.straighten {
            guard let restored = try? current.straightened(to: cleared.straighten, sourceWidth: width, sourceHeight: height) else { return }
            setGeometry(restored, for: frame)
            return
        }
        // With a reference the question is answered, as it is for Edits' Crop line (`InspectorEdits.isCropped`): a trim
        // of the person's that lands on the turn's own fit is still theirs.
        let showedNoCrop = current.straightenReference.map(\.isFull) ?? (current.constrainToImage && !current.crop.isFull
            && CropInteraction.isFit(current.crop, restingCrop(of: current, for: frame)))
        let next = keptInside(showedNoCrop ? cleared.settingCrop(.full) : cleared, sourceWidth: width, sourceHeight: height)
        guard (try? ResolvedGeometry(next, sourceWidth: width, sourceHeight: height, applyCrop: false)) != nil else { return }
        setGeometry(next, for: frame)
    }

    /// The warp back to the Transform sliders, with any guide half drawn let go: Clear on Crop's Perspective face. The sliders
    /// come back as they were, keystone and all, so while Constrain to Image is on a crop they leave uncovered is brought
    /// inside their picture (`keptInside`).
    func clearWarp(for frame: Frame) {
        let current = geometrySettings(for: frame)
        if current.warpMode != .sliders, let updated = try? current.settingWarpMode(.sliders) {
            let (width, height) = FrameAspect.sourceDimensions(for: frame)
            setGeometry(keptInside(updated, sourceWidth: width, sourceHeight: height), for: frame)
        }
        letGoOfWarpTools()
    }

    /// `geometry` as a clearing leaves it while Constrain to Image is on: a crop the picture covers stays exactly as it is,
    /// whatever its shape, and only a crop it leaves uncovered is brought inside, only shrinking, in its aspect lock's shape
    /// (`GeometrySettings.constrained`). The clearing changes the picture, not the person's framing.
    private func keptInside(_ geometry: GeometrySettings, sourceWidth: Int, sourceHeight: Int) -> GeometrySettings {
        let resolved = try? ResolvedGeometry(geometry, sourceWidth: sourceWidth, sourceHeight: sourceHeight, applyCrop: false)
        guard geometry.constrainToImage, resolved?.containsCrop(geometry.crop) != true else { return geometry }
        return geometry.constrained(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }

    /// The warp's tools put down, and a guide half drawn let go, as a warp cleared leaves them.
    private func letGoOfWarpTools() {
        cropEditor.pendingFirstGuide = nil
        cropEditor.validationMessage = nil
        cropEditor.activeTool = .crop
    }
}
