import Foundation
import Metal

struct LocalMaskSlices: Sendable, Equatable {
    var slice0 = SIMD4<Float>.zero
    var slice1 = SIMD4<Float>.zero
    var slice2 = SIMD4<Float>.zero
    var slice3 = SIMD4<Float>.zero

    subscript(slot: Int) -> Float {
        get {
            switch slot / MaskCoverage.masksPerSlice {
            case 0: slice0[slot % MaskCoverage.masksPerSlice]
            case 1: slice1[slot % MaskCoverage.masksPerSlice]
            case 2: slice2[slot % MaskCoverage.masksPerSlice]
            default: slice3[slot % MaskCoverage.masksPerSlice]
            }
        }
        set {
            switch slot / MaskCoverage.masksPerSlice {
            case 0: slice0[slot % MaskCoverage.masksPerSlice] = newValue
            case 1: slice1[slot % MaskCoverage.masksPerSlice] = newValue
            case 2: slice2[slot % MaskCoverage.masksPerSlice] = newValue
            default: slice3[slot % MaskCoverage.masksPerSlice] = newValue
            }
        }
    }
}

struct LocalMaskParameters: Sendable, Equatable {
    var exposure = LocalMaskSlices()
    var highlights = LocalMaskSlices()
    var shadows = LocalMaskSlices()
    var contrast = LocalMaskSlices()
    var whites = LocalMaskSlices()
    var blacks = LocalMaskSlices()
    var maskCount: UInt32 = 0
    var sliceCount: UInt32 = 0
    var referenceOffset: Float = 0
    var tableStart: Float = 0
    var tableScale: Float = 0
    var panelHighlights: Float = 0
    var panelShadows: Float = 0
    var highlightsFade: Float = 0
    var shadowsFade: Float = 0
    var localAny: UInt32 = 0
    var toneAny: UInt32 = 0
    var balanceAny: UInt32 = 0
    var warmth = LocalMaskSlices()
    var magenta = LocalMaskSlices()
    var warmthAxis = SIMD4<Float>.zero
    var magentaAxis = SIMD4<Float>.zero

    init(coverageOnly sliceCount: Int) { self.sliceCount = UInt32(sliceCount) }

    init(masks: MaskSet, sliceCount: Int, start: Float, step: Float, referenceOffset: Float, panel: LocalScene.Panel,
         printExposure: PrintExposureMap? = nil) {
        for (slot, mask) in masks.masks.enumerated() {
            exposure[slot] = mask.scaledValue(for: .exposure)
            highlights[slot] = mask.scaledValue(for: .highlights)
            shadows[slot] = mask.scaledValue(for: .shadows)
            contrast[slot] = mask.scaledValue(for: .contrast)
            whites[slot] = mask.scaledValue(for: .whites)
            blacks[slot] = mask.scaledValue(for: .blacks)
            if highlights[slot] != 0 || shadows[slot] != 0 { localAny = 1 }
            if contrast[slot] != 0 || whites[slot] != 0 || blacks[slot] != 0 { toneAny = 1 }
            let balance = mask.scaledBalance
            warmth[slot] = balance.warmth
            magenta[slot] = balance.magenta
            if !balance.isNeutral { balanceAny = 1 }
        }
        maskCount = UInt32(masks.count)
        self.sliceCount = UInt32(sliceCount)
        self.referenceOffset = referenceOffset
        tableStart = start
        tableScale = 1 / step
        panelHighlights = panel.highlights
        panelShadows = panel.shadows
        highlightsFade = panel.highlightsFade
        shadowsFade = panel.shadowsFade
        warmthAxis = SIMD4(printExposure?.offset(along: MaskBalance.warmthAxis) ?? .zero, 0)
        magentaAxis = SIMD4(printExposure?.offset(along: MaskBalance.magentaAxis) ?? .zero, 0)
    }
}

struct LocalMaskRefinement: Sendable, Equatable {
    var refined: UInt32 = 0
    var invert: UInt32 = 0
    var composed: UInt32 = 0
    var composedSlots: UInt32 = 0
    var slot = SIMD4<UInt32>.zero
}

final class LocalMaskPipelines: @unchecked Sendable {
    let negative: MTLComputePipelineState
    let negativeHalation: MTLComputePipelineState
    let negativeToned: MTLComputePipelineState
    let negativeHalationToned: MTLComputePipelineState
    let halationSource: MTLComputePipelineState
    let halationMix: MTLComputePipelineState
    let core: MTLComputePipelineState
    let coverageProbe: MTLComputePipelineState
    let coverageRegion: MTLComputePipelineState
    let refinedPlaceholder: MTLTexture

