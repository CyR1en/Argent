import CoreGraphics
import Foundation
import ImageIO

/// Exposure brackets made from one real raw, so the merge can be built and measured before a real
/// bracket exists (docs/bracket-merge-plan.md, section 5.1). Only five sample raws exist and none is a
/// bracket.
///
/// From an a7 IV uncompressed raw, the CC0 sample `ILCE-7M4_DSC06673_FullFrame-Raw-Uncompressed.ARW`,
/// it writes one new ARW a member: the mosaic's values scaled about the black level by `2^stops` and
/// clipped at the white level, the picture shifted by whole Bayer periods where asked (a hand-held
/// bracket), and the headers rewritten in place, every field at its own length, so the members read
/// as frames taken moments apart at different exposures:
///
/// - Exif ExposureTime: the sample's times `2^stops`, the shutter a bracket in aperture priority moves.
/// - Exif ExposureBiasValue: the sample's plus `stops` less the bracket's middle member's, since a
///   camera centres its bracket on the meter.
/// - DateTime (IFD0 and IFD1), Exif DateTimeOriginal and DateTimeDigitized, and the three SubSecTime
///   fields: the sample's capture time plus `secondsAfterFirst`, to the digits the fields hold.
/// - Exif ShutterSpeedValue where the file has one; ISOSpeedRatings and RecommendedExposureIndex when
///   a member sets its ISO.
/// - The three embedded JPEGs (IFD0's preview, IFD1's thumbnail, IFD2's full-size picture), which the
///   contact sheet and the import review show before any decode: the camera's picture taken to linear
///   light through the sRGB curve, given the member's gain, clipped and encoded again into the bytes
///   the original held, the rest zero. A stand-in for the camera's own rendering, which would place
///   its tone curve elsewhere; a picture that will not fit even at the lowest quality tried is left
///   as it was.
///
/// Sony's maker note, which repeats some of these in enciphered blocks, is left as it is: neither
/// `ARWFrameInfo` nor either decoder reads it. The members are named `DSC0xxxx.ARW` from `firstNumber`.
///
/// The noise is the sample's own, scaled with its signal (`Noise.scaled`), or modelled
/// (`Noise.modelled`): the sample is taken as the scene, clean, and each member is given the shot and
/// read noise `BodyNoise` gives at its exposure and ISO, so a brighter member is cleaner in the shadows
/// as a real one is. The sample's own noise is then part of that scene, the same in every member and in
/// every seed; a measurement of the noise a merge leaves takes the difference of two seeds.
public enum BracketSynth {
    public struct Member: Sendable, Equatable {
        /// The member's exposure over the sample's, in stops: its signal is the sample's times `2^stops`.
        public var stops: Double
        /// The picture's shift in whole Bayer periods, two samples each, right and down on the sensor.
        public var shift: SIMD2<Int>
        /// When the member was taken, after the sample's capture time.
        public var secondsAfterFirst: Double
        /// The ISO written into the header and used for modelled noise; `nil` for the sample's.
        public var iso: Int?
        /// The exposure the header states, in stops over the sample's, when it should lie about the
        /// pixels (a test of the refusal); `nil` for the truth, `stops`.
        public var headerStops: Double?

        public init(stops: Double, shift: SIMD2<Int> = .zero, secondsAfterFirst: Double = 0, iso: Int? = nil,
                    headerStops: Double? = nil) {
            self.stops = stops
            self.shift = shift
            self.secondsAfterFirst = secondsAfterFirst
            self.iso = iso
            self.headerStops = headerStops
        }
    }

    public enum Noise: Sendable, Equatable {
        /// The sample's own noise, scaled with its signal.
        case scaled
        /// The sample as the scene, with the shot and read noise of each member's exposure from a
        /// generator seeded by `seed`, the member's place in the bracket and the row.
        case modelled(seed: UInt64)
    }

