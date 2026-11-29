import ArgentCore
import Foundation
import Testing
@testable import ArgentApp

@Suite struct LocalizedNumberEntryTests {
    @Test(arguments: ["sv_SE", "fi_FI", "nb_NO", "ar_EG", "fa_IR"])
    func exposureAcceptsItsFormattedValue(locale identifier: String) {
        let locale = Locale(identifier: identifier)
        let style = FloatingPointFormatStyle<Float>.number
            .precision(.fractionLength(2)).sign(strategy: .always(includingZero: false)).locale(locale)
        for value: Float in [-1.25, 0, 1.25] {
            let text = value.formatted(style)
            #expect(ManualAdjustmentNumberInput.resolve(text, control: .exposure,
                startingAt: .identity, current: .identity, locale: locale) == .value(value), "\(identifier) \(text)")
        }
    }

    @Test func localizedEditsStillValidateTheWholeValueBeforeSnapping() {
        let locale = Locale(identifier: "ar_EG")
        let style = FloatingPointFormatStyle<Float>.number
            .precision(.fractionLength(3)).sign(strategy: .always(includingZero: false)).locale(locale)
        let edited = Float(-1.256).formatted(style)
        #expect(ManualAdjustmentNumberInput.resolve(" \(edited) ", control: .exposure,
            startingAt: .identity, current: .identity, locale: locale) == .value(-1.26))
        for text in [edited + "x", edited + "\0x", edited + "٫٠", Float(5.001).formatted(style)] {
            #expect(ManualAdjustmentNumberInput.resolve(text, control: .exposure,
                startingAt: .identity, current: .identity, locale: locale) == .invalid, "\(text)")
        }
    }

    @Test(arguments: ["sv_SE", "ar_EG", "fa_IR"])
    func exposureStillAcceptsASCII(locale identifier: String) {
        let locale = Locale(identifier: identifier)
        for (text, value) in [("-1.25", Float(-1.25)), ("+1.25", 1.25)] {
            #expect(ManualAdjustmentNumberInput.resolve(text, control: .exposure,
                startingAt: .identity, current: .identity, locale: locale) == .value(value), "\(identifier) \(text)")
        }
    }
}