    init(device: MTLDevice) throws {
        let library = try device.makeLibrary(source: try ShaderSource.localMaskLibrary(), options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw GPUError.shaderFunctionMissing(name) }
            return try device.makeComputePipelineState(function: function)
        }
        negative = try pipeline(ShaderSource.localMaskName("apply_lut3d"))
        negativeHalation = try pipeline(ShaderSource.localMaskName("apply_lut3d_halation"))
        negativeToned = try pipeline(ShaderSource.localMaskName("apply_lut3d_toned"))
        negativeHalationToned = try pipeline(ShaderSource.localMaskName("apply_lut3d_halation_toned"))
        halationSource = try pipeline(ShaderSource.localMaskName("halation_source"))
        halationMix = try pipeline(ShaderSource.localMaskName("halation_mix"))
        core = try pipeline("local_mask_core")
        coverageProbe = try pipeline("local_mask_coverage_probe")
        coverageRegion = try pipeline("local_mask_coverage_region")
        refinedPlaceholder = try GPU.makeTexture(device: device, width: 1, height: 1, usage: .shaderRead)
    }

    func negative(halation: Bool, toned: Bool) -> MTLComputePipelineState {
        toned ? (halation ? negativeHalationToned : negativeToned) : (halation ? negativeHalation : negative)
    }
}

struct LocalMaskTables {
    let buffer: MTLBuffer
    let start: Float
    let step: Float
    let referenceOffset: Float
    let bounds: LocalMaskBounds
}

struct LocalMaskBounds: Sendable, Equatable {
    private var highest: [Float] = []
    private var lowest: [Float] = []

    init(_ scene: LocalScene) {
        typealias L = LocalScene.Layout
        for table in LocalScene.Table.allCases {
            for knot in 0..<L.knots {
                let row = scene.tables[(table.offset + knot * L.samples)..<(table.offset + (knot + 1) * L.samples)]
                highest.append(row.max() ?? 0)
                lowest.append(row.min() ?? 0)
            }
        }
    }

    private static func index(_ table: LocalScene.Table) -> Int { LocalScene.Table.allCases.firstIndex(of: table) ?? 0 }

    private func most(_ table: LocalScene.Table, from low: Float, to high: Float) -> Float {
        typealias L = LocalScene.Layout
        let axis = table.axis, last = Float(L.knots - 1), base = Self.index(table) * L.knots
        let first = Int(min(max((low - axis.start) / axis.spacing, 0), last).rounded(.down))
        let final = Int(min(max((high - axis.start) / axis.spacing, 0), last).rounded(.up))
        return highest[(base + first)...(base + final)].max() ?? 0
    }

    private func least(_ table: LocalScene.Table, at value: Float) -> Float {
        typealias L = LocalScene.Layout
        let axis = table.axis, last = Float(L.knots - 1), base = Self.index(table) * L.knots
        let position = min(max((value - axis.start) / axis.spacing, 0), last)
        return min(lowest[base + Int(position.rounded(.down))], lowest[base + Int(position.rounded(.up))])
    }

    func maximumGain(masks: [Mask], panel: LocalScene.Panel, panelGain: Float) -> Float {
        func range(_ control: ManualAdjustments.Control) -> (low: Float, high: Float) {
            masks.reduce((Float(0), Float(0))) { sum, mask in
                let value = mask.scaledValue(for: control)
                return (sum.0 + min(value, 0), sum.1 + max(value, 0))
            }
        }
        func move(_ table: LocalScene.Table, _ control: ManualAdjustments.Control, panel value: Float, fade: Float) -> Float {
            let reach = range(control)
            guard reach.low != 0 || reach.high != 0 else { return 0 }
            var gain = max(0, most(table, from: value + reach.low, to: value + reach.high))
            if value != 0 { gain += max(0, -least(table, at: value)) * max(1, 1 + fade) }
            return gain
        }
        func plain(_ table: LocalScene.Table, _ control: ManualAdjustments.Control) -> Float {
            let reach = range(control)
            guard reach.low != 0 || reach.high != 0 else { return 0 }
            return max(0, most(table, from: reach.low, to: reach.high))
        }
        let whites = range(.whites), blacks = range(.blacks)
        var ends = plain(.whites, .whites) + plain(.blacks, .blacks)
        if (whites.low != 0 || whites.high != 0) && blacks.low < 0 { ends = max(ends, ManualToneTables.gainLimit) }
        let total = panelGain + move(.highlights, .highlights, panel: panel.highlights, fade: panel.highlightsFade)
            + move(.shadows, .shadows, panel: panel.shadows, fade: panel.shadowsFade) + plain(.contrast, .contrast) + ends
        return min(total, LocalScene.gainLimit)
    }

