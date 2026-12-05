import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

// argent-spike bracket-synth and argent-spike merge: a synthetic bracket written from the uncompressed sample,
// and a folder's bracket merged (docs/bracket-merge-plan.md, section 5.1), for measuring and for looking.

let bracketUsage = """
usage: argent-spike bracket-synth SAMPLE.ARW FOLDER [--stops S,S,...] [--shift INDEX:DX,DY] [--noise scaled | modelled:SEED]
                                  [--first N] [--apart SECONDS]
       argent-spike merge FOLDER | FILE.ARW ... [--out DIR] [--base FILE] [--long-side N] [--stock DIR] [--moved]

bracket-synth writes one ARW a member into FOLDER, named DSC<first>.ARW onward, from the uncompressed sample:
    --stops S,S,...  each member's exposure over the sample's, in stops (default: -2,0,2)
    --shift I:DX,DY  member I's picture moved DX periods right and DY down on the sensor, two pixels a period;
                     as many as wanted (default: none)
    --noise          scaled: the sample's own noise, scaled with its light; modelled:SEED: the sensor's noise at each
                     member's light from the body's model, from SEED (default: modelled:1)
    --first N        the first file's number (default: 1)
    --apart SECONDS  between captures (default: 0.3)

merge plans the merge as the app does (MergePlanner: its checks, the base, each frame fitted to it at 2048 pixels, a frame
that does not line up left out), merges them at the decode size asked for, and writes the merged
linear frame as a half-float TIFF in extended linear Rec. 2020 (<first>-merged.tif) and a developed JPEG
(<first>-merged.jpg):
    --out DIR        output folder (default: ./argent-out)
    --base FILE      the base (default: the frame whose exposure compensation is nearest 0, the middle of a tie)
    --long-side N    merge at this long side (default: full size)
    --stock DIR      develop with a baked stock (default: the built-in neutral print)
    --moved          also write the moved mask, <first>-moved.png
"""

private func bracketFail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write("error: \(message)\n".data(using: .utf8)!)
    exit(code)
}

func bracketSynth(_ arguments: [String]) -> Never {
    guard arguments.count >= 2 else { print(bracketUsage); exit(2) }
    let sample = URL(fileURLWithPath: arguments[0]), folder = URL(fileURLWithPath: arguments[1], isDirectory: true)
    var stops: [Double] = [-2, 0, 2], shifts: [Int: SIMD2<Int>] = [:]
    var noise = BracketSynth.Noise.modelled(seed: 1), first = 1, apart = 0.3
    var iterator = arguments.dropFirst(2).makeIterator()
    while let argument = iterator.next() {
        switch argument {
        case "--stops":
            guard let values = iterator.next()?.split(separator: ",").compactMap({ Double($0) }), !values.isEmpty else {
                print(bracketUsage); exit(2)
            }
            stops = values
        case "--shift":
            let parts = iterator.next()?.split(separator: ":") ?? []
            let d = parts.count == 2 ? parts[1].split(separator: ",").compactMap { Int($0) } : []
            guard let index = parts.first.flatMap({ Int($0) }), d.count == 2 else { print(bracketUsage); exit(2) }
            shifts[index] = SIMD2(d[0], d[1])
        case "--noise":
            let value = iterator.next() ?? ""
            if value == "scaled" {
                noise = .scaled
            } else if value.hasPrefix("modelled:"), let seed = UInt64(value.dropFirst("modelled:".count)) {
                noise = .modelled(seed: seed)
            } else { print(bracketUsage); exit(2) }
        case "--first":
            guard let value = iterator.next().flatMap({ Int($0) }), value >= 0 else { print(bracketUsage); exit(2) }
            first = value
        case "--apart":
            guard let value = iterator.next().flatMap({ Double($0) }), value >= 0 else { print(bracketUsage); exit(2) }
            apart = value
        default:
            print(bracketUsage); exit(2)
        }
    }
    let members = stops.enumerated().map { i, s in
        BracketSynth.Member(stops: s, shift: shifts[i] ?? .zero, secondsAfterFirst: Double(i) * apart)
    }
    do {
        let start = ContinuousClock.now
        let urls = try BracketSynth.write(from: sample, into: folder, members: members, noise: noise, firstNumber: first)
        for (url, member) in zip(urls, members) {
            let info = try ARWFrameInfo.read(from: url)
            print(String(format: "%@  %+.2f stops  1/%.0f s  compensation %+.2f  shift %d,%d periods", url.lastPathComponent,
                         member.stops, 1 / (info.exposureTime ?? .nan), info.exposureBias ?? .nan, member.shift.x, member.shift.y))
        }
        print(String(format: "wrote %d frames in %.1f s, %@ noise, into %@", urls.count, (ContinuousClock.now - start).seconds,
                     "\(noise)", folder.path))
        exit(0)
    } catch {
        bracketFail("\(error)")
    }
}

