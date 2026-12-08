import CryptoKit
import Foundation
import Metal
import Testing
@testable import ArgentCore

/// Recorded compilers stay as they rendered before a later one joined them: the GPU's bytes for a
/// fixed frame and fixed edits, through the toy stock and each baked stock, against digests taken
/// from main before any change for the later compiler. Originally taken at 81e029d (2026-10-09-1)
/// and 3f67969 (2026-10-29-1 and no edit); re-recorded for the toy stock and the 14 baked stocks
/// on `main` at `e5bca7c7` on 2026-11-23 (macOS 27.2 build 26B123), after scene gamut compression,
/// `RenderGraph.version` 2026-11-19-1. The toy stock is built in code and always checked; when
/// `build/stocks` is present, every baked stock must have a recorded digest so a bake change cannot
/// silently drop stock coverage.
@Suite struct LightCompilerBaselineTests {
    static let width = 64, height = 48

    /// A spread of light from 12 stops under to 6 over 0.18, coloured, with zero, signed and
    /// near-zero pixels and a few bright enough for halation.
    static func pixels() -> [SIMD3<Float>] {
        (0..<(width * height)).map { i -> SIMD3<Float> in
            switch i % 97 {
            case 0: return .zero
            case 1: return SIMD3(-0.05, 0.02, 0.4)
            case 2: return SIMD3(1e-7, 2e-7, -1e-7)
            case 3: return SIMD3(repeating: 40)
            default:
                let stops = -12 + 18 * Float((i * 37) % 1009) / 1008
                let v = 0.18 * exp2(stops)
                return SIMD3(v * (0.8 + 0.4 * Float(i % 5) / 4), v, v * (1.2 - 0.4 * Float(i % 7) / 6))
            }
        }
    }

    static func edits() throws -> [ManualRenderSettings] {
        let old = "2026-10-09-1"
        let curves = try ToneCurves(tone: ToneCurves.Preset.softContrast.curve)
        return [
            try ManualRenderSettings(adjustments: ManualAdjustments(exposureEV: 0.65, contrast: 40, highlights: -70,
                shadows: 55, whites: -30, blacks: 20), referenceStops: 1.25, version: old),
            try ManualRenderSettings(adjustments: ManualAdjustments(exposureEV: -1.5, contrast: -100, highlights: 100,
                shadows: -100, whites: 100, blacks: -100), referenceStops: -2, version: old),
            try ManualRenderSettings(adjustments: ManualAdjustments(highlights: -35, curves: curves), referenceStops: 0.4, version: old),
            try ManualRenderSettings(adjustments: ManualAdjustments(exposureEV: 2), referenceStops: 0, version: old),
            try ManualRenderSettings(adjustments: ManualAdjustments(contrast: 65), referenceStops: 0, version: old),
        ]
    }

    /// Compiler 2026-10-29-1's edits: every control, Exposure with Highlights or Shadows, which is
    /// what 2026-11-06-1 reads differently, and the edits it should read the same.
    static func exposedBaseEdits() throws -> [ManualRenderSettings] {
        func edit(_ values: ManualAdjustments, reference: Float) throws -> ManualRenderSettings {
            try ManualRenderSettings(adjustments: values, referenceStops: reference, version: "2026-10-29-1")
        }
        let curves = try ToneCurves(tone: ToneCurves.Preset.softContrast.curve)
        return [
            try edit(ManualAdjustments(exposureEV: 0.65, contrast: 40, highlights: -70, shadows: 55, whites: -30, blacks: 20), reference: 1.25),
            try edit(ManualAdjustments(exposureEV: -1.5, contrast: -100, highlights: 100, shadows: -100, whites: 100, blacks: -100), reference: -2),
            try edit(ManualAdjustments(exposureEV: 0.5, highlights: -50), reference: 0.4),
            try edit(ManualAdjustments(exposureEV: -0.5, highlights: -50), reference: 0.4),
            try edit(ManualAdjustments(exposureEV: 1, highlights: -100), reference: -0.3),
            try edit(ManualAdjustments(exposureEV: -1, highlights: -100), reference: -0.3),
            try edit(ManualAdjustments(exposureEV: 1.5, shadows: 100), reference: 0),
            try edit(ManualAdjustments(exposureEV: -1.5, shadows: 50), reference: 0),
            try edit(ManualAdjustments(highlights: -65, shadows: 35), reference: 0.6),
            try edit(ManualAdjustments(contrast: 65, whites: 45, blacks: -20), reference: 0),
            try edit(ManualAdjustments(exposureEV: 2), reference: 0),
            try edit(ManualAdjustments(exposureEV: -0.4, highlights: -35, curves: curves), reference: 0.4),
        ]
    }

    /// The tone step the digests with one use: Auto's burn and dodge at a reference of its own, on the version they were
    /// recorded on, which a frame saved before 2026-11-23 holds and must go on rendering.
    static let toneStep = PrintTone(burn: 0.6, dodge: 0.4, referenceStops: -0.3, version: "2026-11-05-2")

    /// The same tone step on 2026-11-23-1, whose table differs only where the print is at the paper's white
    /// (`PrintTone.WhiteHold`).
    static let correctedToneStep = PrintTone(burn: 0.6, dodge: 0.4, referenceStops: -0.3, version: "2026-11-23-1")