    public enum Failure: Error, CustomStringConvertible {
        case noMembers
        /// The sample is not an uncompressed raw of a body with a noise model.
        case unsupportedSample(String)
        /// A field the rewrite needs is missing or has a form it does not write.
        case header(String)
        case numberOutOfRange(Int)

        public var description: String {
            switch self {
            case .noMembers: return "A bracket needs at least one member."
            case .unsupportedSample(let why): return "The sample cannot make a bracket: \(why)."
            case .header(let why): return "The sample's header cannot be rewritten: \(why)."
            case .numberOutOfRange(let number): return "DSC\(number) is not a camera file number."
            }
        }
    }

    /// The camera's name for file number `number`: `DSC04101.ARW`.
    public static func fileName(number: Int) -> String { String(format: "DSC%05d.ARW", number) }

    /// A bracket of `count` members spread evenly from `-span` to `+span` stops about the sample,
    /// `secondsApart` apart in that order, unshifted.
    public static func evenly(count: Int, span: Double, secondsApart: Double = 0.2) -> [Member] {
        guard count > 1 else { return [Member(stops: 0)] }
        return (0..<count).map { i in
            Member(stops: -span + 2 * span * Double(i) / Double(count - 1), secondsAfterFirst: Double(i) * secondsApart)
        }
    }

    /// Writes one ARW for each of `members`, in order, into `folder` as `DSC0xxxx.ARW` numbered from
    /// `firstNumber`, replacing files of those names. Returns their URLs.
    public static func write(from sample: URL, into folder: URL, members: [Member], noise: Noise,
                             firstNumber: Int) throws -> [URL] {
        guard !members.isEmpty else { throw Failure.noMembers }
        guard firstNumber >= 0, firstNumber + members.count - 1 <= 99_999 else { throw Failure.numberOutOfRange(firstNumber) }
        let raw: SonyUncompressedRaw
        do { raw = try SonyUncompressedRaw.read(from: sample) } catch {
            throw Failure.unsupportedSample("\(error)")
        }
        let info = try ARWFrameInfo.read(from: sample)
        guard let body = BodyProfile.named(info.model), let model = body.noise else {
            throw Failure.unsupportedSample("no noise model for \(info.model.isEmpty ? "an unnamed body" : info.model)")
        }
        let original = try Data(contentsOf: sample)
        let header = try Header(original)
        var mosaic = [UInt16](repeating: 0, count: raw.width * raw.height)
        try original.withUnsafeBytes { bytes in
            try mosaic.withUnsafeMutableBytes { try raw.unpack(bytes, into: $0.baseAddress!) }
        }
        let previews = header.previews.map { range in original.subdata(in: range.offset..<(range.offset + range.length)) }
        // The bracket is centred on its middle member, the lower of two: the meter's exposure.
        let centre = members.map(\.stops).sorted()[(members.count - 1) / 2]
        let sampleISO = info.iso ?? 100

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var urls: [URL] = []
        for (index, member) in members.enumerated() {
            var data = original
            let iso = member.iso ?? sampleISO
            let samples = expose(mosaic, raw: raw, member: member, noise: noise, index: index,
                                 sensor: model.sensorNoise(iso: Double(iso)))
            try data.withUnsafeMutableBytes { bytes in
                var at = 0
                try samples.withUnsafeBytes { source in
                    for (offset, count) in zip(raw.stripOffsets, raw.stripByteCounts) {
                        guard offset + count <= bytes.count else { throw Failure.header("a strip past the end of the file") }
                        bytes.baseAddress!.advanced(by: offset).copyMemory(from: source.baseAddress!.advanced(by: at), byteCount: count)
                        at += count
                    }
                }
            }
            let stated = (member.headerStops ?? member.stops)
            try header.rewrite(&data, exposureStops: stated, biasStops: member.stops - centre, iso: member.iso,
                               secondsAfter: member.secondsAfterFirst)
            for (range, jpeg) in zip(header.previews, previews) {
                if let gained = regained(jpeg, stops: member.stops, fitting: range.length) {
                    data.replaceSubrange(range.offset..<(range.offset + range.length),
                                         with: gained + Data(count: range.length - gained.count))
                    header.setLength(&data, of: range, to: gained.count)
                }
            }
            let url = folder.appendingPathComponent(fileName(number: firstNumber + index))
            try data.write(to: url, options: .atomic)
            urls.append(url)
        }
        return urls
    }