/// A decoder that hands the pipeline a frame already made, the merged one.
private final class MadeFrame: RawDecoder {
    let frame: LinearFrame
    init(_ frame: LinearFrame) { self.frame = frame }
    func decode(_ url: URL, options: DecodeOptions) throws -> LinearFrame { frame }
}

func mergeBracket(_ arguments: [String]) -> Never {
    var inputs: [URL] = [], out = URL(fileURLWithPath: "argent-out"), baseName: String?, longSide: Int?, stockPath: URL?
    var wantsMoved = false
    var iterator = arguments.makeIterator()
    while let argument = iterator.next() {
        switch argument {
        case "--out": out = URL(fileURLWithPath: iterator.next() ?? { print(bracketUsage); exit(2) }())
        case "--base": baseName = iterator.next()
        case "--long-side": longSide = iterator.next().flatMap { Int($0) }
        case "--stock": stockPath = iterator.next().map { URL(fileURLWithPath: $0) }
        case "--moved": wantsMoved = true
        case "-h", "--help": print(bracketUsage); exit(2)
        default: inputs.append(URL(fileURLWithPath: argument))
        }
    }
    let files = collectRawFiles(inputs)
    guard files.count >= 2 else { bracketFail("a merge needs two frames or more; found \(files.count)", code: 2) }
    do {
        // The planner's checks, base, fits and left-out members, as the app's Merge dialog has them (MergePlanner).
        let frames = try files.enumerated().map { Frame(id: $0.offset, url: $0.element, info: try ARWFrameInfo.read(from: $0.element)) }
        let base: URL?
        if let baseName {
            guard let match = files.first(where: { $0.lastPathComponent == baseName }) else { bracketFail("\(baseName) is not one of the frames") }
            base = match
        } else {
            base = nil
        }
        let choices = DecoderChoices(route: .raw9)
        let planner = try MergePlanner(decoderChoices: choices)
        let fitStart = ContinuousClock.now
        let plan = try planner.plan(frames, base: base)
        let gpu = planner.gpu
        print("device   \(gpu.device.name)")
        print("base     \(plan.frame.baseURL.lastPathComponent)")
        let size = Double(plan.preview.width)
        for (member, recorded) in zip(plan.members, plan.document.members) {
            if member.url == plan.frame.baseURL { print("\(recorded.fileName)  base"); continue }
            if let leftOut = plan.leftOut.first(where: { $0.url == member.url }) { print("\(recorded.fileName)  \(leftOut.line)"); continue }
            let h = recorded.homography
            let centre = h == MergeDocument.identity ? "identity"
                : String(format: "moves the centre %+.2f,%+.2f px at %d", (h[2] + 0.5 * (h[0] + h[1]) - 0.5) * size,
                         (h[5] + 0.5 * (h[3] + h[4]) - 0.5) * Double(plan.preview.height), plan.preview.width)
            print(String(format: "%@  measured %+.3f stops  %@", recorded.fileName, recorded.exposureStops, centre))
        }
        print("status   \(plan.status.line)")
        print(String(format: "plan     %.0f ms", (ContinuousClock.now - fitStart).milliseconds))

        // The merge at the size asked for, through FrameDecoder, as a develop or a preview makes it.
        var mergeOptions = DecodeOptions()
        mergeOptions.maxLongSide = longSide
        mergeOptions.lensCorrection = false
        if longSide == nil { mergeOptions.tileSize = RollDeveloper.decodeTile; mergeOptions.learnedTileSize = RollDeveloper.learnedDecodeTile }
        let decoder = ChosenDecoder(gpu: gpu, choices: choices)
        let mergeStart = ContinuousClock.now
        let result = try FrameDecoder(gpu: gpu).merge(plan.frame, check: .same, wantsMoved: wantsMoved) {
            try decoder.decode($0, options: mergeOptions)
        }
        print(String(format: "merge    %d by %d in %.0f ms, %d moved regions, holds light to %+.2f stops over mid-gray",
                     result.frame.width, result.frame.height, (ContinuousClock.now - mergeStart).milliseconds, result.movedRegions,
                     result.ceilingStops ?? .nan))

        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let name = plan.frame.name
        let tiff = out.appendingPathComponent(name + ".tif")
        try writeHalfFloatTIFF(result.frame.texture, colorSpace: gpu.workingColorSpace, to: tiff)
        print("linear   \(tiff.path)")
        if let moved = result.moved {
            let png = out.appendingPathComponent(name.replacingOccurrences(of: "-merged", with: "-moved") + ".png")
            try writeMask(moved.texture, to: png)
            print("moved    \(png.path)")
        }
        let made = MadeFrame(result.frame)
        let pipeline = try stockPath.map { try DevelopPipeline(gpu: gpu, decoder: made, stock: try Stock.load(from: $0)) }
            ?? DevelopPipeline(gpu: gpu, decoder: made, lut: LUT3D.neutralPrint())
        let jpeg = out.appendingPathComponent(name + ".jpg")
        var developOptions = mergeOptions
        developOptions.lensCorrection = true
        let t = try pipeline.develop(plan.frame.baseURL, to: jpeg, options: developOptions, format: .jpeg(quality: 0.92))
        print(String(format: "develop  %.0f ms, %@", t.total * 1000, jpeg.path))
        exit(0)
    } catch {
        bracketFail("\(error)")
    }
}