    /// Each stock the checkout has baked. `build/stocks` is resolved first, since listing a symbolic
    /// link to a folder fails (ENOTDIR) and a worktree's is one: without that, this is silently empty.
    static var bakedStocks: [URL] {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("build/stocks").resolvingSymlinksInPath()
        return ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent(Stock.manifestName).path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func toyStock() -> Stock {
        let toy = ToyStock.make()
        return Stock(id: "light-toy", displayName: "Light", status: "synthetic", boxSpeed: toy.boxSpeed,
            densityRange: toy.densityRange, exposurePerUnit: toy.exposurePerUnit, negative: toy.negative,
            print: toy.print, grain: GrainTable(amounts: [[0, 0, 0], [1, 1, 1]],
                sigma48: [[0.01, 0.02, 0.015], [0.005, 0.01, 0.02]]),
            halation: Stock.Halation(strength: 0.02, greenShare: 0.3, radiusMicrometres: 180))
    }

    static func frame(_ gpu: GPU) throws -> LinearFrame {
        let texture = try gpu.makeTexture(width: width, height: height)
        var values = [Float16](repeating: 1, count: width * height * 4)
        for (i, rgb) in pixels().enumerated() {
            values[i * 4] = Float16(rgb.x); values[i * 4 + 1] = Float16(rgb.y); values[i * 4 + 2] = Float16(rgb.z)
        }
        values.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: width * 8)
        }
        return LinearFrame(image: PooledTexture(unpooled: texture), decoderVersion: "light-baseline", scale: 1)
    }

    /// One digest of every edit's output bytes, in order: `edits`, by default 2026-10-09-1's.
    static func digest(stock: Stock, gpu: GPU, edits: [ManualRenderSettings]? = nil, tone: PrintTone = .identity,
                       renderer: FilmRenderer? = nil) throws -> String {
        let renderer = try renderer ?? FilmRenderer(gpu: gpu, stock: stock)
        var hash = SHA256()
        for manual in try edits ?? Self.edits() {
            let settings = DevelopSettings(ratedAt: 200, labBalance: SIMD3(0.1, -0.05, 0.03), printExposure: 0.3,
                                           grain: 1, grainSeed: 37, halation: stock.halation != nil, sharpen: true,
                                           manual: manual, tone: tone)
            let output = try renderer.render(try frame(gpu), settings: settings).image.texture
            var bytes = [UInt8](repeating: 0, count: width * height * 8)
            bytes.withUnsafeMutableBytes {
                output.getBytes($0.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The stock's tables and the numbers the render reads from it, so a re-baked stock is told apart.
    static func fingerprint(_ stock: Stock) -> String {
        var hash = SHA256()
        hash.update(data: stock.negative.binaryData())
        hash.update(data: stock.print.binaryData())
        let numbers = [stock.boxSpeed, stock.densityRange, stock.exposurePerUnit.x, stock.exposurePerUnit.y,
                       stock.exposurePerUnit.z, stock.halation?.strength ?? 0, stock.halation?.greenShare ?? 0,
                       stock.halation?.radiusMicrometres ?? 0]
        numbers.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        // Only where the bake wrote it (colour audit A2), so every stock recorded before keeps its fingerprint.
        if let jacobian = stock.exposureJacobian {
            hash.update(data: Data("exposure-jacobian".utf8))
            let values = (0..<3).flatMap { column in [jacobian[column].x, jacobian[column].y, jacobian[column].z] }
            values.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        if let grain = stock.grain {
            let sampled = grain.sampled(count: 256).flatMap { [$0.x, $0.y, $0.z] }
            sampled.withUnsafeBufferPointer { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        }
        return hash.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Output digests for `edits()` (compiler `2026-10-09-1`) by stock fingerprint, recorded on `main`
    /// at `e5bca7c7` on 2026-11-23 (macOS 27.2 build 26B123), after scene gamut compression,
    /// `RenderGraph.version` 2026-11-19-1.
    static let recorded: [String: String] = [
        "c57831f42cf2fff7": "9d5bc606d360bcc3a1c61216d705edc2f85d96bb5566513fedd02d0a66c8cf2e", // light-toy
        "949d6164d3351a62": "6fb78014f9135c562cf2a4a83015df270c2f38b6380bc5cd6b0cbf0eb3b6db3b", // cinestill-800t
        "a6da1896b2b4f9b5": "60f8157ffbe5d729f86ab12f037a99fc46016a54249dcae6d1a04dfddbbb36ff", // fujifilm-c200
        "ab3fc45ad153d406": "edbc4e0ba18af384c84c4cb8fe4eabbb109655f2e478e0f7f1d3ce9c95ab1797", // fujifilm-pro-400h
        "034d966e7021564d": "60bf1d9765215192d448aaa00e8e6f5940d55d0c487563d3723854b5760f43a5", // fujifilm-superia-400
        "99e292f723e67e6c": "11515b04e1ef0288495d167b3b74babe9a1bbe3a9be812b92a1011d5941cd321", // kodak-colorplus-200
        "41dd35cf8baec974": "bed448318b5dba374cfa445ba335b83147f2f8b7b653a4a0593101e1ec14ae9c", // kodak-ektar-100
        "b4fa9fe6f7e0e06f": "406d2cc4a8b1cbf8465d0c2b35f80ab96298bc438e6393cdbf47d72adada87d0", // kodak-gold-200
        "a990b7f8e421ce56": "e5d0783ded907db9c7f77417aec4fd647b6c32d0b8c248b03858edeb415c5b1a", // kodak-portra-160, FIG. 2 at 0.142
        "b18c2ebf33e1487c": "bca72e59da3fd580ecb7f7b9cecf46892e048f2ca78e53956729fbe805dfcc35", // kodak-portra-160-natural, FIG. 2 at 0.142
        "d5fc94d10c956a79": "8c10f931f0db8bd35500d465aacfcd08b99b4166325653f5e23f837cef179c02", // kodak-portra-400, FIG. 2 at 0.142
        "810b628720233be6": "58d20df1bb56b9b1e723e7b84fb88da3b2b5a8afe54c3b00f5e56c4f36e8a8d1", // kodak-portra-800, FIG. 2 at 0.142
        "46b68f5377170d20": "800baad5d2e070117b9bcbf5b971ff425edf1ae6fa764085f88369acb567dbc5", // kodak-ultramax-400
        "d0334068916dcff7": "8df9faad3e573389f05597436b945bb68bef2d1f3f664f15b383b438fcd62901", // kodak-vision3-500t
        "712fa666980b0174": "30b44bd864823ca29a344e76521f5d365361594222768c3cbcbe28c3cd3e4601", // kodak-vision3-500t-cinema
        // Schema 3 bake (2026-12-06)
        "2c340db21f23e904": "5382d7a26bdf797108510297c6aece450aba98af85c285fe47f6443ed7c6e939", // argent-neutral
        "801ecc281950f6df": "7b15c9f996a5971ee12de483c017a81f6e8074ede2d9eed902a9489276858b97", // cinestill-800t
        "2595cd8ea60b0a39": "46bab6af5f746a8dd12b11eb2fee4240e3aad3a9fa8c5983c35bb3d4840d9c4f", // fujifilm-c200
        "f1d02bd3453a921e": "05eeff62defed3b4a9b01040a064918d2e25e4d946496d160226dc467f04a61a", // fujifilm-pro-400h
        "378b0e8029f41d95": "ce1d824107eaefda1c0dc81f4fe881aaf15122506b154d60b43709d7d61d65aa", // fujifilm-superia-400
        "8227c51f3a357f7d": "3a8baf1a57eccac0bc6502e9b845a4147047d258cf9bf64f36731f7cecc7165f", // kodak-colorplus-200
        "38973cabc8e7c560": "df7af98b70abd7336463bba1a799a9c168826fceb62700b6041e6688246da0c7", // kodak-ektar-100
        "fe08648361866010": "a8db874f7c295f65baae593fd38586da681095b98d1e32721402fde613988d8e", // kodak-gold-200
        "55ad79449742937e": "72f9ce40bcf4919fbce9d8f70766321ecb6ef77b3cbec5f764e41a4557612966", // kodak-portra-160
        "74aa48ad6c948350": "087d30a6af8424c357110e2b6e4e1bf8dc96e95fcaa002bcd8e8c4491bc7d839", // kodak-portra-160-natural
        "b8c7e2138f142b5f": "71c57f91edb7d96bae7c8ab3312d7d395bc0d5b8b52ef813fe9506c4b40dd1a8", // kodak-portra-400
        "400e31b86b837eba": "456bf184e574dcf9e3b80d30f7ee8cd60c4f3940645b74b07ce42f6a3bc168e2", // kodak-portra-800
        "393215fc847deb50": "e3d9e93447ee3a802f31cfe8ebfb48e5082c2fe2e067380e7ca763468750787e", // kodak-ultramax-400
        "d98d2bd54711ead4": "a6d9b94f040a16b917cf8bcf3cea17d8df9716545f8b3e2996386be912efd25a", // kodak-vision3-500t
        "633300ec4211c37f": "862495c2b352fdee7b1afdb9afdc011be0236a3b2d7a71acb94d201fa89224c6", // kodak-vision3-500t-cinema
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2): new fingerprints, recorded on
        // fix/print-exposure-jacobian from the worktree's own bake; regenerate after integrating with the capture-light rebake.
        "fa3a1299355b5f19": "68d4aa83f3bd74b5b5a4aa233fb1a23013bc7e87600863e14a3fc11f0a3335d3", // cinestill-800t
        "d26312686d8452f9": "f5ab34b8a82195da0dc524db40fd511ba2a4bc62dfd23102e7f738734ea6dc27", // fujifilm-c200
        "902a0c07752589c8": "41639d7f8c7f0523a95f2d74eff52af55d5cb0deb7825ceb9bad1a06896d55c4", // fujifilm-pro-400h
        "88ecb1652da5f2c2": "06a9b7b653e1ff7c7cb728b4aa93b1fa0241fc9bbe8d634a04273ddfa8373659", // fujifilm-superia-400
        "1b501590171e9fe9": "05921294126c4cb77286bf77ccd71b25158e1b90f6f12bd33143f5230b398884", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "93da6a3eb9d7508951c2faa861c6f3c5f1061cfb1d78419beac00b77dc6cdfc6", // kodak-ektar-100
        "fb653927b821a552": "027d3f55be63b4cc05a36927eb29e04709f211522db98ffd0d5fc35ace6f0248", // kodak-gold-200
        "726b65c3e8814643": "af3567ff286e6ae0871160f5e83dc7746434bccd8593b16f33f7fac35faee0c1", // kodak-portra-160
        "72f687542c5fe472": "55f7ac5b8e68636080706c8067d4d982e1837b8d96faaf9d0190c10a0225cee9", // kodak-portra-160-natural
        "baea7b9f35989cbe": "696d530d51024aef419c99950ace58db77fec69849425d05e20d3468e0e71b76", // kodak-portra-400
        "a4c4dc3a449ef004": "2bcbfa5249b8c5002e5f3c3970a01ac5a144d1f0e470e4caf0d71cca16fbe146", // kodak-portra-800
        "5d92b3a9e03e7945": "d58694211a91c1c3fd9af5e81c30c99fd9175aa1e7f5acd622d5fe022b5cd3fd", // kodak-ultramax-400
        "68cea9cb1de55610": "45cd4407245893134a5a77d09fad3d04fc1eab27ae3e236d6fa27895d72c7364", // kodak-vision3-500t
        "10f0d70c4880afe2": "ed04fdef1907a45887dcc2c3727d15271cf26049d92a63243b8420c5eba036e1", // kodak-vision3-500t-cinema
    ]

    /// Output digests for `exposedBaseEdits()` (compiler `2026-10-29-1`) without the tone step by stock
    /// fingerprint, recorded on `main` at `e5bca7c7` on 2026-11-23 (macOS 27.2 build 26B123), after
    /// scene gamut compression, `RenderGraph.version` 2026-11-19-1.
    static let recordedExposedBase: [String: String] = [
        "c57831f42cf2fff7": "d945764d7355cc3147352f73e2c508085c63d855eaaf7bf8bce2cc9b8df80e0d", // light-toy
        "949d6164d3351a62": "d0e3c5ed89c38e92cde87b58e702b5abe8b00f4d950a941b3febf5f0e0c972a5", // cinestill-800t
        "a6da1896b2b4f9b5": "16c0d1174b7a91ba8a7e66189b9b323a041fdefe475b5916f709d6688032cc6a", // fujifilm-c200
        "ab3fc45ad153d406": "43bdf542815fe527ddcc80d772073f9e99b0243ed662baf85ccea2c6061e68c8", // fujifilm-pro-400h
        "034d966e7021564d": "f49a217f0a4019f1df34c1c9d28ca7da6855bfb2426cd97b3bbf60fae755c23a", // fujifilm-superia-400
        "99e292f723e67e6c": "2d64b577e163f7580157dccdebe40b4740eae7bc878059117e2cb480e9d281d6", // kodak-colorplus-200
        "41dd35cf8baec974": "8c887f1ed64fdd8198811dcf5316304a929b4c8c424ae447ab15d507cd5223ff", // kodak-ektar-100
        "b4fa9fe6f7e0e06f": "175ed62e8979cd3d71488ff73b7176b6fa80f163e39b0916065ba48af83fc918", // kodak-gold-200
        "a990b7f8e421ce56": "a87a9e375bd724062c05d9c76ed5909a9e6057d52cb24316101b746d1ec8415d", // kodak-portra-160, FIG. 2 at 0.142
        "b18c2ebf33e1487c": "fbd2221ee23db8c7ae9417eb2ec8f74ec29a8d2a4f429f0c4fdbbb64b880cb05", // kodak-portra-160-natural, FIG. 2 at 0.142
        "d5fc94d10c956a79": "6b16afcf2b1cc35d7af75cc7f6590d382ff693cd7cb260f6dd16f2d50945c0ef", // kodak-portra-400, FIG. 2 at 0.142
        "810b628720233be6": "7bde1bcf8a857a1583f1fbb25dc3bfef7a01ee06f8ef86eb8e3079bb966df4f8", // kodak-portra-800, FIG. 2 at 0.142
        "46b68f5377170d20": "cd6857b4e78c59bb38f238983c6ae82919163e3e445b50e593352366c07665e7", // kodak-ultramax-400
        "d0334068916dcff7": "51f5b7689349bf19a1d8ec34369ae2f00b9a7f88d1792c3d85bfac16d94fad31", // kodak-vision3-500t
        "712fa666980b0174": "9a297c57770a7f83deb50ab892f0f754c7dda5e516cd9d94dcfac73ed68bf52b", // kodak-vision3-500t-cinema
        // Schema 3 bake (2026-12-06)
        "2c340db21f23e904": "2a251b017f6d88ac18e32f786770766ead18fa59eb2dd80ebb3350e4cdec90d0", // argent-neutral
        "801ecc281950f6df": "4b5f3b31b8f6d6e903f42b54d7d74b7b375f1baeb1ed8757464763c2977b6844", // cinestill-800t
        "2595cd8ea60b0a39": "bb5fd4ddfb81123dc59d9bcf7d4b488c8c93c4f4008f817382c00b74e10e040c", // fujifilm-c200
        "f1d02bd3453a921e": "100af9232eba0d9994263d9d73fb6b1ff85a61578d0665e220967fb87a0483c5", // fujifilm-pro-400h
        "378b0e8029f41d95": "a667f9b4e8d069b69d3e3548bf7bca0300f7428059e7ccc5950ebd60fb5db072", // fujifilm-superia-400
        "8227c51f3a357f7d": "f4d982bf918dec85cf5333b36271a311fa9bc33c5e0d68f155ee8bc7821f67d5", // kodak-colorplus-200
        "38973cabc8e7c560": "96cfe2ca6797ff52457ff37753c0364937e529c0c2a1d217711676adba581b25", // kodak-ektar-100
        "fe08648361866010": "ba07feb2a53504f65b7285e02d6cf03c83a192ec5c028ebf68f253ab7f234601", // kodak-gold-200
        "55ad79449742937e": "d9f27fb928cd7ec129b76e71579131bcc1c262bb26f76667759745bdd249f222", // kodak-portra-160
        "74aa48ad6c948350": "bee9f46961225b4f425114d9111549d96893dd234414aadf68c2d6773f8c04d6", // kodak-portra-160-natural
        "b8c7e2138f142b5f": "69c37a5f4066d8e1c5f28e39414efcd7d2cd5beff354f4f4f956764f9a09fa11", // kodak-portra-400
        "400e31b86b837eba": "f6eff4149ceed0a19298429eedec67ded1d68a61457e4aaff1b503dc9a8ed285", // kodak-portra-800
        "393215fc847deb50": "e79059ec90709d3886d7311c8f8e5add416dd01f83fe4624bc7236f53f5e96a5", // kodak-ultramax-400
        "d98d2bd54711ead4": "714fc552dd1a577cbd1ee9bc76cc89932fd061204bf68e365e8594066fbfbdd0", // kodak-vision3-500t
        "633300ec4211c37f": "d72db80ffd9473f424d7da3167259898003679974601512df9885c8a51e35124", // kodak-vision3-500t-cinema
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2): new fingerprints, recorded on
        // fix/print-exposure-jacobian from the worktree's own bake; regenerate after integrating with the capture-light rebake.
        "fa3a1299355b5f19": "6ba09678dc4e1db50cbb2c6ec3ffa4c93515b07ea32d954c3d79103b693f0aeb", // cinestill-800t
        "d26312686d8452f9": "f6338d298652b2324afc242e4415528516700b2b408e02204b190c7c6d98417c", // fujifilm-c200
        "902a0c07752589c8": "dbd32ef353cf14eae598c0e30c01977bdd4d308ea64cd1485bf372416ca831d2", // fujifilm-pro-400h
        "88ecb1652da5f2c2": "fbbf43039cbccaee3dc26497e049d5fa0f19a688af3f0c926d2127781eda272c", // fujifilm-superia-400
        "1b501590171e9fe9": "81e132ab5de1d4c38471aa94e145b33e192fc7ba00c7c02586e60d31bce4ec17", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "a9bba65718312bdf7ec05dae3c1d16a7c118f3ce4eebc8d02a3258b7baa9041f", // kodak-ektar-100
        "fb653927b821a552": "b7d92fb4d6be4937e93f6731502540cbef3a52a6881144cc93c2fb378d40c031", // kodak-gold-200
        "726b65c3e8814643": "42ca88b2d586ecc25c07d09039c26180753053fc79fbad387ac657127826042e", // kodak-portra-160
        "72f687542c5fe472": "658b8a85546b31f3706e4d0ae62459f0ae461a9d6bd6b093903251ab77fdfb83", // kodak-portra-160-natural
        "baea7b9f35989cbe": "d01ee8455cb768b032ece2639843c0b4309399b79a52bb7e33d83c7b387c933d", // kodak-portra-400
        "a4c4dc3a449ef004": "d68f8d1f8bcf8ebb49b7e65b5bf0ba4cfc637c9bc0235fd043ebe79e80c967ef", // kodak-portra-800
        "5d92b3a9e03e7945": "53b117d453adbbe33c85bffdd601aac08642035c366799c62e37754f107952a2", // kodak-ultramax-400
        "68cea9cb1de55610": "155b8b721042b20522727572633e6330974505e94cbbc971e79f771079fe7322", // kodak-vision3-500t
        "10f0d70c4880afe2": "f676d9af66030f10d717dd0ec3719c8db31cbeb0586ead4ce9d8549b3b198119", // kodak-vision3-500t-cinema
    ]

    /// Output digests for `exposedBaseEdits()` (compiler `2026-10-29-1`) with `toneStep` by stock
    /// fingerprint, recorded on `main` at `e5bca7c7` on 2026-11-23 (macOS 27.2 build 26B123), after
    /// scene gamut compression, `RenderGraph.version` 2026-11-19-1.
    static let recordedExposedBaseWithToneStep: [String: String] = [
        "c57831f42cf2fff7": "0ac03155db114803c3f52b3562b4faa488e919a4f87e29ca1d28cfa87697ec4e", // light-toy
        "949d6164d3351a62": "540e4da31f3152efd47057258a68a9feaa825219f4bd80cb915c6e56344e5e28", // cinestill-800t
        "a6da1896b2b4f9b5": "83bacf4936f98c0b7a6f94e14f5172deeddce0f194547f98b32801faa52ed97a", // fujifilm-c200
        "ab3fc45ad153d406": "6f5a97be8a19d44ec54abade2236b7723eb6797160998828c9ae3b36b879194c", // fujifilm-pro-400h
        "034d966e7021564d": "f96341df8f84bab8749cd7b7c6085e9e8cbae63d5b3ac6dc37e376096b05a62a", // fujifilm-superia-400
        "99e292f723e67e6c": "b6034edb16fb994d5abae4f3c1da41dc79973bba37d6cccfa6bc4b1c0e8912d3", // kodak-colorplus-200
        "41dd35cf8baec974": "2f77d916e74b9e67d955b496884b0f13f9485f0c49af724353bde64ef8fd5fbd", // kodak-ektar-100
        "b4fa9fe6f7e0e06f": "07091907ed5203277b6eec13bf8c645753a3ddffa4ff601be5ad2c642180ddea", // kodak-gold-200
        "a990b7f8e421ce56": "297185b41b755ed4766db24cdefa8a573dba7c3a14c6994fde593001e7f7d8b8", // kodak-portra-160, FIG. 2 at 0.142
        "b18c2ebf33e1487c": "a67d1ac59a05a44fd46a124b506b7921d464a49821c933dcb8989dfd92516779", // kodak-portra-160-natural, FIG. 2 at 0.142
        "d5fc94d10c956a79": "45a1d7b498a0bce5117b667c4b928c7e91f1d3a0b84f825fa4fda29b4c40eee1", // kodak-portra-400, FIG. 2 at 0.142
        "810b628720233be6": "078949d21d684666def5aa2fdd32377c762dab2046dcbf99ac89e247508cdc59", // kodak-portra-800, FIG. 2 at 0.142
        "46b68f5377170d20": "ecd55518e40be7929ecad3491845b481c3ba8df0bdf08e772dadd6a569871ff7", // kodak-ultramax-400
        "d0334068916dcff7": "3fa634f8fba2fbe99a1b534397df804fc4f997c8a597a7de8f23bba7a1ce2649", // kodak-vision3-500t
        "712fa666980b0174": "1c2189af5dbdf4bb632b8a594af5ee4664912a275c588de6289aea87e57f8a91", // kodak-vision3-500t-cinema
        // Schema 3 bake (2026-12-06)
        "2c340db21f23e904": "686126f31aa738969a2763a83cc4e8e8addecb34e0a34496934898b10c90c341", // argent-neutral
        "801ecc281950f6df": "10e6165d625b44268f394196e12e1123e8c5e33a5b872065912cedfe060a3c13", // cinestill-800t
        "2595cd8ea60b0a39": "96c7ecdcaec6ee27efa4cba15852a76e586458962bb2225cd814bd417666a5f0", // fujifilm-c200
        "f1d02bd3453a921e": "b21e640b67d55157a16c8cda2cae6140b535cb6d6688c480a0e272b2464bf512", // fujifilm-pro-400h
        "378b0e8029f41d95": "05fd9467d4c78f97702f620abf15d076a0c1bc30017fb4db65e0407b005b8499", // fujifilm-superia-400
        "8227c51f3a357f7d": "bb9008444a71d26f8c4aeb71ac9830fa5873efd508312ef0633dae062cdb4c85", // kodak-colorplus-200
        "38973cabc8e7c560": "a0a1b387fe4dcaaed58e7fa410b5b294c9d782ae775f28693b026afe54158a43", // kodak-ektar-100
        "fe08648361866010": "5c342a7b76d0cb98c9e6abbc8056e47d91a45c499d8ec0c38af7de0b218197ae", // kodak-gold-200
        "55ad79449742937e": "9ca86c6ca40367b44c34a69f939b956fe98737c3008a017dbf0933741a7132c3", // kodak-portra-160
        "74aa48ad6c948350": "443384514b7c28112af309cc2ecf1ff87c82fe3306ed55121aebdf42ee2a97de", // kodak-portra-160-natural
        "b8c7e2138f142b5f": "064968aad97d50e9c84b244ee024879430fbc2b23fdb31ca4d85282a0fe217ca", // kodak-portra-400
        "400e31b86b837eba": "8b2e3a97a0e46a5f28dfb290f1b40fedbd878b43505230b0a95cb65d34c9898b", // kodak-portra-800
        "393215fc847deb50": "cbd66080cded04a1fe07afad22a1ca78fd56d6dc1796e7bc68a10d5f24c43682", // kodak-ultramax-400
        "d98d2bd54711ead4": "71d7b2bdbdb1a269a0c69fd039a7e1f3f64166833744339c07746682d380f2b1", // kodak-vision3-500t
        "633300ec4211c37f": "6bcae1daa3d21a0bd16459d792d13ffe8d19105eb69ba0c773c18ed4e0b11399", // kodak-vision3-500t-cinema
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2): new fingerprints, recorded on
        // fix/print-exposure-jacobian from the worktree's own bake; regenerate after integrating with the capture-light rebake.
        "fa3a1299355b5f19": "815c7fe75eb72f315e00c8a7a6e2274f1d04b29dfd622d6b0ecc5edef192db61", // cinestill-800t
        "d26312686d8452f9": "ad33fd4e81d46b66a22ce01254ed7eb14d937435534fe01ff6276d752aa1af91", // fujifilm-c200
        "902a0c07752589c8": "e914ee629e3fb9da124701b46c3d62a3e81fc5557af40dfb4229ac855354a06d", // fujifilm-pro-400h
        "88ecb1652da5f2c2": "e7ea87dc63a51c0b7d16f56eeb70792ec80eb8457a8afa20609ea9ef1dc13be5", // fujifilm-superia-400
        "1b501590171e9fe9": "0ce8bef93afda55bc8e014251c613d5a55c00c295a805b3d3e770180bed93bf6", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "e0370906fcfa9dd20d0203f63f6fd3173edb6a1db481a61fbfc3fe1a59252cb0", // kodak-ektar-100
        "fb653927b821a552": "c844ed62d7dea6bdeb44394e1e63f6996138e5f63eddb521e22603055e89d935", // kodak-gold-200
        "726b65c3e8814643": "0601d6dc09ff86cdc7dac8a129a1b395f71761c7180bbfb37a2abd4cb6437f11", // kodak-portra-160
        "72f687542c5fe472": "1e22fcaf974d1b6189eb42a480f15335110bd4b5af8b1b0289d0f23ccfbf59b6", // kodak-portra-160-natural
        "baea7b9f35989cbe": "6681eae696bf20f935bd6a7e927098af9ba33ab00b8b680587d7e0ab828ba48d", // kodak-portra-400
        "a4c4dc3a449ef004": "d1b6d3f21bcca5ebace546dc73ebd4be12c9d4c8f325540c206672ef9d2b4b75", // kodak-portra-800
        "5d92b3a9e03e7945": "a4ba0fea679946cfb2db798bc2f131c0c68698a7089784fcc040a06bb6c035ed", // kodak-ultramax-400
        "68cea9cb1de55610": "6d93fcd8c72094a30473e3966b6da1a9710b9b4db3ca4d16765d1452e6fbe867", // kodak-vision3-500t
        "10f0d70c4880afe2": "83464500c79d3b8e8397eab57312e4be084bc9bda4056ff20bbadbb5c3954b85", // kodak-vision3-500t-cinema
    ]

    /// Output digests for `exposedBaseEdits()` with `correctedToneStep`, only where they differ from
    /// `recordedExposedBaseWithToneStep`: every other stock renders its bytes under either version. Recorded on
    /// `fix/print-tone-at-print-white` on 2026-11-23 (macOS 27.2 build 26B123), `RenderGraph.version` 2026-11-19-1.
    static let recordedExposedBaseWithCorrectedToneStep: [String: String] = [
        "949d6164d3351a62": "e9c26d53c9057813fd35d4d031313cee4ab0eb87629acaea923e128542db509c", // cinestill-800t
        "a6da1896b2b4f9b5": "18ddc4e7a553c552a5c0a9c259d5636bacfbcf10fa357d49016fa3f2618e0c72", // fujifilm-c200
        "ab3fc45ad153d406": "fb8ce045f5c2cd65153666a19f4342fde6d6b9845817a0f0389fa6976fe532f3", // fujifilm-pro-400h
        "034d966e7021564d": "3c4ef1bae138a3b32da7d36f39912c2431a6d6ef2a2af83132b6dcedbef73f21", // fujifilm-superia-400
        "99e292f723e67e6c": "0da6f7e3f51b918e84daac7be518aec8e3faabbbcf9e861f52618f0f6be70a68", // kodak-colorplus-200
        "41dd35cf8baec974": "ed6f526c77b7d0d1507f31bb22c4469407c7133ade3e7fba0107c5c02f021d39", // kodak-ektar-100
        "b4fa9fe6f7e0e06f": "ae1c7a8652fb689a65acf6dbd8cc90f37eeee35948a1a0772b8e4ce90415f51e", // kodak-gold-200
        "46b68f5377170d20": "8ed5dc7456afc70f4fefb31262f40a888f0268965399c8630331009385492455", // kodak-ultramax-400
        "712fa666980b0174": "425199bd3504a684831056a39c7f63e2cadddc84600e5a94fc4c52edadebc482", // kodak-vision3-500t-cinema
        // Schema 3 bake (2026-12-06)
        "801ecc281950f6df": "23c83d0529c7536c8f90d0937643662295d8b23b07623249a366abc809be72b3", // cinestill-800t
        "2595cd8ea60b0a39": "11c4cc66f63886a8ed79fc0fac7290fec428a169b0445219ef62da297f11b60e", // fujifilm-c200
        "378b0e8029f41d95": "de9ae8f87af37f87aa256744956fb06f21c46bf3ac6f274271db9675c8d27b2b", // fujifilm-superia-400
        "8227c51f3a357f7d": "d52633052bb5e6fc8eb667836348f3c7f85c30e0f3c49f1ca4eb6def99739848", // kodak-colorplus-200
        "38973cabc8e7c560": "c6151e3e01c8765e33e83e45000d7f06bfcd1cb7320146ac9e894a69eed8ac45", // kodak-ektar-100
        "fe08648361866010": "1b6fe19da2cc0e2c52df0ae571e2046f292a9b76da1f0b130398f93b12a00017", // kodak-gold-200
        "393215fc847deb50": "ba7edd959d487fc68c33418372b16a392f6f0e2a467576099961e292c91e3e77", // kodak-ultramax-400
        "d98d2bd54711ead4": "a70165773a92db10090c3b3f86f04983327281ae0246fb79aa6fb4bb1ee3b270", // kodak-vision3-500t
        "633300ec4211c37f": "ef7934f2d923227f7eeda93087def29d85f0883d84d1a556ce7df37efe172782", // kodak-vision3-500t-cinema
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2): new fingerprints, recorded on
        // fix/print-exposure-jacobian from the worktree's own bake; regenerate after integrating with the capture-light rebake.
        "fa3a1299355b5f19": "1af48bdc05232f53061487c9fbcc7db08c6f05a87e4bcab63b0e6c45fa203ba7", // cinestill-800t
        "d26312686d8452f9": "e3e630d21e256d8a459994e425c618b0556edbf5c65f31488cf4497239086c1b", // fujifilm-c200
        "88ecb1652da5f2c2": "4a65c202a728de9d7c57d53cdd119fa68ffd3016b4cf79b1b70884cb2f02c13b", // fujifilm-superia-400
        "1b501590171e9fe9": "26b6bdb1e92640b50785daa98a53cdb309a5ded555dc2d69ed2755ef8586adec", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "5583aefe1604bdb66174b21c99f784af1140869fc8e48880b831bd37055dc5b6", // kodak-ektar-100
        "fb653927b821a552": "424d29e8661225657f4de51b5aa1754b1b7b9e451b13b03b46c4db54ec5f088f", // kodak-gold-200
        "5d92b3a9e03e7945": "584244a42b71d571e008571bc92e2399b76c959aa2867216fecc2323e16e4238", // kodak-ultramax-400
        "68cea9cb1de55610": "f6e74ab4eadc8f4a54b28baac8fd11585991fe5a1d202a5ea1003bb38d1212ad", // kodak-vision3-500t
        "10f0d70c4880afe2": "941dd5ed4d46bc11fe793151766e1c51eda21ecd662f0106145949eb8787c262", // kodak-vision3-500t-cinema
    ]

    /// Output digests for a frame with no edit (`.identity`) without the tone step by stock fingerprint,
    /// recorded on `main` at `e5bca7c7` on 2026-11-23 (macOS 27.2 build 26B123), after scene gamut
    /// compression, `RenderGraph.version` 2026-11-19-1.
    static let recordedNoEdit: [String: String] = [
        "c57831f42cf2fff7": "4aef9fea6862a349d52a527d8d077a07a4a40480abed138caf0ee26da79a23e1", // light-toy
        "949d6164d3351a62": "c35913735486376cbcb3eb6eaa7b4a01d8b77a6b236338b59c26c40fd1228657", // cinestill-800t
        "a6da1896b2b4f9b5": "da45f8ea218c25c64626140a05d1105338de8097231be0b389fb4495687a6c21", // fujifilm-c200
        "ab3fc45ad153d406": "4da2182c999dd79a3b44a60cc8801fbb81efe613bdbc618089349c7ea411100e", // fujifilm-pro-400h
        "034d966e7021564d": "050bafc243036da4d166b73e3a5e1322f4c7012095d3254f5602418ffc795a38", // fujifilm-superia-400
        "99e292f723e67e6c": "2521467049de0d6b899fe54cd4db01aea8f20b72eaee4e1a5f402c27c23fcf6c", // kodak-colorplus-200
        "41dd35cf8baec974": "899b9f92f129322b6d878471c5fd6538d60a8d84a049fdea495e389850c83f00", // kodak-ektar-100
        "b4fa9fe6f7e0e06f": "2fe4f97813aecb56ecbc30e12ace0971f8889cbbea854ed654e4d65f45551df9", // kodak-gold-200
        "a990b7f8e421ce56": "092283ed2ab00be53d42d01a3d9b2b56165ed629b6c7c00608f2c715fc34c90f", // kodak-portra-160, FIG. 2 at 0.142
        "b18c2ebf33e1487c": "970e2fa9e2f7d5642fec0afd6fe9f1baccce62dfeabf5ae500d7c2e786382c50", // kodak-portra-160-natural, FIG. 2 at 0.142
        "d5fc94d10c956a79": "77614ef9d427b6f24237d1e6be0ff34e4f2f64c13a1759a09240bd57c5c5236c", // kodak-portra-400, FIG. 2 at 0.142
        "810b628720233be6": "a1290f4bc0814f63202a6e7e26b7500fdf08a303568a005d022e463504e2e614", // kodak-portra-800, FIG. 2 at 0.142
        "46b68f5377170d20": "7df152bb56b537730a598505ab125a0e6b3aea17031742d73292f41fab741f6a", // kodak-ultramax-400
        "d0334068916dcff7": "78479d7ac8bacb64b27511e1d80b3285f495c31ad6932faf6a4f3e3c6b8bb15e", // kodak-vision3-500t
        "712fa666980b0174": "ace8b5354592f4ad179050cb7e688e5653daa5f39ca276f34e6dca3e85e48b85", // kodak-vision3-500t-cinema
        // Schema 3 bake (2026-12-06)
        "2c340db21f23e904": "84f8edd4ac62894b9f05108568d97162a9494782c57381903714f50efca3fdb6", // argent-neutral
        "801ecc281950f6df": "2dc0742a5ed2c32487fa99abed777fdf3bfdf58e93361c99073d57e5df124ecd", // cinestill-800t
        "2595cd8ea60b0a39": "99913bc0c7dea8b187a5483a81eb6b930677b2633cf9ff799e4f7c42b8b151b8", // fujifilm-c200
        "f1d02bd3453a921e": "ff97673891cad32e178707d8ba7b11b90b925b417dedb269e3fda260be8896db", // fujifilm-pro-400h
        "378b0e8029f41d95": "61e10162179302ca11dde443b4390f7998bd4635448df623a1832db4ebd5a83e", // fujifilm-superia-400
        "8227c51f3a357f7d": "11d3520ac82e4242516463827c5e58d201962bc92ae37a410f59aa89cfd69064", // kodak-colorplus-200
        "38973cabc8e7c560": "6379b1d3bfc8e5507ade31bccfe26056421da909ff90b7e6f837566b5795656a", // kodak-ektar-100
        "fe08648361866010": "62d536b083fabc9e1928493012e6763697fc0a3dc24484e1a3da2a62e96adbae", // kodak-gold-200
        "55ad79449742937e": "97470aaf781033fd219f5d5629ec32608e6f6cc81e5f8e15bafce2855980fcaa", // kodak-portra-160
        "74aa48ad6c948350": "9069b7705868a55cc8aaa6aefb444cf05e71fa359d6b6e820de1dd537f5a793a", // kodak-portra-160-natural
        "b8c7e2138f142b5f": "2b5e2049dc6d363e5e3e16165a593047eff4724861cb028d8097efcb60a00cff", // kodak-portra-400
        "400e31b86b837eba": "31c0513367d38807496287f62af9a1906b0a4d73085eb16df8be97a5b39d2d0c", // kodak-portra-800
        "393215fc847deb50": "0f9502d84c872584ac33bae02b92e82c7947e5e5e908735f5767aa415aa7dbf4", // kodak-ultramax-400
        "d98d2bd54711ead4": "e028b020662801eed91b8e90782b9028e15a9aa668a9359231be6efd927ae5f5", // kodak-vision3-500t
        "633300ec4211c37f": "537152923d6a52dd03947431a8625d715885e381aaa4640798bc07baef5ba770", // kodak-vision3-500t-cinema
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2): new fingerprints, recorded on
        // fix/print-exposure-jacobian from the worktree's own bake; regenerate after integrating with the capture-light rebake.
        "fa3a1299355b5f19": "0c9c4edadb4febbbed911ed38218838c0f16d71ff04f452371d7f7f44da1d29a", // cinestill-800t
        "d26312686d8452f9": "ca980bdb6050d04628e77e4673036ef81705de98a3d1cc0861b9d03acb705127", // fujifilm-c200
        "902a0c07752589c8": "2b7bc1ebd62d8227d026b758f51e57c58930bc95e163b8aa5d5efd9f3d552768", // fujifilm-pro-400h
        "88ecb1652da5f2c2": "a87d6a0aff5a35432e4141ecab7cd3bd86b29347ea4e7da68a0f7fdd3c2ca99e", // fujifilm-superia-400
        "1b501590171e9fe9": "7630e5c9a7e22b1996a367e185641a3561fd31fa9966ada6ce80144e26f4448f", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "f385b30512ca4eec76852c7bbe31d2d15aad2d536923c33a3862ffbc3404caca", // kodak-ektar-100
        "fb653927b821a552": "55a5221b044f83fea95cc590530c670a2188fdddd0ff2d3ac4fb7736e0093acf", // kodak-gold-200
        "726b65c3e8814643": "7d8a5cda556a3b95553761e189fa9fe239aa7e91c8507d2866880c460965dfff", // kodak-portra-160
        "72f687542c5fe472": "54654d49ffde495ba8bbc47b47f0fc650c4e9df283c8fab11ab3082e6fe63693", // kodak-portra-160-natural
        "baea7b9f35989cbe": "b6f062933221b14842284347dd86396ff6b7caafafa9b1bb6ab9048cc7c72773", // kodak-portra-400
        "a4c4dc3a449ef004": "4aae37d811e449d60c8e9d40dab7864125abac2e1447808f9b6f210fd3744f5f", // kodak-portra-800
        "5d92b3a9e03e7945": "a82330b7398dca07f8ac53a1adb6c725fb001a9d4f5c28ff4c0ccefcd4536b96", // kodak-ultramax-400
        "68cea9cb1de55610": "2b3cf0c48454fe037862157a71e4610468ef7cf7599465bed0e3ae831c4301d7", // kodak-vision3-500t
        "10f0d70c4880afe2": "67ff2b2c79d45db2f2bdf2e6d23cb9d9980b38b3ef476daa58d56aa833027674", // kodak-vision3-500t-cinema
    ]

    /// Output digests for a frame with no edit (`.identity`) with `toneStep` by stock fingerprint,
    /// recorded on `main` at `e5bca7c7` on 2026-11-23 (macOS 27.2 build 26B123), after scene gamut
    /// compression, `RenderGraph.version` 2026-11-19-1.
    static let recordedNoEditWithToneStep: [String: String] = [
        "c57831f42cf2fff7": "d43ee5ca8ce83830af7031cd165f787d7498bef52bbe9f05f0148cb84276cb56", // light-toy
        "949d6164d3351a62": "7c6d6b0d05544381722f2373f5c907791df40287c06e23fa090fc934961fac0e", // cinestill-800t
        "a6da1896b2b4f9b5": "3961080f41523f26ba6095b0fe879fb726c6e835721d03dd31a6243df9d13a65", // fujifilm-c200
        "ab3fc45ad153d406": "3fbabdf6d1623dbcb249778aa07b4ecd905f71ea27651e734e2d454b43b4319d", // fujifilm-pro-400h
        "034d966e7021564d": "d562a546f22e0f82af9214735ddd3ae018db8266d05e4ff2a85cd903fad460e1", // fujifilm-superia-400
        "99e292f723e67e6c": "21dc55e43eb816e718b507c95a733364def775a580cc80d68642a5a36257ffe9", // kodak-colorplus-200
        "41dd35cf8baec974": "cadca5aef04168745c44f93ab7d1f6412b4ebd6f5e4569b294fb026dbf2df2bb", // kodak-ektar-100
        "b4fa9fe6f7e0e06f": "8458a11f9f8eb44c6b5d95aac02cd313ae86f86fb4dc2dc209359e94dbf9d683", // kodak-gold-200
        "a990b7f8e421ce56": "29991178618280b26022438674aed6a7dcb42988801c584538abc05d844b8316", // kodak-portra-160, FIG. 2 at 0.142
        "b18c2ebf33e1487c": "46741e536e7d1ff2abf6b5ab99a4a205d5e14df99dc4cc55152611ddb5b341a5", // kodak-portra-160-natural, FIG. 2 at 0.142
        "d5fc94d10c956a79": "6cf520dfea934bff742e10c0dce0dfcd6a0d748c31ad14855869d612fc042e79", // kodak-portra-400, FIG. 2 at 0.142
        "810b628720233be6": "b8f842ab14c1d44f5beca7837e3929f7bf620741fbc0bb36e39dd2f524fb53af", // kodak-portra-800, FIG. 2 at 0.142
        "46b68f5377170d20": "d8b12655e10ef9456ca8c74291682861bd528bb9e1e652ae262583f50c0a52da", // kodak-ultramax-400
        "d0334068916dcff7": "8e1c838b45780c68b4ec156e57456603f0d8732c1a7e3ea41f3766b1b47eb740", // kodak-vision3-500t
        "712fa666980b0174": "6659018f6a2b5f62df04d136a980ee8170ad20ef5d3c6c7c66d232b8a31de767", // kodak-vision3-500t-cinema
        // Schema 3 bake (2026-12-06)
        "2c340db21f23e904": "8c31e7b16529a1d7ae24d624c3d7990d679bd19693f05277e3338d8f9ebc4036", // argent-neutral
        "801ecc281950f6df": "947dd0e32d21ab224b9cf4d04c7235c5b549ad9468382bf55d27d25155100cce", // cinestill-800t
        "2595cd8ea60b0a39": "6a0ee5a026f6f804d0d98a97b1630bfface9ed4cc903e1223c80761c331f3e31", // fujifilm-c200
        "f1d02bd3453a921e": "59cbacf0de0d2b89c3713ad5659f46e6ad2e15dd3d42dd74f92dd290343759ee", // fujifilm-pro-400h
        "378b0e8029f41d95": "9209fcf02b491445d3f7701c620c9af10962bb72fe54316fa9cb2496b20e2c00", // fujifilm-superia-400
        "8227c51f3a357f7d": "05fdc07d765a4b8cf27130cedea2e6f08d8ab5da5f0376b91f4cd9e6a3e04dc5", // kodak-colorplus-200
        "38973cabc8e7c560": "ace102a60181d6c0a56a6c525822abb367e5435daf6fd16f8eb8d067129c7c73", // kodak-ektar-100
        "fe08648361866010": "0fdc44cab3ffdd6eadfd0fc86c464412a254e988f36b43e71eff5df3715532c3", // kodak-gold-200
        "55ad79449742937e": "8a4e42ff9f0db8cc51ecd9794b5885ef728173f9ab3365cf801dac14471520dd", // kodak-portra-160
        "74aa48ad6c948350": "247a67337a8b73676258366053e4a67126b1c96383c1bff797c9875ddb59e8f2", // kodak-portra-160-natural
        "b8c7e2138f142b5f": "5250f5730332ea64e326990bfbe065008983809fecc44480ead5467b0057ded4", // kodak-portra-400
        "400e31b86b837eba": "3b0d9c02fa778d008f35c65e91db3321df8eacda127b4df8c37f6ee8c2dab659", // kodak-portra-800
        "393215fc847deb50": "e99166fefafe2bae9016d663ebfe1c478f940892f5d95fe9096d67eeaddc346f", // kodak-ultramax-400
        "d98d2bd54711ead4": "b947ae7b72a5fcd0ea8bbd5fbdd595cb4c8a04dff1904cc958778bba74b3accf", // kodak-vision3-500t
        "633300ec4211c37f": "89b4955fd8546e6ae637ffd119ac008a63f928f1f5f556838d010b65abf4b2d5", // kodak-vision3-500t-cinema
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2): new fingerprints, recorded on
        // fix/print-exposure-jacobian from the worktree's own bake; regenerate after integrating with the capture-light rebake.
        "fa3a1299355b5f19": "b964b64d7e5982438ef676174d1ff0ef48c74d331344a02689e583b0989eb2a0", // cinestill-800t
        "d26312686d8452f9": "7aad52d4190261d1a712ec9a6c84746cafdd00d10cebbd9bc2db42be5cd59faa", // fujifilm-c200
        "902a0c07752589c8": "5b338ee442ec3cd26305d196e76e4d5696697527a0d742d0feb9de132f7da2ec", // fujifilm-pro-400h
        "88ecb1652da5f2c2": "5108d9640c54a007db83b0e33aa3619e222adf84ea3bb2160f70867e1c479cd6", // fujifilm-superia-400
        "1b501590171e9fe9": "5291fbf20a6b29148b484066b4ccc0b24e2aeaa503ebf46719904fe26750a0da", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "5e7423f8f702db4b6e23580173a313236580c0d31bcfb9c2c124e1b0a727b323", // kodak-ektar-100
        "fb653927b821a552": "a4b1867bbfe05abdc557d3a752711c474ed1f656d0cc7b0bddf1eae64e3ce640", // kodak-gold-200
        "726b65c3e8814643": "7a5310ffb6112a32a0217bd307d1c15f601cf8757251e47c0af0ff7d594c07a5", // kodak-portra-160
        "72f687542c5fe472": "0fd304a1425f5a49235a3bbb2121837b5c5378ce768df5e6c9c5daa33e32bf3b", // kodak-portra-160-natural
        "baea7b9f35989cbe": "9e4dbc515e44e0663f8e870bd1bccc7dcae272b433bfc91824308f5d968bd88e", // kodak-portra-400
        "a4c4dc3a449ef004": "fb0ca16ddc3813da7a99adb0ecc1b26d78b8bc295e1e099afbeda7738f8a47c6", // kodak-portra-800
        "5d92b3a9e03e7945": "7769995b7cd2a41c19522a2e2db8f1aff10e335ffb75a6edf0338258faae9cca", // kodak-ultramax-400
        "68cea9cb1de55610": "f42d939d7674d11051e20a858c8d79598a9c71f985bf2eb8ab35ef8b5fac647a", // kodak-vision3-500t
        "10f0d70c4880afe2": "dc38bff51a162fc7ad8f46d2d94727122cd93e5bcf30404a9e7886b4ce8758a8", // kodak-vision3-500t-cinema
    ]

    /// Output digests for a frame with no edit with `correctedToneStep`, only where they differ from
    /// `recordedNoEditWithToneStep`. Recorded as `recordedExposedBaseWithCorrectedToneStep` was.
    static let recordedNoEditWithCorrectedToneStep: [String: String] = [
        "949d6164d3351a62": "a2a8c63623ff03c319625e8b9730cbdef0469731bdf41ebde604c5966dda49bd", // cinestill-800t
        "a6da1896b2b4f9b5": "39d23c5aaa370506e8763b13047c1087031046c95eb90f03fa84677866330177", // fujifilm-c200
        "ab3fc45ad153d406": "f05ff8039fcbaaf4d003ba4970b87d49a1203bb0cd4905a0e5e975a014604351", // fujifilm-pro-400h
        "034d966e7021564d": "082185cf82bad3d5dee2dc20eeb88953ca553f94b29be4cd728ff8850a5e3808", // fujifilm-superia-400
        // Schema 3 bake (2026-12-06)
        "801ecc281950f6df": "d0ee361d162285a3b8534899aeb3cd6bc3931bab3c4c1c6f78ddbd99e703f024", // cinestill-800t
        "2595cd8ea60b0a39": "355c4cff4616b6b481b3e85bd646ecf0f996f101c9810eca798f35d95b5f70e1", // fujifilm-c200
        "378b0e8029f41d95": "c7f4fb9501a655f01535d1136183e84af25f9a2641d18c1e8e01a089901d55fc", // fujifilm-superia-400
        "fe08648361866010": "d81650255783483ad5e69d8e9619a2784380670c8325c3514eca4e7dd158bd97", // kodak-gold-200
        "393215fc847deb50": "b91896062041184dc9ee498fdf02656e2faa0b30f2dfe56a83c407a730e9cf85", // kodak-ultramax-400
        "d98d2bd54711ead4": "31a6aafb3bcceff2b66dc1a1c04115cf58932b61bbaf44d6e45f979291e2bd5a", // kodak-vision3-500t
        "633300ec4211c37f": "dc14ac4375c3b998321e1867e9032fcbb76f5bdabdaa23a5ef2d3b3104974123", // kodak-vision3-500t-cinema
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2): new fingerprints, recorded on
        // fix/print-exposure-jacobian from the worktree's own bake; regenerate after integrating with the capture-light rebake.
        "fa3a1299355b5f19": "2485ab06f2408f671ea55f39eac43658e06c6ad6c71ae32f87d3be4997a56665", // cinestill-800t
        "d26312686d8452f9": "1144320e8e969f87efe4821c8e75e4a7102d8ac6f79ed47c78e0c57c6e57ae97", // fujifilm-c200
        "88ecb1652da5f2c2": "70ef8c54c52195e3fea0199013b4372479f7dbf93078f77ee7d6257df25ef660", // fujifilm-superia-400
        "1b501590171e9fe9": "7e0f2157a46ba432c2ed80275c9a424591341854df9805d11f5a1273e18bc3ad", // kodak-colorplus-200
        "5d92b3a9e03e7945": "d6a6f67793567277124364a5e0737ea48d69a34a917993effeff7fc8f8db206e", // kodak-ultramax-400
        "68cea9cb1de55610": "e167762e1c3912c30c1ef5ecf53015b89d154c15930ff7dc7ab1c4d120f3038e", // kodak-vision3-500t
        "10f0d70c4880afe2": "cbf6b2164d2104c0fab2e0e6829f06be95909bf7f2dc6c8577f925a3033bcd52", // kodak-vision3-500t-cinema
    ]

    @Test func recordedCompilerRendersTheBytesItRenderedBefore() throws {
        try check(Self.recorded, edits: Self.edits)
    }

    /// The toy stock and every baked stock in `build/stocks` render their recorded digests. A fresh
    /// checkout with no `build/stocks` checks the toy stock alone; when baked stocks are present, any
    /// whose fingerprint is missing from `recorded` fails rather than silently skipping coverage.
    private func check(_ recorded: [String: String], edits: () throws -> [ManualRenderSettings], tone: PrintTone = .identity) throws {
        let gpu = try GPU()
        let resolvedEdits = try edits()
        let toy = Self.toyStock()
        let toyExpected = try #require(recorded[Self.fingerprint(toy)], "missing recorded digest for \(toy.id) (\(Self.fingerprint(toy)))")
        #expect(try Self.digest(stock: toy, gpu: gpu, edits: resolvedEdits, tone: tone) == toyExpected, "\(toy.id)")

        var unrecorded: [String] = []
        for url in Self.bakedStocks {
            let stock = try Stock.load(from: url)
            let fingerprint = Self.fingerprint(stock)
            guard let expected = recorded[fingerprint] else {
                unrecorded.append("\(stock.id) (\(fingerprint))")
                continue
            }
            #expect(try Self.digest(stock: stock, gpu: gpu, edits: resolvedEdits, tone: tone) == expected, "\(stock.id)")
        }
        #expect(unrecorded.isEmpty, """
                Baked stocks have no recorded baseline digest: \(unrecorded.joined(separator: ", ")). \
                Re-record the digests in LightCompilerBaselineTests after an intended change of the bake, \
                or re-bake build/stocks if this checkout's bake is out of date.
                """)
    }

    @Test func compilerReadingTheExposedBaseRendersTheBytesItRenderedBefore() throws {
        try check(Self.recordedExposedBase, edits: Self.exposedBaseEdits)
    }

    @Test func compilerReadingTheExposedBaseWithTheToneStepRendersTheBytesItRenderedBefore() throws {
        try check(Self.recordedExposedBaseWithToneStep, edits: Self.exposedBaseEdits, tone: Self.toneStep)
    }

    /// A frame with no edit goes down the automatic path whatever the current compiler is.
    @Test func aFrameWithNoEditRendersTheBytesItRenderedBefore() throws {
        try check(Self.recordedNoEdit, edits: { [.identity] })
        try check(Self.recordedNoEditWithToneStep, edits: { [.identity] }, tone: Self.toneStep)
    }

    /// The tone step's second version renders the first's bytes on every stock but those recorded apart.
    @Test func theCorrectedToneStepRendersTheFirstsBytesButWhereItsTableDiffers() throws {
        try check(Self.recordedExposedBaseWithToneStep.merging(Self.recordedExposedBaseWithCorrectedToneStep) { $1 },
                  edits: Self.exposedBaseEdits, tone: Self.correctedToneStep)
        try check(Self.recordedNoEditWithToneStep.merging(Self.recordedNoEditWithCorrectedToneStep) { $1 },
                  edits: { [.identity] }, tone: Self.correctedToneStep)
    }

    /// A renderer keeps one tone table at a time, so a frame on either version after the other renders that version's bytes.
    @Test func oneRendererRendersEachToneVersionsOwnBytes() throws {
        let gpu = try GPU()
        let edits = try Self.exposedBaseEdits()
        for url in Self.bakedStocks {
            let stock = try Stock.load(from: url)
            let fingerprint = Self.fingerprint(stock)
            guard let corrected = Self.recordedExposedBaseWithCorrectedToneStep[fingerprint],
                  let first = Self.recordedExposedBaseWithToneStep[fingerprint] else { continue }
            let renderer = try FilmRenderer(gpu: gpu, stock: stock)
            for (tone, expected) in [(Self.toneStep, first), (Self.correctedToneStep, corrected), (Self.toneStep, first)] {
                #expect(try Self.digest(stock: stock, gpu: gpu, edits: edits, tone: tone, renderer: renderer) == expected, "\(stock.id) \(tone.version)")
            }
        }
    }
}
