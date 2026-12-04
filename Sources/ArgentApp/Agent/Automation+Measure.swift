#if DEBUG
import ArgentCore
import ArgentRoll
import CoreGraphics
import Foundation

extension AgentAutomation {
    private enum MeasurePicture: String, Encodable {
        case film, neutral
    }

    private struct MeasureOutput: Encodable {
        let picture: MeasurePicture
        let measurements: FrameMeasurements
        let width: Int
        let height: Int
        let jpeg: String
    }

    static func handle(_: Measure, _ argument: String, model: RollModel,
                       service _: AgentService, reply: @escaping Reply) {
        let usage = "agent measure NAME PIXELS [film|neutral]"
        let parts = argument.split(separator: " ")
        let name = parts.first.map(String.init) ?? ""
        guard (2...3).contains(parts.count), let pixels = Int(parts[1]), (1...1536).contains(pixels),
              name.utf8.count <= 80, !name.contains("/"), name.rangeOfCharacter(from: .controlCharacters) == nil,
              let picture = parts.count == 3 ? MeasurePicture(rawValue: String(parts[2])) : .film else {
            reply("error", usage)
            return
        }
        guard let frame = model.shownFrame, let films = model.films else {
            reply("error", "no frame open")
            return
        }
        guard !model.isDeveloping else {
            reply("error", "developing")
            return
        }
        guard let source = SourceStamp.of(frame.url) else {
            reply("error", "source unavailable")
            return
        }
        let stock = model.stockIndex(for: frame)
        let settings = model.printSettings(for: frame, stock: stock)
        Task {
            let image: CGImage?
            let limits: PrintLimits?
            switch picture {
            case .film:
                image = await films.frameFilm(frame, stock: stock, settings: settings, space: .sRGB, pixels: pixels)
                guard !model.isDeveloping else { reply("error", "developing"); return }
                limits = await films.printLimits(stock: stock, settings: settings, space: .sRGB)
            case .neutral:
                image = await films.frameNeutral(frame, lens: settings.lens, space: .sRGB, pixels: pixels)
                limits = nil
            }
            guard let image else { reply("error", "preview unavailable"); return }
            let preview = await Task.detached(priority: .utility) { () -> (FrameMeasurements, Data)? in
                guard let measurements = FrameMeasurements.measure(image, printLimits: limits),
                      let jpeg = AgentPreviewEncoder.encode(image) else { return nil }
                return (measurements, jpeg)
            }.value
            guard let (measurements, jpeg) = preview else { reply("error", "preview unavailable"); return }
            guard model.films === films, model.shownFrame?.url == frame.url, SourceStamp.of(frame.url) == source else {
                reply("error", "frame changed")
                return
            }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("agent-\(name)-\(UUID().uuidString).jpg")
            let result = MeasureOutput(picture: picture, measurements: measurements, width: image.width,
                                       height: image.height, jpeg: file.path)
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                let json = try encoder.encode(result)
                try jpeg.write(to: file, options: .atomic)
                reply("measure", String(decoding: json, as: UTF8.self))
            } catch {
                reply("error", "preview could not be written")
            }
        }
    }
}
#endif