    static func maximumExposure(masks: [Mask]) -> Float {
        min(masks.reduce(0) { $0 + max($1.scaledValue(for: .exposure), 0) }, LocalScene.exposureLimit)
    }
}

struct LocalMaskInputs {
    static let storageStopsLimit: Float = 16

    let pipelines: LocalMaskPipelines
    let coverage: MaskCoverage
    let tables: MTLBuffer
    var parameters: LocalMaskParameters
    var refinement = LocalMaskRefinement()
    var refinedCoefficients: [MTLTexture?] = [nil, nil, nil, nil]
    let maximumExposure: Float
    let maximumGain: Float

    func bind(to encoder: MTLComputeCommandEncoder) {
        var block = parameters, refine = refinement
        encoder.setTexture(coverage.texture, index: 5)
        for (index, texture) in refinedCoefficients.enumerated() {
            encoder.setTexture(texture ?? pipelines.refinedPlaceholder, index: 6 + index)
        }
        encoder.setBuffer(tables, offset: 0, index: 5)
        encoder.setBytes(&block, length: MemoryLayout<LocalMaskParameters>.stride, index: 6)
        encoder.setBytes(&refine, length: MemoryLayout<LocalMaskRefinement>.stride, index: 7)
    }
}

extension LocalMaskInputs {
    mutating func refinePerPixel(_ masks: MaskSet, session: MaskRefinementSession) throws {
        guard session.perPixel else { return }
        let composed = coverage.slots.composed
        for (index, plan) in MaskRefiner.perPixelPlan(masks.masks).enumerated() {
            refinedCoefficients[index] = try session.coefficients(for: plan.selection)
            refinement.refined |= 1 << UInt32(index)
            refinement.slot[index] = UInt32(plan.slot)
            if plan.composedLow != nil {
                guard let fields = composed.first(where: { $0.mask == plan.slot }) else { preconditionFailure("MaskSlots placed it") }
                refinement.composed |= 1 << UInt32(index)
                refinement.composedSlots |= UInt32(fields.low) << UInt32(4 * index)
            } else if plan.inverted {
                refinement.invert |= 1 << UInt32(index)
            }
        }
    }
}

extension MaskRefiner {
    public struct PerPixel: Sendable, Equatable {
        public let slot: Int
        public let selection: SmartSelection
        public let inverted: Bool
        public let composedLow: Int?
    }

    public static func perPixelSelection(_ mask: Mask) -> (selection: SmartSelection, inverted: Bool, alone: Bool)? {
        guard mask.isEnabled, mask.scaledValue(for: .exposure) != 0 || !mask.scaledBalance.isNeutral else { return nil }
        let smart = mask.components.indices.filter { if case .smart = mask.components[$0].shape { return true } else { return false } }
        guard smart.count == 1, case .smart(let selection) = mask.components[smart[0]].shape, selection.raster != nil,
              selection.feather == 0 else { return nil }
        let component = mask.components[smart[0]]
        let alone = mask.components.count == 1 && component.operation == .add
        return (selection, component.invert != selection.kind.invertsSeed, alone)
    }

    public static func perPixelPlan(_ masks: [Mask]) -> [PerPixel] {
        var plan: [PerPixel] = [], next = masks.count
        for (slot, mask) in masks.enumerated() where plan.count < perPixelLimit {
            guard let made = perPixelSelection(mask) else { continue }
            if made.alone {
                plan.append(PerPixel(slot: slot, selection: made.selection, inverted: made.inverted, composedLow: nil))
            } else if next + 2 <= MaskSet.maximumMasks {
                plan.append(PerPixel(slot: slot, selection: made.selection, inverted: false, composedLow: next))
                next += 2
            }
        }
        return plan
    }

    public static func perPixelSlots(_ masks: [Mask]) -> [Int] { perPixelPlan(masks).map(\.slot) }
}

extension Mask {
    public var readsSmartSelection: Bool {
        isEnabled && components.contains { if case .smart = $0.shape { return true } else { return false } }
    }

    public var readsMeasuredStroke: Bool {
        isEnabled && components.contains { if case .brush(let paint) = $0.shape { return paint.strokes.contains(where: \.followEdges) } else { return false } }
    }
}

extension LinearFrame {
    public var maskPicture: MaskSpace {
        get throws { try picture ?? MaskSpace(width: width, height: height) }
    }
}
