import Foundation
import Testing
@testable import ArgentCore
@testable import ArgentRoll

/// Gate G5 of docs/bracket-merge-plan.md section 6, on `BracketSynth`'s brackets of the CC0 uncompressed sample: a merged
/// frame of three and of nine members developed through `RollDeveloper` to JPEG at the default memory target, through
/// Portra 400 where `build/stocks` holds it, the kernel's peak footprint during the develop and the time it took, against
/// section 5.6's 7.5 s for three and the 2000 MiB target. Gated like the other measurement suites, and run alone: a bare
/// `MergeMeasureTests` filter also takes `BracketMergeMeasureTests`, whose merges run beside these and swell the footprint.
///
///     ARGENT_MEASURE=1 swift test -c release -Xswiftc -enable-testing --filter 'ArgentRollTests\.MergeMeasureTests'
@Suite(.serialized, .syntheticRaws) struct MergeMeasureTests {
    static var enabled: Bool { ProcessInfo.processInfo.environment["ARGENT_MEASURE"] != nil && Brackets.hasSample }

    static var stock: Stock {
        let portra = FrameViewMeasureTests.root.appendingPathComponent("build/stocks/kodak-portra-400")
        return (try? Stock.load(from: portra)) ?? Brackets.toyStock()
    }

    /// The bracket planned, written and scanned to one merged frame, with its recipe.
    static func merged(_ name: String, members: [BracketSynth.Member], library: URL,
                       digests: SourceDigests, writer: RecipeWriter, stock: Stock) async throws -> (Frame, Recipe, URL) {
        let (folder, urls) = try Brackets.roll(name, members: members)
        let frames = try Brackets.frames(urls)
        let base = try #require(frames.first { abs($0.info.exposureBias ?? 1) < 1e-6 } ?? frames.first)
        try RecipeStore.write(Recipe(frame: base, byteCount: RecipeStore.byteCount(of: base.url), stock: stock, stockDigest: stock.digest,
                                     roll: RollControls(), own: FrameControls()), for: base, library: library)
        let planner = try MergePlanner(decoderChoices: DecoderChoices(), digests: digests)
        let plan = try planner.plan(frames)
        let written = try await MergeWriter.write(plan, library: library, recipeWriter: writer, digests: digests)
        let frame = try #require(await RollScanner.scan(folder, digests: digests).frames.first)
        return (frame, try #require(written.recipe), folder)
    }

    @Test(.enabled(if: enabled), arguments: [3, 9])
    func aMergedFrameDevelops(_ count: Int) async throws {
        let digests = SourceDigests(settle: 0), writer = RecipeWriter(digests: digests), stock = Self.stock
        let library = SyntheticRaw.folder.appendingPathComponent("g5-library-\(count)", isDirectory: true)
        // Three at ±2 stops, nine at ±2 in half stops: what the a7 IV's bracket drive takes.
        let members = BracketSynth.evenly(count: count, span: 2, secondsApart: 0.3)
        let (frame, recipe, folder) = try await Self.merged("g5-\(count)", members: members, library: library, digests: digests,
                                                             writer: writer, stock: stock)
        let developer = try RollDeveloper(stocks: [stock], software: "Argent measure", library: library, digests: digests,
                                          recipeWriter: writer)
        // One develop to compile and warm the decoder, then one measured, into another folder.
        _ = await developer.develop([RollDeveloper.Job(frame: frame, recipe: recipe)], to: folder.appendingPathComponent("warm"),
                                    output: OutputSettings())
        developer.trim()
        let start = physicalFootprint()
        resetFootprintPeak()
        let began = ContinuousClock.now
        let outcomes = await developer.develop([RollDeveloper.Job(frame: frame, recipe: recipe)], to: folder.appendingPathComponent("out"),
                                               output: OutputSettings())
        let seconds = (ContinuousClock.now - began).seconds
        let peak = footprintPeakSinceReset()
        let target = developer.memoryTarget
        print(String(format: "MEASURE G5 merged frame of %d through %@ to JPEG: %.2f s; peak footprint %d MiB (%d above the %d MiB before it), target %d MiB, weighed %d MiB; %@",
                     count, stock.id, seconds, peak >> 20, (peak - start) >> 20, start >> 20, target >> 20,
                     (developer.lastWeighedDecodeCost ?? 0) >> 20, developer.lastGateReport ?? "no gate report"))
        #expect(outcomes.first?.file?.lastPathComponent == "DSC04101-merged.jpg")
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