/// The texture's RGBA as a half-float TIFF, top row first: the texture runs from the picture's bottom.
func writeHalfFloatTIFF(_ texture: MTLTexture, colorSpace: CGColorSpace, to url: URL) throws {
    let width = texture.width, height = texture.height, row = width * 8
    var pixels = [UInt8](repeating: 0, count: row * height)
    pixels.withUnsafeMutableBytes {
        texture.getBytes($0.baseAddress!, bytesPerRow: row, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
    }
    var flipped = [UInt8](repeating: 0, count: pixels.count)
    for y in 0..<height { flipped[(y * row)..<((y + 1) * row)] = pixels[((height - 1 - y) * row)..<((height - y) * row)] }
    let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.floatComponents.rawValue
                            | CGBitmapInfo.byteOrder16Little.rawValue)
    guard let provider = CGDataProvider(data: Data(flipped) as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: row, space: colorSpace,
                              bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil)
    else { throw ArrayError(description: "could not make the TIFF at \(url.path)") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw ArrayError(description: "could not write \(url.path)") }
}

/// An `r8Unorm` mask as a gray PNG, top row first.
func writeMask(_ texture: MTLTexture, to url: URL) throws {
    let width = texture.width, height = texture.height
    var bytes = [UInt8](repeating: 0, count: width * height)
    bytes.withUnsafeMutableBytes {
        texture.getBytes($0.baseAddress!, bytesPerRow: width, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
    }
    var flipped = [UInt8](repeating: 0, count: bytes.count)
    for y in 0..<height { flipped[(y * width)..<((y + 1) * width)] = bytes[((height - 1 - y) * width)..<((height - y) * width)] }
    guard let provider = CGDataProvider(data: Data(flipped) as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                              provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw ArrayError(description: "could not make the PNG at \(url.path)") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { throw ArrayError(description: "could not write \(url.path)") }
}