    // MARK: The mosaic

    /// The member's mosaic from the sample's: shifted, scaled about black and clipped at white, with
    /// the noise asked for. Rows run in parallel, each from its own generator, so the bytes are the same
    /// every run.
    static func expose(_ mosaic: [UInt16], raw: SonyUncompressedRaw, member: Member, noise: Noise, index: Int,
                       sensor: SensorNoise) -> [UInt16] {
        let width = raw.width, height = raw.height
        let gain = exp2(member.stops)
        let white = Double(raw.whiteLevel)
        let black = raw.blackLevels.map(Double.init)
        let dx = 2 * member.shift.x, dy = 2 * member.shift.y
        var out = [UInt16](repeating: 0, count: mosaic.count)
        mosaic.withUnsafeBufferPointer { source in
            out.withUnsafeMutableBufferPointer { target in
                let rows = Rows(source: source.baseAddress!, target: target.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: height) { y in
                    let source = rows.source, target = rows.target
                    // A sample past the edge takes the nearest one of its own colour.
                    var sy = y - dy
                    if sy < 0 { sy = y & 1 } else if sy >= height { sy = height - 2 + (y & 1) }
                    var random: SplitMix?
                    if case .modelled(let seed) = noise { random = SplitMix(seed: seed, member: index, row: y) }
                    var spare: Double?
                    for x in 0..<width {
                        var sx = x - dx
                        if sx < 0 { sx = x & 1 } else if sx >= width { sx = width - 2 + (x & 1) }
                        let b = black[(y & 1) * 2 + (x & 1)]
                        let v = Double(source[sy * width + sx]) - b
                        var level: Double
                        if random == nil {
                            level = v * gain
                        } else {
                            let signal = max(v, 0) * gain
                            let deviation: Double
                            if let s = spare { deviation = s; spare = nil } else {
                                let pair = random!.gaussianPair()
                                deviation = pair.0
                                spare = pair.1
                            }
                            level = signal + deviation * sensor.variance(at: signal).squareRoot()
                        }
                        target[y * width + x] = UInt16(min(max((b + level).rounded(), 0), white))
                    }
                }
            }
        }
        return out
    }

    /// The mosaic's rows, shared by the threads that each write their own.
    private struct Rows: @unchecked Sendable {
        let source: UnsafePointer<UInt16>
        let target: UnsafeMutablePointer<UInt16>
    }

    /// SplitMix64, seeded by the bracket's seed, the member and the row, with Box-Muller pairs.
    struct SplitMix {
        var state: UInt64

        init(seed: UInt64, member: Int, row: Int) {
            state = seed &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(member &+ 1) &* 0xBF58_476D_1CE4_E5B9 ^ UInt64(row &+ 1) &* 0x94D0_49BB_1331_11EB
        }

        mutating func next() -> UInt64 {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        /// In (0, 1).
        mutating func uniform() -> Double { (Double(next() >> 11) + 0.5) / 9_007_199_254_740_992 }

        mutating func gaussianPair() -> (Double, Double) {
            let r = (-2 * log(uniform())).squareRoot(), a = 2 * Double.pi * uniform()
            return (r * cos(a), r * sin(a))
        }
    }

    // MARK: The embedded pictures

