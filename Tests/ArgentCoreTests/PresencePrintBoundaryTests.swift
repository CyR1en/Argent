import Testing
@testable import ArgentCore

@Suite struct PresencePrintBoundaryTests {
    /// Rec. 2020 red clips ProPhoto blue to zero. Sweep levels because Metal's fast division can round V/V above 1
    /// for only some V. At the other end, the recorded matrices give Rec. 2020 and ProPhoto slightly different greys.
    @Test func vibranceMatchesTheReferenceAtBothEndsOfSaturation() throws {
        let reds = (1...256).map { SIMD3<Float>(Float($0) / 256, 0, 0) }
        let grey = SIMD3<Float>(repeating: 0.18)
        for constants in PresenceConstants.all {
            let proPhotoGrey = constants.vibrance.fromProPhoto.applied(to: grey)
            let pixels = reds + [.zero, grey, grey + SIMD3(0, 0, 0.0001), proPhotoGrey, proPhotoGrey - SIMD3(0.0001, 0, 0)]
            for (saturation, vibrance): (Float, Float) in [(0, 100), (0, -100), (100, -50), (-100, 100)] {
                let presence = try Presence([.saturation: saturation, .vibrance: vibrance], version: constants.version)
                let q = try PresencePrint.parameters(presence, constants: constants, stockID: "kodak-colorplus-200")
                for (rgb, gpu) in zip(pixels, try PresencePrintTests.kernel(pixels, q)) {
                    let cpu = PresencePrint.applying(to: rgb, parameters: q)
                    #expect(PresencePrintTests.largest(gpu - cpu) <= 1e-5 * max(1, PresencePrintTests.largest(cpu)),
                            "\(constants.version) saturation \(saturation) vibrance \(vibrance) at \(rgb) gave \(gpu), expected \(cpu)")
                }
            }
        }
    }
}
