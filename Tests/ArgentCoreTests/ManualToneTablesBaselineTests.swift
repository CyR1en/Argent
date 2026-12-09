import CryptoKit
import Foundation
import Testing
@testable import ArgentCore

/// The panel's tables are what every recorded edit on Light compiler 2026-10-29-1 renders through.
/// `ManualToneTables` was split so `LocalScene` could reuse its transfer and its gain construction;
/// the toy stock's digest was taken on main at 3f67969, before that split, and still holds. The
/// baked stocks' were taken again after the bake changed every stock (see `recorded`).
@Suite struct ManualToneTablesBaselineTests {
    static func edits() throws -> [(ManualAdjustments, Float)] {
        [
            (try ManualAdjustments(contrast: 100), 0),
            (try ManualAdjustments(contrast: -100), 0.4),
            (try ManualAdjustments(highlights: 100), -2),
            (try ManualAdjustments(highlights: -100), 1.25),
            (try ManualAdjustments(shadows: 100), 0),
            (try ManualAdjustments(shadows: -37), 0.8),
            (try ManualAdjustments(whites: 100), 0),
            (try ManualAdjustments(whites: -62.5), 2.5),
            (try ManualAdjustments(blacks: 100), 0),
            (try ManualAdjustments(blacks: -12.5), -0.7),
            (try ManualAdjustments(exposureEV: 0.65, contrast: 40, highlights: -70, shadows: 55, whites: -30, blacks: 20), 1.25),
            (try ManualAdjustments(exposureEV: -1.5, contrast: -100, highlights: 100, shadows: -100, whites: 100, blacks: -100), -2),
        ]
    }

    static let settings = [
        DevelopSettings(),
        DevelopSettings(ratedAt: 200, labBalance: SIMD3(0.1, -0.05, 0.03), printExposure: 0.3),
        DevelopSettings(ratedAt: 1600, printExposure: -0.6),
    ]