    /// `jpeg` with `2^stops` applied in linear light, encoded again in at most `length` bytes, or `nil`
    /// where it cannot be read or will not fit. Qualities from 0.85 down to 0.35 are tried; 0.85 is
    /// about what a camera's fine JPEG holds, and the floor is where blocks start to show in a sheet's cell.
    static func regained(_ jpeg: Data, stops: Double, fitting length: Int) -> Data? {
        guard stops != 0 else { return nil }
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let pixels = context.data else { return nil }
        let gain = exp2(stops)
        let table: [UInt8] = (0..<256).map { code in
            let v = Double(code) / 255
            let linear = v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            let out = min(1, linear * gain)
            let encoded = out <= 0.0031308 ? out * 12.92 : 1.055 * pow(out, 1 / 2.4) - 0.055
            return UInt8((encoded * 255).rounded())
        }
        let bytes = pixels.assumingMemoryBound(to: UInt8.self)
        let rowBytes = context.bytesPerRow
        for y in 0..<image.height {
            let row = bytes + y * rowBytes
            for x in 0..<image.width {
                row[4 * x] = table[Int(row[4 * x])]
                row[4 * x + 1] = table[Int(row[4 * x + 1])]
                row[4 * x + 2] = table[Int(row[4 * x + 2])]
            }
        }
        guard let gained = context.makeImage() else { return nil }
        for quality in stride(from: 0.85, through: 0.35, by: -0.1) {
            let out = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, gained, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            if out.length <= length { return out as Data }
        }
        return nil
    }

    // MARK: The header

    /// Where the fields the rewrite changes lie in the sample, found once and written into each member.
    struct Header {
        struct Field {
            var type: Int
            var count: Int
            /// The value's first byte: inside the entry when it fits in four bytes, else where it points.
            var position: Int
            /// The entry's own first byte.
            var entry: Int
        }

        var dates: [Field] = []
        var subseconds: [Field] = []
        var exposureTime: Field
        var exposureBias: Field?
        var shutterSpeed: Field?
        var isoRatings: Field?
        var isoIndex: Field?
        /// The JPEGs' bytes, and the length fields that hold their sizes.
        var previews: [(offset: Int, length: Int)] = []
        var previewLengths: [Int] = []
        let captureDate: Date
        let subsecondDigits: Int

        init(_ data: Data) throws {
            func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
            func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
            guard data.count > 8, data[0] == 0x49, data[1] == 0x49 else { throw Failure.header("not a little-endian TIFF") }
            func entries(_ offset: Int) throws -> [Int: Field] {
                guard offset > 0, offset + 2 <= data.count else { throw Failure.header("an IFD past the end") }
                var out: [Int: Field] = [:]
                for i in 0..<u16(offset) {
                    let e = offset + 2 + 12 * i
                    guard e + 12 <= data.count else { throw Failure.header("an entry past the end") }
                    let type = u16(e + 2), count = u32(e + 4)
                    let size = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 9: 4, 10: 8][type, default: 1] * count
                    let position = size <= 4 ? e + 8 : u32(e + 8)
                    guard position + size <= data.count else { throw Failure.header("a value past the end") }
                    out[u16(e)] = Field(type: type, count: count, position: position, entry: e)
                }
                return out
            }
            func next(_ offset: Int) -> Int { u32(offset + 2 + 12 * u16(offset)) }
            func value(_ field: Field) -> Int { field.type == 3 ? u16(field.position) : u32(field.position) }
            func text(_ field: Field) -> String {
                String(decoding: data[field.position..<(field.position + field.count)].prefix { $0 != 0 }, as: UTF8.self)
            }

