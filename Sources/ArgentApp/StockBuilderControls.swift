import AppKit
import ArgentCore
import ArgentRoll
import SwiftUI

/// A hue round Oklab's a and b, in degrees, as a colour to draw with. The Stock Builder's split tone and colour mixer count their
/// hues there (`CustomStockCompiler`), so a track or a dot drawn from here shows the hue the stock takes.
enum OklabHue {
    /// As vivid as every hue can be drawn at `srgb`'s lightness: past 0.12 the cyans leave sRGB, and a hue cut to fit is
    /// another hue.
    static let vivid: Float = 0.12

    /// The hue at a lightness that reads on either theme's panel, as gamma-encoded sRGB, each 0 to 1.
    static func srgb(_ degrees: Float, lightness: Float = 0.74, chroma: Float = vivid) -> SIMD3<Float> {
        let angle = degrees * .pi / 180
        let a = chroma * cos(angle), b = chroma * sin(angle)
        let l = lightness + 0.3963377774 * a + 0.2158037573 * b
        let m = lightness - 0.1055613458 * a - 0.0638541728 * b
        let s = lightness - 0.0894841775 * a - 1.2914855480 * b
        let cone = SIMD3(l * l * l, m * m * m, s * s * s)
        let linear = SIMD3((cone * SIMD3(4.0767416621, -3.3077115913, 0.2309699292)).sum(),
                           (cone * SIMD3(-1.2684380046, 2.6097574011, -0.3413193965)).sum(),
                           (cone * SIMD3(-0.0041960863, -0.7034186147, 1.7076147010)).sum())
        func encoded(_ value: Float) -> Float {
            let x = min(max(value, 0), 1)
            return x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
        }
        return SIMD3(encoded(linear.x), encoded(linear.y), encoded(linear.z))
    }

    static func nsColor(_ degrees: Float, chroma: Float = vivid) -> NSColor {
        let rgb = srgb(degrees, chroma: chroma)
        return NSColor(srgbRed: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
    }

    static func color(_ degrees: Float, chroma: Float = vivid) -> Color { Color(nsColor: nsColor(degrees, chroma: chroma)) }
}

extension CustomStockSpec.SplitTone {
    subscript(zone: StockBuilderControl.Zone) -> CustomStockSpec.Tint {
        get {
            switch zone {
            case .shadows: shadows
            case .midtones: midtones
            case .highlights: highlights
            }
        }
        set {
            switch zone {
            case .shadows: shadows = newValue
            case .midtones: midtones = newValue
            case .highlights: highlights = newValue
            }
        }
    }
}

/// One of the Stock Builder's sliders: what it is called and does, and its value as the panel reads it. A recipe keeps
/// multipliers and fractions (`CustomStockSpec`: Contrast from a quarter to four times, Saturation from none to double), which
/// say little on a slider; the panel shows them as the Adjust inspector shows its own, from zero either way or as an amount out
/// of 100, and this is the one place the two are told apart. A value that was never moved is never written, so a recipe opened
/// and saved again keeps every figure it had.
enum StockBuilderControl: Hashable, Sendable {
    /// The three ranges of tone a split tone colours.
    enum Zone: String, CaseIterable, Sendable {
        case shadows, midtones, highlights

        var title: String { rawValue.capitalized }
    }

    case contrast, shadowToe, highlightShoulder
    case warmth, tint, saturation, vibrance
    case splitHue(Zone), splitStrength(Zone)
    case mixerHue(CustomStockSpec.Hue), mixerSaturation(CustomStockSpec.Hue)
    case grainStrength, grainShadowBias
    case halationStrength, halationGreenShare, halationRadius
    /// The red, green and blue shares of a monochrome stock's light, and of its paper's tone: 0, 1 and 2.
    case monochromeMix(Int), paperTone(Int)

    /// As far as a mixer's hue turns either way, in degrees (`CustomStockCompiler`).
    static let mixerReach: Float = 60

