import ArgentCore
import ArgentRoll
import Foundation

enum AdjustInspectorTab: String, CaseIterable, Sendable {
    case light, color, detail, curve, masks, remove, crop, lens

    static let showsRemove = true
    static var groups: [[AdjustInspectorTab]] {
        [[.light, .color, .detail, .curve], [.masks] + (showsRemove ? [.remove] : []), [.crop, .lens]]
    }
    static var allCases: [AdjustInspectorTab] { groups.flatMap { $0 } }

    static let storageKey = "adjustInspectorTab"
    static let legacyCurvesKey = "manualInspectorCurves"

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

    var sliders: [ManualAdjustments.Slider] {
        switch self {
        case .light: ManualAdjustments.Control.allCases.map(ManualAdjustments.Slider.light)
        case .color: PrintBalance.Control.allCases.map(ManualAdjustments.Slider.balance) + Self.colorPresence.map(ManualAdjustments.Slider.presence)
        case .detail: Self.detailPresence.map(ManualAdjustments.Slider.presence)
        case .curve, .masks, .remove, .crop, .lens: []
        }
    }

    static let colorPresence = Presence.Control.allCases.filter { $0.placement == .print }
    static let detailPresence = Presence.Control.allCases.filter { $0.placement == .scene }

    static func focus(of slider: ManualAdjustments.Slider) -> AdjustInspectorTab {
        switch slider {
        case .light: .light
        case .balance: .color
        case .presence(let control): control.placement == .print ? .color : .detail
        case .lens: .lens
        case .geometry: .crop
        }
    }

    var showsHistogram: Bool { self == .light || self == .color || self == .detail }
}

extension AdjustInspectorTab {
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

    static let removeKey = KeyChord("q")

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

enum AdjustInspectorPage: Hashable, Sendable {
    case focus(AdjustInspectorTab)
    case edits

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

    static let editsSymbol = "list.bullet"
    static let editsHelp = "Everything this frame holds of its own, each a click from its control (⌥⌘9)"
}

struct AdjustInspectorNavigation: Equatable {
    private(set) var preferredSection: AdjustInspectorTab
    private(set) var showsEdits = false
    private(set) var destination: InspectorDestination?
    private(set) var previousSection: AdjustInspectorTab?
    private(set) var travel = 1

    init(preferredSection: AdjustInspectorTab = .light) {
        self.preferredSection = preferredSection
    }

    var openSection: AdjustInspectorTab? { showsEdits ? nil : preferredSection }

    var page: AdjustInspectorPage { showsEdits ? .edits : .focus(preferredSection) }

    mutating func open(_ section: AdjustInspectorTab) {
        go(to: .focus(section))
    }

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
    func openInspectorSection(_ section: AdjustInspectorTab, for frame: Frame) {
        guard openAdjustSection != section else { return }
        endLightAdjusting(for: frame)
        inspectorNavigation.open(section)
    }

    func openInspectorEdits(for frame: Frame) {
        guard !inspectorNavigation.showsEdits else { return }
        endLightAdjusting(for: frame)
        inspectorNavigation.showEdits()
    }
}

struct InspectorEdits {
    let sliders: [ManualAdjustments.Slider]
    let curves: [ToneCurves.Channel]
    let lens: [LensSettings.Control]
    let distortionChanged: Bool
    let masks: [Mask]
    let removals: [Removal]
    let geometry: GeometrySettings
    let geometryControls: [GeometrySettings.Control]
    let isCropped: Bool
    private let values: ManualAdjustments

    var holdsCrop: Bool { isCropped || geometry.aspectLock != .original }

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

    func sliders(in section: AdjustInspectorTab) -> [ManualAdjustments.Slider] {
        sliders.filter { AdjustInspectorTab.focus(of: $0) == section }
    }