            var ifds: [[Int: Field]] = []
            var offset = u32(4)
            while offset != 0, ifds.count < 8 {
                ifds.append(try entries(offset))
                offset = next(offset)
            }
            guard let ifd0 = ifds.first, let exifPointer = ifd0[0x8769] else { throw Failure.header("no Exif IFD") }
            let exif = try entries(value(exifPointer))
            for ifd in ifds {
                if let date = ifd[0x0132], date.type == 2, date.count == 20 { dates.append(date) }
                if let start = ifd[0x0201], let length = ifd[0x0202], length.type == 4 {
                    previews.append((value(start), value(length)))
                    previewLengths.append(length.position)
                }
            }
            for tag in [0x9003, 0x9004] {
                if let date = exif[tag], date.type == 2, date.count == 20 { dates.append(date) }
            }
            for tag in [0x9290, 0x9291, 0x9292] {
                if let field = exif[tag], field.type == 2, field.count >= 2 { subseconds.append(field) }
            }
            guard let time = exif[0x829A], time.type == 5, time.count == 1 else { throw Failure.header("no ExposureTime") }
            exposureTime = time
            exposureBias = exif[0x9204].flatMap { $0.type == 10 && $0.count == 1 ? $0 : nil }
            shutterSpeed = exif[0x9201].flatMap { $0.type == 10 && $0.count == 1 ? $0 : nil }
            isoRatings = exif[0x8827].flatMap { $0.type == 3 && $0.count >= 1 ? $0 : nil }
            isoIndex = exif[0x8832].flatMap { $0.type == 4 && $0.count == 1 ? $0 : nil }
            guard let original = exif[0x9003], original.type == 2 else { throw Failure.header("no DateTimeOriginal") }
            let subsecond = exif[0x9291].map(text)
            guard let date = ARWFrameInfo.captureDate(text(original), subseconds: nil) else {
                throw Failure.header("DateTimeOriginal does not read as a date")
            }
            let digits = subsecond.flatMap { $0.allSatisfy(\.isNumber) && !$0.isEmpty ? $0 : nil }
            subsecondDigits = subseconds.map { $0.count - 1 }.min() ?? 0
            captureDate = date.addingTimeInterval(digits.flatMap { Double("0." + $0) } ?? 0)
            // The exposure time is read back here so a member's is the sample's times its gain.
            let numerator = u32(time.position), denominator = u32(time.position + 4)
            guard numerator > 0, denominator > 0 else { throw Failure.header("an ExposureTime of \(numerator)/\(denominator)") }
            sampleTime = (numerator, denominator)
            if let bias = exposureBias {
                let n = Int32(bitPattern: UInt32(u32(bias.position))), d = Int32(bitPattern: UInt32(u32(bias.position + 4)))
                sampleBias = (Int(n), Int(d))
            } else {
                sampleBias = (0, 10)
            }
        }

        let sampleTime: (numerator: Int, denominator: Int)
        let sampleBias: (numerator: Int, denominator: Int)

        /// Writes the member's exposure, compensation, ISO and time into `data`, a copy of the sample.
        func rewrite(_ data: inout Data, exposureStops: Double, biasStops: Double, iso: Int?, secondsAfter: Double) throws {
            func put32(_ value: UInt32, at offset: Int) {
                withUnsafeBytes(of: value.littleEndian) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
            }
            func put16(_ value: UInt16, at offset: Int) {
                withUnsafeBytes(of: value.littleEndian) { data.replaceSubrange(offset..<(offset + 2), with: $0) }
            }
            func putText(_ text: String, into field: Field) {
                var bytes = Array(text.utf8.prefix(field.count - 1))
                bytes += [UInt8](repeating: 0, count: field.count - bytes.count)
                data.replaceSubrange(field.position..<(field.position + field.count), with: bytes)
            }

            let time = Self.exposureTime(sampleTime, stops: exposureStops)
            put32(UInt32(time.numerator), at: exposureTime.position)
            put32(UInt32(time.denominator), at: exposureTime.position + 4)
            if let shutterSpeed {
                // The APEX shutter speed, -log2 of the time, in hundredths as cameras write it.
                let tv = -log2(Double(time.numerator) / Double(time.denominator))
                put32(UInt32(bitPattern: Int32((tv * 100).rounded())), at: shutterSpeed.position)
                put32(100, at: shutterSpeed.position + 4)
            }
            if let exposureBias {
                let bias = Self.compensation(sampleBias, plus: biasStops)
                put32(UInt32(bitPattern: Int32(bias.numerator)), at: exposureBias.position)
                put32(UInt32(bitPattern: Int32(bias.denominator)), at: exposureBias.position + 4)
            }
            if let iso {
                if let isoRatings { put16(UInt16(min(iso, 65535)), at: isoRatings.position) }
                if let isoIndex { put32(UInt32(iso), at: isoIndex.position) }
            }
            let stamp = Self.stamp(captureDate.addingTimeInterval(secondsAfter), digits: subsecondDigits)
            for field in dates { putText(stamp.date, into: field) }
            for field in subseconds { putText(stamp.subseconds, into: field) }
        }

