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
/// `RenderGraph.version` 2026-11-19-1. The current bake's digests were taken again on `main` at
/// `c4850806` on 2026-12-10 (macOS 27.2.1 build 26B131), after structural grain's second revision
/// (#144, `+cloud-grain-2`), which moved under 0.4% of a render's pixels by at most five half-float
/// steps. The toy stock is built in code and always checked; when `build/stocks` is present, every
/// baked stock must have a recorded digest so a bake change cannot silently drop stock coverage.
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

    /// The same tone step on 2026-12-05-1, whose table is 2026-11-23-1's at these digests' settings: their balance spreads
    /// 0.15 paper stops, under the 0.20 where its offset starts to leave the balance's colour out (`PrintTone.solved`).
    static let neutralOffsetToneStep = PrintTone(burn: 0.6, dodge: 0.4, referenceStops: -0.3, version: "2026-12-05-1")

    /// The same tone step on 2026-12-10-1, which differs only on a stock whose own gray is not the scene's
    /// (`PrintTone.stockGray`): the three tungsten stocks of a schema 3 bake.
    static let stockGrayToneStep = PrintTone(burn: 0.6, dodge: 0.4, referenceStops: -0.3, version: "2026-12-10-1")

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
        "c57831f42cf2fff7": "f6aee756f00c038cdcb3df6198b95f50aeb5003d4be7bbe0fa72a9966bf325ff", // light-toy, taken again at `c4850806` on 2026-12-10: one pixel of its first edit is one half-float step off since #48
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
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2). Re-recorded on `main` at `c4850806` on
        // 2026-12-10 (macOS 27.2.1 build 26B131), after structural grain's second revision (#144, `+cloud-grain-2`).
        "fa3a1299355b5f19": "8c6449478271c7495e5ce5d3611638eea3b1844c9fd50ed657cb59a68c498254", // cinestill-800t
        "d26312686d8452f9": "09becf4ae7829d3e2cd997a8edee7c3b8182dd4f6de59a556776cb9eab2b0f5c", // fujifilm-c200
        "902a0c07752589c8": "7c08fd11030f097989c6146fb8778aad8b1427bd27ef8f64e26b8595c6fb3075", // fujifilm-pro-400h
        "88ecb1652da5f2c2": "79d801401bb45b2fbc8c574afca7d26efc05bd092035d108170d056626ee9bd7", // fujifilm-superia-400
        "1b501590171e9fe9": "a7065115fa9926eb027404fcbaf1056ee7ceb95a78d111ea08f0c4e435a98b5a", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "0d9558d9b3af56be8ec31f1890160e8f8eca4d04f43838a4a0cd8c304e797f80", // kodak-ektar-100
        "fb653927b821a552": "eafcf2b1cb6725c74aa3a83f0f7698de6c3de570d55fa12fe43bca10a035f8bd", // kodak-gold-200
        "726b65c3e8814643": "14509bad9acce3c6f1d9b5a4b58597d68c86ae15bcf3db024051e42316fbb59a", // kodak-portra-160
        "72f687542c5fe472": "9a0f9a76870926e35008094771a6721c1498f081092e635544f9b41b6cf3dfa1", // kodak-portra-160-natural
        "baea7b9f35989cbe": "f67899d4c379ac8f46e5362a300535c4aa0303ed8497451b1cbc8e54033264cc", // kodak-portra-400
        "a4c4dc3a449ef004": "f8c4f832d685a34bccd7d08ccf5b277b03d3e1046ddb355a870757bd4a723e95", // kodak-portra-800
        "5d92b3a9e03e7945": "92fc3dd8782a305b91617a6af0e0b65fb7e89229e7ee503d7ab34f7e9a765454", // kodak-ultramax-400
        "68cea9cb1de55610": "c815dae17e1977db533371a715ed5af4ceb2c7d0e522f09cb5a9db3e73397126", // kodak-vision3-500t
        "10f0d70c4880afe2": "ad8423e9c435dbd40fd0026ceb2c70e55667ec4dc6df88e1d2b0d077c2e6a1d0", // kodak-vision3-500t-cinema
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
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2). Re-recorded on `main` at `c4850806` on
        // 2026-12-10 (macOS 27.2.1 build 26B131), after structural grain's second revision (#144, `+cloud-grain-2`).
        "fa3a1299355b5f19": "e966ab9f1df59826289e6cf97eefb4743226e9a85210fc46f69e01f57fc127b2", // cinestill-800t
        "d26312686d8452f9": "50796b8772744b3a62b93ee0543adaddd964541fd96ddf028d7c290a7595a20b", // fujifilm-c200
        "902a0c07752589c8": "95616e38830fbf54a55b3f4b9d6d6462003809c6046395c46e0dea25bb1f750c", // fujifilm-pro-400h
        "88ecb1652da5f2c2": "d176f29d15aed31c3769dac386d6491ff9b042373c2edefe4e0a22befdeebee8", // fujifilm-superia-400
        "1b501590171e9fe9": "ae31672fe04139ebf19ab7265e9dc6036e5646859ecbde03ce5f215c4d2ee708", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "da517c9057800179c9d632456e579ed8180e3c8bff31a4632aee6ec6ea6b1741", // kodak-ektar-100
        "fb653927b821a552": "59abb60715e2aed429f5b2445d143ec2972a689d2dee923607366dc6b3e98ab5", // kodak-gold-200
        "726b65c3e8814643": "6330755f4da5ae4623ea8ff6ef2a85a5dac262bf70dc4f5c63b2c466993a9b75", // kodak-portra-160
        "72f687542c5fe472": "79c171371a3e1d355cc1919751892ae2ff13f3f152ce3e00ae97f90e181e9879", // kodak-portra-160-natural
        "baea7b9f35989cbe": "61e56e4528ffebf9d96a9cc4b9fe81d82ef2d3da912fd00b9e736891f625b521", // kodak-portra-400
        "a4c4dc3a449ef004": "6568680cc19043aad13b07d8d55a97921685f02a3187e748384284f00f4956d7", // kodak-portra-800
        "5d92b3a9e03e7945": "21ccb9a6075bf7eb379eb33982afe1c705855921d8f7d7fad3ab940526663793", // kodak-ultramax-400
        "68cea9cb1de55610": "8843636256c77a462135cf4b9b866f37f7a593fd6f9a8e23a55b9b600d06593e", // kodak-vision3-500t
        "10f0d70c4880afe2": "1dd66e8f1c02529ea270e530b17c734552d56b5feab634280e46b4baa30aed47", // kodak-vision3-500t-cinema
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
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2). Re-recorded on `main` at `c4850806` on
        // 2026-12-10 (macOS 27.2.1 build 26B131), after structural grain's second revision (#144, `+cloud-grain-2`).
        "fa3a1299355b5f19": "c21ec2f2fecac397f27226b1eea08c2896ad18e802c8ed473c5cbe10512b5936", // cinestill-800t
        "d26312686d8452f9": "99422502a18d0ed82645527e4c2b6ec7dc7e597fd1e7f13e244c57b603948e04", // fujifilm-c200
        "902a0c07752589c8": "52c6ced0c6a0f7eb9b77299917b604c7efd551684542ec5ab1ff464397dfb161", // fujifilm-pro-400h
        "88ecb1652da5f2c2": "eacee794163604fcd8cb5a53cc83ed4a2c5d679a7d249066e69b2b30b2596c64", // fujifilm-superia-400
        "1b501590171e9fe9": "07a6fff6acb876a2619b762412b4413646ed8305cf4e90305704b85136be0bd5", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "c809c1d4e89d1925a831807dfee986dbe05d9c8efa83bd0444cccc001c079fbe", // kodak-ektar-100
        "fb653927b821a552": "4680b0cdbaa6cbcaa9ecc09168900005182c835e3953b43b33301a38b5b5cfa5", // kodak-gold-200
        "726b65c3e8814643": "36bf6c5fd524bf5bf7d2959781817a652d3e8fa0fb170fe9cca9473db2173fb4", // kodak-portra-160
        "72f687542c5fe472": "8708c9628343e049899c86a614001e218c9eea5c87f402d69622b35a38236bd7", // kodak-portra-160-natural
        "baea7b9f35989cbe": "5683fc59805b707c73ca50c18fe10e6ad96807f450f09ac255a168d216de9e9c", // kodak-portra-400
        "a4c4dc3a449ef004": "a545cebfb092e184fc6a1c9843ea9f1f9c04f713a1bb474f76f48bf825aa930b", // kodak-portra-800
        "5d92b3a9e03e7945": "a0998f0c1c0764f30dc2d4dfe846c261f2a2b6e8d7df813ab202566f51ccbdd7", // kodak-ultramax-400
        "68cea9cb1de55610": "851b346098feb2ab7ed8838a891969c8b44e06c02b4040df8fc3713c3d1f6fb8", // kodak-vision3-500t
        "10f0d70c4880afe2": "6c8ffca80d7c92f7f2f10588b6f06507fa41daf70a205fd841eeee5ecc118813", // kodak-vision3-500t-cinema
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
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2). Re-recorded on `main` at `c4850806` on
        // 2026-12-10 (macOS 27.2.1 build 26B131), after structural grain's second revision (#144, `+cloud-grain-2`).
        "fa3a1299355b5f19": "e49a39895275b19f018d81d27d80ae0ffdbe08ecf93034ecadc267d2893bc55b", // cinestill-800t
        "d26312686d8452f9": "0b3316754df7a0372f2f4ea877248e1c6419f029a53dfb3610feb5ea4332e58a", // fujifilm-c200
        "88ecb1652da5f2c2": "0bc76cb72b59e5a547461222b0df8e1d7384e72a98e4ea4c2625418ab9883f72", // fujifilm-superia-400
        "1b501590171e9fe9": "1ab06f79f2e2b9f62acbf073fb6e6e97db5235469e846ff47a793ed95a5a6a12", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "d871cab88c273321d4d52abdc15d3a31ce9dbbaf450b561805e45326846badbf", // kodak-ektar-100
        "fb653927b821a552": "95a756881055028694ea78d544c520d81242dac43e514755928d2e7468e77f8a", // kodak-gold-200
        "5d92b3a9e03e7945": "2fe8ac8a5fb141ba11cf33a225cb06c30ba2e83ecdc06e47f67a6cf9d4d04dae", // kodak-ultramax-400
        "68cea9cb1de55610": "bd48cf89ed32cb544b49ab22d99d956125727ac027094e40aac6736ffb225407", // kodak-vision3-500t
        "10f0d70c4880afe2": "61f9d808f5e28e22df2d331a01bdbc689d0e513331979034edbf08c44ce1b54d", // kodak-vision3-500t-cinema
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
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2). Re-recorded on `main` at `c4850806` on
        // 2026-12-10 (macOS 27.2.1 build 26B131), after structural grain's second revision (#144, `+cloud-grain-2`).
        "fa3a1299355b5f19": "458bb535b5cf0528c18d32c44ae5883cef99a1baac8f472905b74f8d491dbb5e", // cinestill-800t
        "d26312686d8452f9": "25facf025618f27eeecb4e2859dfc81d36d33005d41bd76ecef38d826a3c4ce7", // fujifilm-c200
        "902a0c07752589c8": "3006a202c7944468352c41c5d7651d560427061514d977d753e894453221dbb7", // fujifilm-pro-400h
        "88ecb1652da5f2c2": "a87d6a0aff5a35432e4141ecab7cd3bd86b29347ea4e7da68a0f7fdd3c2ca99e", // fujifilm-superia-400
        "1b501590171e9fe9": "57d47a2ab9cccec720f4c65b7a201c023810d0ae75408cf5aafb2b893c3f9d2c", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "5fa460c81898866a5000e3d685b805e6489905e7701c6afef083f42ce02a3639", // kodak-ektar-100
        "fb653927b821a552": "17633910a2d6752c3c25b15207af50235e52e15ad39625d3450cf58edda7e872", // kodak-gold-200
        "726b65c3e8814643": "e222d75dc02ba9f42b14283199056c1ffef1402cd5fb1893413f88f358512e97", // kodak-portra-160
        "72f687542c5fe472": "bd69f8a5e1c9aea150824f40d223f951dac59749f6aee977daa6a770f739e985", // kodak-portra-160-natural
        "baea7b9f35989cbe": "b6f062933221b14842284347dd86396ff6b7caafafa9b1bb6ab9048cc7c72773", // kodak-portra-400
        "a4c4dc3a449ef004": "fb16219c7161d166a82de07624165f9ac8c7a0404d7cffea11c88544672a1878", // kodak-portra-800
        "5d92b3a9e03e7945": "4cbd3f39e09f13586f79256bc67b6069fd37d93d084a92e5d68ae0a41cbd606f", // kodak-ultramax-400
        "68cea9cb1de55610": "8529f367e79eeac426f2d5f6036615b04c94723b1557f77c3fe9bb420c4ec180", // kodak-vision3-500t
        "10f0d70c4880afe2": "81c06dd7d855a1b7d23d32323730ff820806f111091f4afd92e5ca19d6887057", // kodak-vision3-500t-cinema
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
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2). Re-recorded on `main` at `c4850806` on
        // 2026-12-10 (macOS 27.2.1 build 26B131), after structural grain's second revision (#144, `+cloud-grain-2`).
        "fa3a1299355b5f19": "b4e28e24e79be3d5e1c4297c4335d4ccbc64ca676598acae10a42b7ff9d5d57c", // cinestill-800t
        "d26312686d8452f9": "eede44cec64855d1a1da21debfd0baf345a41e451602c0842375c9acd6b489a9", // fujifilm-c200
        "902a0c07752589c8": "550ec3878fb6b8382f6c81187a095a9d7237cd349d492093364982f5ddd07262", // fujifilm-pro-400h
        "88ecb1652da5f2c2": "2d345e38ed3a6ade83a3132c0b4e1ffabc94962366c242e6c102c5299c489596", // fujifilm-superia-400
        "1b501590171e9fe9": "732c77afe362524c14cabcfd61a00617c85efd575a28c5c883963ef08b832a62", // kodak-colorplus-200
        "5cb0552aa20fe5e7": "4b13ec3efa058256276a5371811008fa2d3083c2bef499dd7f4904a0b52c092a", // kodak-ektar-100
        "fb653927b821a552": "790481c2bafa4bec2fc955f8e9baa1e362753e8fdaee87c77927f6ce51cbda48", // kodak-gold-200
        "726b65c3e8814643": "52f11206009c74543e0bda710bd9a2098fbfc20f014340765bfbf27ec9485762", // kodak-portra-160
        "72f687542c5fe472": "99113c577bc21e7f43d78d34165735ae5a13e27fe3edca9b116c0f3ac830b7f4", // kodak-portra-160-natural
        "baea7b9f35989cbe": "553e603facd88456631b21c3f2323914da6b11a621df89e71fd02dc632f91a7c", // kodak-portra-400
        "a4c4dc3a449ef004": "54c6eaade81a95822a1772cae95105d0888cecd68261a0d27b8bfa04f2260e32", // kodak-portra-800
        "5d92b3a9e03e7945": "7fec53fc181632286b571d7fd9cff182a8d64e88e587f8d27a7221941b3954ac", // kodak-ultramax-400
        "68cea9cb1de55610": "f692a8f62a59524312d45bd35f7af8f772cba6f808af4c3535b8beb425a1c499", // kodak-vision3-500t
        "10f0d70c4880afe2": "4612cea2ce504b467aade25bfd6cec1d09894a80e7d30915270349d21cf050cc", // kodak-vision3-500t-cinema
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
        // Schema 3 bake with print.exposureJacobian (2026-12-08, colour audit A2). Re-recorded on `main` at `c4850806` on
        // 2026-12-10 (macOS 27.2.1 build 26B131), after structural grain's second revision (#144, `+cloud-grain-2`).
        "fa3a1299355b5f19": "bc588bbd27c20240afdff75fcb7a7c0fd7a22273726fe0d6d4bd66e37dbc205b", // cinestill-800t
        "d26312686d8452f9": "61f6cc5c9b6d8eb75e7459b7e84f73aa0eba81a8e556242e7f3455f530f8c3b6", // fujifilm-c200
        "88ecb1652da5f2c2": "33a62e1175ee86f1b96a6af1d8a7eb17b563821cff09247b9e1a6d7ffea7ef6c", // fujifilm-superia-400
        "1b501590171e9fe9": "b436247c546faaf31ce0449980d3f3e0bd88dcd0959dde617e5e37f5f3bf7f16", // kodak-colorplus-200
        "5d92b3a9e03e7945": "241a95c2ff403bd4c0b8de86bf83f662059d8f8f7b2543c077742150a89a0b98", // kodak-ultramax-400
        "68cea9cb1de55610": "77f74d922d0b5cd973f397ea0674dc2bf9e0640a4f90c201095ec848d534d74e", // kodak-vision3-500t
        "10f0d70c4880afe2": "625e42136a87fdeed01a6637a0b8c6fc29dc20b3768038caaa4f491a1540f1b0", // kodak-vision3-500t-cinema
    ]

    @Test func recordedCompilerRendersTheBytesItRenderedBefore() throws {
        try check(Self.recorded, edits: Self.edits)
    }

    /// Output digests for `exposedBaseEdits()` with `stockGrayToneStep`, only where they differ from `correctedToneStep`'s:
    /// the stocks whose own gray is not the scene's. Recorded on `fix/schema3-test-models` on 2026-12-10 (macOS 27.2.1 build
    /// 26B131), where the same run rendered 2026-11-23-1's and 2026-12-05-1's digests on every stock as the code before
    /// 2026-12-10-1 did.
    static let recordedExposedBaseWithStockGrayToneStep: [String: String] = [
        "fa3a1299355b5f19": "54c93596467fa09167bc3f5fef46138249011979ae20ebb01185dd1e968b9a0e", // cinestill-800t
        "68cea9cb1de55610": "22fe7a7254f0930c3dd55443a72e64344060859b18188a28915d27ed18a4a21c", // kodak-vision3-500t
        "10f0d70c4880afe2": "63feb4827af05a42dad2ae92d9af7605f95305bb20ba483e3357913633b51024", // kodak-vision3-500t-cinema
    ]

    /// Output digests for a frame with no edit with `stockGrayToneStep`, only where they differ from `correctedToneStep`'s.
    /// Recorded as `recordedExposedBaseWithStockGrayToneStep` was.
    static let recordedNoEditWithStockGrayToneStep: [String: String] = [
        "fa3a1299355b5f19": "7f3419a9f0268abe89cc0f390e2b92cbd10977cd50cdef969d17b53af10e8f56", // cinestill-800t
        "68cea9cb1de55610": "c52a1e747c27c017ac954d4ecb3a0cd0995adb3a225906c12acb0177cff6ece5", // kodak-vision3-500t
        "10f0d70c4880afe2": "c0e710d9df90f44f465f92bea873ed82ea317f39750d81efede3a3e13e031d8f", // kodak-vision3-500t-cinema
    ]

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

    /// A frame saved on 2026-12-05-1 renders the second version's bytes at these settings on every stock, the tungsten ones
    /// too, and the current version renders them on every stock but those: there its table and its burn's colour follow the
    /// stock's own gray, and the bytes are recorded apart.
    @Test func theLaterToneStepsRenderTheCorrectedOnesBytesButOnAStockOfAnotherGray() throws {
        let exposed = Self.recordedExposedBaseWithToneStep.merging(Self.recordedExposedBaseWithCorrectedToneStep) { $1 }
        let noEdit = Self.recordedNoEditWithToneStep.merging(Self.recordedNoEditWithCorrectedToneStep) { $1 }
        try check(exposed, edits: Self.exposedBaseEdits, tone: Self.neutralOffsetToneStep)
        try check(noEdit, edits: { [.identity] }, tone: Self.neutralOffsetToneStep)
        try check(exposed.merging(Self.recordedExposedBaseWithStockGrayToneStep) { $1 }, edits: Self.exposedBaseEdits,
                  tone: Self.stockGrayToneStep)
        try check(noEdit.merging(Self.recordedNoEditWithStockGrayToneStep) { $1 }, edits: { [.identity] }, tone: Self.stockGrayToneStep)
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
            // The current version keeps a gray of its own beside the table where the stock's is not the scene's.
            let current = Self.recordedExposedBaseWithStockGrayToneStep[fingerprint] ?? corrected
            for (tone, expected) in [(Self.toneStep, first), (Self.correctedToneStep, corrected), (Self.stockGrayToneStep, current),
                                     (Self.neutralOffsetToneStep, corrected), (Self.stockGrayToneStep, current), (Self.toneStep, first)] {
                #expect(try Self.digest(stock: stock, gpu: gpu, edits: edits, tone: tone, renderer: renderer) == expected, "\(stock.id) \(tone.version)")
            }
        }
    }
}