    /// Every float the tables hold, for every edit under every setting, in order.
    static func digest(_ stock: Stock) throws -> String {
        var hash = SHA256()
        func add(_ values: [Float]) {
            values.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        for settings in Self.settings {
            for (adjustments, reference) in try edits() {
                let tables = ManualToneTables(adjustments: adjustments, referenceStops: reference, stock: stock, settings: settings)
                add([tables.start, tables.step, tables.globalActive ? 1 : 0, tables.localActive ? 1 : 0])
                add(tables.global); add(tables.local); add(tables.transfer); add(tables.regularized)
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Digests by stock fingerprint (`LightCompilerBaselineTests.fingerprint`). The toy stock's is from main at 3f67969 and
    /// is unchanged. The 14 baked stocks' were recorded on `main` at `e5bca7c7` on 2026-11-23 (macOS 27.2 build 26B123),
    /// with `build/stocks` as baked then. The bake had changed every stock: no fingerprint of the six stocks recorded at
    /// 3f67969 is among today's 14, so those entries were dropped. Scene gamut compression (2026-11-19) acts in the shader
    /// and leaves these tables alone, which the toy stock's unchanged digest shows. Two pairs of stocks, told apart by other
    /// numbers, make the same tables and so the same digest: kodak-colorplus-200 and kodak-gold-200, and kodak-portra-160
    /// and kodak-portra-160-natural.
    static let recorded: [String: String] = [
        "c57831f42cf2fff7": "d642e2514e54f24fc14ddafaa7083ee56cfbde83bb9a482b6afadfc3247c1c3f", // light-toy
        "949d6164d3351a62": "7140cd3b597a8315df722f3f50f35c0a3e4d4b96ccd3809be8d027673bbf9535", // cinestill-800t
        "a6da1896b2b4f9b5": "e4229da01bf19067e5f78c740d4c379947d3003945fd4320388271ad685958de", // fujifilm-c200
        "ab3fc45ad153d406": "cb845170bba8755f8c3b33cc5248e2c5cc66e53f6deb1ae1336c30453022a62f", // fujifilm-pro-400h
        "034d966e7021564d": "a6ca77545632788f6d31413ff02c67e554e08a7f82b653c8036c69d3e143292d", // fujifilm-superia-400
        "99e292f723e67e6c": "51de96c086c83c085580241dd038adc54e30f780582587c86706965da6ba3224", // kodak-colorplus-200
        "41dd35cf8baec974": "dc9534e4b049cd704d1a51ddd1e2f070c8f8aa19d0f96dd16f8f4ff099205c15", // kodak-ektar-100
        "b4fa9fe6f7e0e06f": "51de96c086c83c085580241dd038adc54e30f780582587c86706965da6ba3224", // kodak-gold-200
        "a990b7f8e421ce56": "2519958b7eae3bc913d873c5dfecff288674d6269178416b0f474472b407c8eb", // kodak-portra-160, FIG. 2 at 0.142
        "b18c2ebf33e1487c": "2519958b7eae3bc913d873c5dfecff288674d6269178416b0f474472b407c8eb", // kodak-portra-160-natural, FIG. 2 at 0.142
        "d5fc94d10c956a79": "3863dc0da18c9eddc28f14b6d09460a87539aaa31b3e33ba57f5fd28adad64c2", // kodak-portra-400, FIG. 2 at 0.142
        "810b628720233be6": "ce1ac1042149bc47414f83b259f8b823bfa409ca6f3f8c5dcc6965c65ac52da8", // kodak-portra-800, FIG. 2 at 0.142
        "46b68f5377170d20": "560b39ae15b342990e5cbcd80b54ed106111358c4b4446a36b0b1fe79299c047", // kodak-ultramax-400
        "d0334068916dcff7": "98ad2732ce6f49f4a5c874a0a413a64b9a67ab2df005d5ffbf38b11686e32a0a", // kodak-vision3-500t
        "712fa666980b0174": "1e250e6d55bb53e201de3e30968738fdb645558928984285184a5e117b05bc5c", // kodak-vision3-500t-cinema
        // Schema 3 bake (2026-12-06, layer-log [-12, +11] EV, monotone DIR, neutral-axis shrink)
        "2c340db21f23e904": "1e28eee9c5a4ebb0d0b5d087e3dc89ec6d034e6f1a7d26e65c19b8ce2df79265", // argent-neutral
        "801ecc281950f6df": "e8e6af019e1d4e8ac45e596110610f877f80c267a1db80883b356626e5214e28", // cinestill-800t
        "2595cd8ea60b0a39": "958eccc5c503898f62c4f06749da3ee116cbdd531c32b436342c9e9b7dee2eb3", // fujifilm-c200
        "f1d02bd3453a921e": "a0201c436a179a191110250b3461829fd0bc6f8122d52344c975931c019165fd", // fujifilm-pro-400h
        "378b0e8029f41d95": "6fc899e29d2bfedc3469e2365e5f5eaefb005a4365bf5448860b5f767650efe1", // fujifilm-superia-400
        "8227c51f3a357f7d": "f9087ee5ddfb1604bb39c0e84df62d2da8dd7c0c1350d1613f4f4ec007cdcf52", // kodak-colorplus-200
        "38973cabc8e7c560": "a86f71395fbbbb787bcbbb282fca84c106f460629e1bdd4c7c1591b8862aa253", // kodak-ektar-100
        "fe08648361866010": "6f4ced5fa18557f0ad5e8bc308d07718f5491771bd5d2f61c997e4ebc78e4db1", // kodak-gold-200
        "55ad79449742937e": "3479c6edfd07c3a9e05306ba5c7f580cb9dc9aac2ab4a4351686e23f8a3df492", // kodak-portra-160
        "74aa48ad6c948350": "3479c6edfd07c3a9e05306ba5c7f580cb9dc9aac2ab4a4351686e23f8a3df492", // kodak-portra-160-natural
        "b8c7e2138f142b5f": "c3797b0c266ca258464ed985eaf258c1f85fe6d4eafb38e5af4a25bf7b0b876c", // kodak-portra-400
        "400e31b86b837eba": "340441418a0f5364804c25cfe7083946548e32c66ceaa2dfb70c9e838a339208", // kodak-portra-800
        "393215fc847deb50": "349b1255c855bbb78df7443289c96c9a056125c636cbf8ca4aa90b8956cdfbf3", // kodak-ultramax-400
        "d98d2bd54711ead4": "b96bbaa1028f777fdc9274dfe8ac53f1720a34b01ec17915e6388eba44d403a6", // kodak-vision3-500t
        "633300ec4211c37f": "8c3d492a176ed62189627d30c04253d53f3c787aa87af511fe06794687a1ea18", // kodak-vision3-500t-cinema
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2): new fingerprints, recorded on
        // fix/print-exposure-jacobian from the worktree's own bake; regenerate after integrating with the capture-light rebake.
        "fa3a1299355b5f19": "696a13e51cdcbdc1e0ed1ce7e0a642cbc5896a4c790b1918fb78d396c0517d26", // cinestill-800t
        "d26312686d8452f9": "b17a18f2fa6ced2cb824684e564c94c801371a4c94f9411ca6e4cb1ca7687b14", // fujifilm-c200
        "902a0c07752589c8": "55a63ddea36c5f428ac21e205b162da4401ffc6efbc8e229bb0481fc50de9fa6", // fujifilm-pro-400h
        "88ecb1652da5f2c2": "6c9dd04dbab2ba9bc82c6c60680d828ed4116bf3b57ae0b0ddcf6da2976c427b", // fujifilm-superia-400
        "1b501590171e9fe9": "177227499b8a234e1c61d98a417bfaf9e5556da6e382ec1a97a93a49a25ce7cf", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "93d03f807334cbdbe7aa3e11138f82f5522855892634c559552a18db7cf01395", // kodak-ektar-100
        "fb653927b821a552": "dd81df0f1f35c61ec5e8c7ad2b1b6d3d67534c300fd911a3c265a2a83fb9947c", // kodak-gold-200
        "726b65c3e8814643": "e37790aa5aa2be58901da2d7fa3f477eed7961e8d1177c0b1b4cb5afec42e4e4", // kodak-portra-160
        "72f687542c5fe472": "e37790aa5aa2be58901da2d7fa3f477eed7961e8d1177c0b1b4cb5afec42e4e4", // kodak-portra-160-natural
        "baea7b9f35989cbe": "a2a9b3d7bb6d47cae6b3732e532fb63dbae49d60524b1a40723d32a5e39b9b14", // kodak-portra-400
        "a4c4dc3a449ef004": "b5be6b0a094d77fb0b99a4d98d97c8506be40dd7992c41b23e3c1285c2513f75", // kodak-portra-800
        "5d92b3a9e03e7945": "3574b514fd2c645294df26e60bb78d12bc1f7bd0ece03040318c018e2f65030c", // kodak-ultramax-400
        "68cea9cb1de55610": "fa8d78ad7a2d80a328a7a50a28fe0917642b4931e1fecc88bf388a430199d960", // kodak-vision3-500t
        "10f0d70c4880afe2": "110af0a3f693b1d59dbfdda5d4ed3df4202ad6ce989baf1127b790ce186210e2", // kodak-vision3-500t-cinema
    ]

    /// The toy stock and every baked stock in `build/stocks` hold their recorded digests. A fresh checkout with no
    /// `build/stocks` checks the toy stock alone; when baked stocks are present, one with no recorded digest fails and is
    /// named, as in `LightCompilerBaselineTests`, so a bake change cannot quietly leave the baked stocks unchecked.
    @Test func thePanelsTablesStayBitIdentical() throws {
        let toy = LightCompilerBaselineTests.toyStock()
        let toyExpected = try #require(Self.recorded[LightCompilerBaselineTests.fingerprint(toy)],
                                       "missing recorded digest for \(toy.id) (\(LightCompilerBaselineTests.fingerprint(toy)))")
        #expect(try Self.digest(toy) == toyExpected, "\(toy.id)")

        var unrecorded: [String] = []
        for url in LightCompilerBaselineTests.bakedStocks {
            let stock = try Stock.load(from: url)
            let fingerprint = LightCompilerBaselineTests.fingerprint(stock)
            guard let expected = Self.recorded[fingerprint] else {
                unrecorded.append("\(stock.id) (\(fingerprint))")
                continue
            }
            #expect(try Self.digest(stock) == expected, "\(stock.id)")
        }
        #expect(unrecorded.isEmpty, """
                Baked stocks have no recorded table digest: \(unrecorded.joined(separator: ", ")). \
                Record them in ManualToneTablesBaselineTests.recorded after an intended change of the bake, \
                or re-bake build/stocks if this checkout's bake is out of date.
                """)
    }
}