    func count(in section: AdjustInspectorTab) -> Int {
        switch section {
        case .light, .color, .detail: return sliders(in: section).count
        case .curve: return curves.count
        case .masks: return masks.count
        case .lens:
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

    struct Line: Identifiable, Hashable {
        enum Item: Hashable {
            case slider(ManualAdjustments.Slider)
            case curve(ToneCurves.Channel)
            case mask(UUID)
            case removal(UUID)
            case crop
            case constrainToImage
            case orientation
            case warp
            case distortion
            case hueRange(low: LensSettings.Control, high: LensSettings.Control)
        }

        let item: Item
        let title: String
        let value: String
        var id: Item { item }
    }

    static let hueRanges: [(low: LensSettings.Control, high: LensSettings.Control, title: String)] = [
        (.purpleHueLow, .purpleHueHigh, "Purple Hue"), (.greenHueLow, .greenHueHigh, "Green Hue"),
    ]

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

    static func lensTitle(_ control: LensSettings.Control) -> String {
        switch control {
        case .distortion: "Distortion Amount"
        case .vignette: "Vignetting Amount"
        case .vignetteMidpoint: "Vignetting Midpoint"
        default: control.title
        }
    }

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
    var inspectorTitle: String? {
        switch self {
        case .sliders: nil
        case .guided: "Guided Upright"
        case .quad: "4-Corner"
        }
    }
}

enum InspectorDestination: Hashable {
    case curve(ToneCurves.Channel), mask(UUID), removal(UUID)
    case slider(ManualAdjustments.Slider)
    case crop, constrainToImage, orientation, warp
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

    var cropFace: CropFace? {
        switch self {
        case .crop, .constrainToImage, .orientation, .slider(.geometry(.straighten)): .crop
        case .warp, .slider(.geometry(_)): .perspective
        default: nil
        }
    }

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

    func inspectorEdits(of values: ManualAdjustments, for frame: Frame) -> InspectorEdits {
        let geometry = values.geometry
        guard geometry.constrainToImage, !geometry.crop.isFull, geometry.straightenReference == nil else { return InspectorEdits(values) }
        return InspectorEdits(values, restingCrop: restingCrop(of: geometry, for: frame))
    }

    func restingCrop(of geometry: GeometrySettings, for frame: Frame) -> GeometrySettings.CropRect {
        let turn = geometry.settingCrop(.full), size = cropSourceSize(for: frame)
        let (width, height) = (size.width, size.height)
        if let memo = restingCropMemo, memo.turn == turn, memo.width == width, memo.height == height { return memo.crop }
        let crop = uncroppedGeometry(geometry, for: frame).crop
        restingCropMemo = RestingCropMemo(turn: turn, width: width, height: height, crop: crop)
        return crop
    }

    func uncroppedGeometry(_ geometry: GeometrySettings, for frame: Frame) -> GeometrySettings {
        let full = geometry.settingCrop(.full)
        let size = cropSourceSize(for: frame)
        let original = (try? full.settingAspectLock(.original)) ?? full
        return (try? original.straightened(to: geometry.straighten, sourceWidth: size.width, sourceHeight: size.height)) ?? geometry
    }

    func inspectorEditLines(in section: AdjustInspectorTab, of edits: InspectorEdits, for frame: Frame) -> [InspectorEdits.Line] {
        switch section {
        case .masks:
            edits.lines(in: section, maskNames: Dictionary(edits.masks.map { ($0.id, maskName($0.id, for: frame)) }) { first, _ in first })
        case .remove: edits.lines(in: section, removals: removalRows(for: frame))
        default: edits.lines(in: section)
        }
    }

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

    private func clearTurn(to cleared: GeometrySettings, from current: GeometrySettings, for frame: Frame) {
        let size = cropSourceSize(for: frame)
        let (width, height) = (size.width, size.height)
        if current.straightenReference != nil, cleared.straighten != current.straighten {
            guard let restored = try? current.straightened(to: cleared.straighten, sourceWidth: width, sourceHeight: height) else { return }
            setGeometry(restored, for: frame)
            return
        }
        let showedNoCrop = current.straightenReference.map(\.isFull) ?? (current.constrainToImage && !current.crop.isFull
            && CropInteraction.isFit(current.crop, restingCrop(of: current, for: frame)))
        let next = keptInside(showedNoCrop ? cleared.settingCrop(.full) : cleared, sourceWidth: width, sourceHeight: height)
        guard (try? ResolvedGeometry(next, sourceWidth: width, sourceHeight: height, applyCrop: false)) != nil else { return }
        setGeometry(next, for: frame)
    }

    func clearWarp(for frame: Frame) {
        let current = geometrySettings(for: frame)
        if current.warpMode != .sliders, let updated = try? current.settingWarpMode(.sliders) {
            let (width, height) = FrameAspect.sourceDimensions(for: frame)
            setGeometry(keptInside(updated, sourceWidth: width, sourceHeight: height), for: frame)
        }
        letGoOfWarpTools()
    }

    private func keptInside(_ geometry: GeometrySettings, sourceWidth: Int, sourceHeight: Int) -> GeometrySettings {
        let resolved = try? ResolvedGeometry(geometry, sourceWidth: sourceWidth, sourceHeight: sourceHeight, applyCrop: false)
        guard geometry.constrainToImage, resolved?.containsCrop(geometry.crop) != true else { return geometry }
        return geometry.constrained(sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }

    private func letGoOfWarpTools() {
        cropEditor.pendingFirstGuide = nil
        cropEditor.validationMessage = nil
        cropEditor.activeTool = .crop
    }
}