    var title: String {
        switch self {
        case .contrast: "Contrast"
        case .shadowToe: "Shadow toe"
        case .highlightShoulder: "Highlight shoulder"
        case .warmth: "Warmth"
        case .tint: "Tint"
        case .saturation, .mixerSaturation: "Saturation"
        case .vibrance: "Vibrance"
        case .splitHue, .mixerHue: "Hue"
        case .splitStrength, .grainStrength, .halationStrength: "Strength"
        case .grainShadowBias: "Shadow bias"
        case .halationGreenShare: "Green share"
        case .halationRadius: "Radius, µm"
        case .monochromeMix(let channel), .paperTone(let channel): ["Red", "Green", "Blue"][min(max(channel, 0), 2)]
        }
    }

    /// What the control does, which its help tags and VoiceOver's hint begin with.
    var help: String {
        switch self {
        case .contrast: "Separate or soften the print's tones about mid-grey."
        case .shadowToe: "Lift the darkest tones off black, as a film's toe does."
        case .highlightShoulder: "Roll the brightest tones off below white, as a film's shoulder does."
        case .warmth: "Cool or warm every tone of the print."
        case .tint: "Lean every tone of the print toward green or magenta."
        case .saturation: "Mute or intensify every colour alike; at −100 the print is grey."
        case .vibrance: "Mute or intensify muted colours more than vivid ones."
        case .splitHue(let zone): "The colour laid into the \(zone.rawValue)."
        case .splitStrength(let zone): "How much of that colour the \(zone.rawValue) take."
        case .mixerHue(let hue): "Turn the print's \(hue.rawValue)s toward a neighbouring hue."
        case .mixerSaturation(let hue): "Mute or intensify the print's \(hue.rawValue)s."
        case .grainStrength: "How much grain, as a share of the preset's own."
        case .grainShadowBias: "Move grain into the shadows, or out of them."
        case .halationStrength: "How brightly light spreads round a highlight."
        case .halationGreenShare: "How much of the glow is green beside its red: more turns it from red toward orange."
        case .halationRadius: "How far the glow reaches on the film, in micrometres."
        case .monochromeMix(let channel): "How much of the scene's \(["red", "green", "blue"][min(max(channel, 0), 2)]) light the film records."
        case .paperTone(let channel): "The paper's \(["red", "green", "blue"][min(max(channel, 0), 2)]): lower one to tone the print away from it."
        }
    }

    /// The control's value in `recipe`, as the panel reads it. `base` is the stock the recipe derives from, whose own channel
    /// mix a monochrome recipe has until it is given another.
    func value(in recipe: CustomStockSpec, base: Stock?) -> Float {
        switch self {
        case .contrast: 100 * log(max(recipe.contrast, 0.01)) / log(4)
        case .shadowToe: 100 * recipe.shadowToe
        case .highlightShoulder: 100 * recipe.highlightShoulder
        case .warmth: 100 * recipe.warmth
        case .tint: 100 * recipe.tint
        case .saturation: 100 * (recipe.saturation - 1)
        case .vibrance: 100 * recipe.vibrance
        case .splitHue(let zone): recipe.splitTone[zone].hue
        case .splitStrength(let zone): 100 * recipe.splitTone[zone].strength
        case .mixerHue(let hue): recipe.colorShift[hue]?.hue ?? 0
        case .mixerSaturation(let hue): 100 * (recipe.colorShift[hue]?.saturation ?? 0)
        case .grainStrength: 100 * recipe.grain.strength
        case .grainShadowBias: 100 * recipe.grain.shadowBias
        case .halationStrength:
            recipe.halationStrengthRange.upperBound > 0 ? 100 * recipe.halation.strength / recipe.halationStrengthRange.upperBound : 0
        case .halationGreenShare: 100 * recipe.halation.greenShare
        case .halationRadius: recipe.halation.radiusMicrometres
        case .monochromeMix(let channel):
            100 * ((recipe.monochromeMixer ?? recipe.defaultMonochromeMixer(inheriting: base))?[channel] ?? 0)
        case .paperTone(let channel): 100 * (recipe.paperTone?[channel] ?? 1)
        }
    }