        /// Points the length field of the picture at `range` to `length`.
        func setLength(_ data: inout Data, of range: (offset: Int, length: Int), to length: Int) {
            guard let index = previews.firstIndex(where: { $0.offset == range.offset && $0.length == range.length }) else { return }
            withUnsafeBytes(of: UInt32(length).littleEndian) {
                data.replaceSubrange(previewLengths[index]..<(previewLengths[index] + 4), with: $0)
            }
        }

        /// The sample's time `2^stops` as a rational: exact for whole stops, else the nearest fraction
        /// with a denominator up to a million.
        static func exposureTime(_ time: (numerator: Int, denominator: Int), stops: Double) -> (numerator: Int, denominator: Int) {
            func reduced(_ n: Int, _ d: Int) -> (Int, Int) {
                var a = n, b = d
                while b != 0 { (a, b) = (b, a % b) }
                return (n / max(a, 1), d / max(a, 1))
            }
            if stops == stops.rounded(), abs(stops) <= 16 {
                let k = Int(stops)
                let (n, d) = k >= 0 ? (time.numerator << k, time.denominator) : (time.numerator, time.denominator << -k)
                if n <= Int(UInt32.max), d <= Int(UInt32.max) { return reduced(n, d) }
            }
            let value = Double(time.numerator) / Double(time.denominator) * exp2(stops)
            return nearestFraction(value, maxDenominator: 1_000_000)
        }

        /// The best rational approximation with a denominator up to `maxDenominator`, by continued fractions.
        static func nearestFraction(_ value: Double, maxDenominator: Int) -> (numerator: Int, denominator: Int) {
            var (h0, h1, k0, k1) = (0, 1, 1, 0)
            var x = value
            for _ in 0..<40 {
                let a = Int(x.rounded(.down))
                let (h2, k2) = (a * h1 + h0, a * k1 + k0)
                guard k2 <= maxDenominator, h2 <= Int(UInt32.max) else { break }
                (h0, h1, k0, k1) = (h1, h2, k1, k2)
                let fraction = x - Double(a)
                guard fraction > 1e-12 else { break }
                x = 1 / fraction
            }
            return (max(h1, 1), max(k1, 1))
        }

        /// The sample's compensation plus `stops`, on the sample's denominator when that holds it
        /// exactly, else on thirtieths, which hold thirds, halves and tenths, else on thousandths.
        static func compensation(_ bias: (numerator: Int, denominator: Int), plus stops: Double) -> (numerator: Int, denominator: Int) {
            let value = Double(bias.numerator) / Double(max(bias.denominator, 1)) + stops
            for denominator in [max(bias.denominator, 1), 30, 1000] {
                let numerator = value * Double(denominator)
                if abs(numerator - numerator.rounded()) < 1e-6 || denominator == 1000 {
                    return (Int(numerator.rounded()), denominator)
                }
            }
            return (Int((value * 1000).rounded()), 1000)
        }

        /// `date` as Exif writes it, read as UTC as `ARWFrameInfo` reads it, and its fraction of a second
        /// in `digits` digits.
        static func stamp(_ date: Date, digits: Int) -> (date: String, subseconds: String) {
            let scale = pow(10, Double(digits))
            let units = (date.timeIntervalSinceReferenceDate * scale).rounded()
            let whole = Date(timeIntervalSinceReferenceDate: (units / scale).rounded(.down))
            let fraction = Int(units - (units / scale).rounded(.down) * scale)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: whole)
            let text = String(format: "%04d:%02d:%02d %02d:%02d:%02d", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
            return (text, digits > 0 ? String(format: "%0\(digits)d", fraction) : "")
        }
    }
}