    /// Writes `value`, as the panel reads it, into `recipe`.
    func set(_ value: Float, in recipe: inout CustomStockSpec, base: Stock?) {
        switch self {
        case .contrast: recipe.contrast = min(max(pow(4, value / 100), 0.25), 4)
        case .shadowToe: recipe.shadowToe = Self.unit(value)
        case .highlightShoulder: recipe.highlightShoulder = Self.unit(value)
        case .warmth: recipe.warmth = Self.signed(value)
        case .tint: recipe.tint = Self.signed(value)
        case .saturation: recipe.saturation = min(max(1 + value / 100, 0), 2)
        case .vibrance: recipe.vibrance = Self.signed(value)
        case .splitHue(let zone): recipe.splitTone[zone].hue = min(max(value, 0), 360)
        case .splitStrength(let zone): recipe.splitTone[zone].strength = Self.unit(value)
        case .mixerHue(let hue):
            var shift = recipe.colorShift[hue] ?? .init()
            shift.hue = min(max(value, -Self.mixerReach), Self.mixerReach)
            // A hue put back where it was leaves the recipe as it was, with no entry for it.
            recipe.colorShift[hue] = shift == .init() ? nil : shift
        case .mixerSaturation(let hue):
            var shift = recipe.colorShift[hue] ?? .init()
            shift.saturation = Self.signed(value)
            recipe.colorShift[hue] = shift == .init() ? nil : shift
        case .grainStrength: recipe.grain.strength = min(max(value / 100, 0), 2)
        case .grainShadowBias: recipe.grain.shadowBias = Self.signed(value)
        case .halationStrength: recipe.halation.strength = Self.unit(value) * recipe.halationStrengthRange.upperBound
        case .halationGreenShare: recipe.halation.greenShare = Self.unit(value)
        case .halationRadius: recipe.halation.radiusMicrometres = min(max(value, 60), 350)
        case .monochromeMix(let channel):
            guard let inherited = recipe.defaultMonochromeMixer(inheriting: base) else { return }
            var mix = recipe.monochromeMixer ?? inherited
            mix[channel] = Self.unit(value)
            // A film that records no light at all prints nothing: the last channel keeps a little.
            if mix.sum() <= 0 { mix[channel] = 0.01 }
            recipe.monochromeMixer = mix == inherited ? nil : mix
        case .paperTone(let channel):
            var paper = recipe.paperTone ?? SIMD3(repeating: 1)
            paper[channel] = min(max(value / 100, 0), 2)
            recipe.paperTone = paper == SIMD3(repeating: 1) ? nil : paper
        }
    }

    private static func unit(_ value: Float) -> Float { min(max(value / 100, 0), 1) }
    private static func signed(_ value: Float) -> Float { min(max(value / 100, -1), 1) }

    /// The slider: its range and steps, and where it rests, which is the control's value in `foundation`, the recipe its base
    /// gives before anything is moved. Hues and casts draw their track in the colours they give.
    func slider(foundation: CustomStockSpec, base: Stock?) -> AdjustmentSliderSpec {
        let rest = value(in: foundation, base: base)
        func amount(_ range: ClosedRange<Float>, large: Float = 20, tint: AdjustmentSliderSpec.Tint? = nil) -> AdjustmentSliderSpec {
            AdjustmentSliderSpec(title: title, range: range, step: 1, defaultValue: min(max(rest, range.lowerBound), range.upperBound),
                                 polarity: .unipolar, arrowStep: 1, smallKeyStep: 5, largeKeyStep: large, tint: tint)
        }
        func eitherWay(tint: AdjustmentSliderSpec.Tint? = nil, reach: Float = 100) -> AdjustmentSliderSpec {
            AdjustmentSliderSpec(title: title, range: -reach...reach, step: 1, defaultValue: 0, polarity: .bipolar,
                                 arrowStep: 1, smallKeyStep: 5, largeKeyStep: 20, tint: tint)
        }
        switch self {
        case .contrast, .saturation, .vibrance, .grainShadowBias: return eitherWay()
        case .warmth: return eitherWay(tint: .warmth)
        case .tint: return eitherWay(tint: .magenta)
        case .shadowToe, .highlightShoulder, .splitStrength, .halationStrength, .halationGreenShare, .monochromeMix:
            return amount(0...100)
        case .splitHue: return amount(0...360, large: 30, tint: .hue)
        case .mixerHue(let hue): return eitherWay(tint: .hueShift(center: hue.center, reach: Self.mixerReach), reach: Self.mixerReach)
        case .mixerSaturation(let hue): return eitherWay(tint: .chroma(hue: hue.center))
        case .grainStrength, .paperTone: return amount(0...200)
        case .halationRadius: return amount(60...350)
        }
    }
}
