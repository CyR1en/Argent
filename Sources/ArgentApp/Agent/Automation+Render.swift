#if DEBUG
import ArgentCore
import ArgentRoll

extension AgentAutomation {
    static func handle(_ command: Render, _ argument: String, model: RollModel, service: AgentService, reply: @escaping Reply) {
        let words = argument.split(separator: " ").map(String.init)
        let space = words.last.flatMap(OutputSpace.init(rawValue:))
        let picture = space == nil ? words[...] : words.dropLast()
        guard let last = picture.last, let pixels = Int(last),
              (1...OffWindowPreviews.maximumLongSide).contains(pixels), picture.count >= 2 else {
            reply("render", "usage: agent render NAME PIXELS [sRGB|displayP3|adobeRGB]")
            return
        }
        let name = picture.dropLast().joined(separator: " ")
        let matches = model.roll?.frames.filter { $0.name == name } ?? []
        guard let films = model.films, matches.count == 1, let frame = matches.first else {
            reply("render", "refused frame unavailable or ambiguous")
            return
        }
        let stock = model.stockIndex(for: frame)
        let request = OffWindowPreviews.Request(frame: frame, picture: .film(stock: stock, settings: model.settings(for: frame, stock: stock)),
                                                space: space ?? model.output.space, pixels: pixels)
        Task {
            do {
                let preview = try await films.offWindowPreview(request)
                reply("render", preview.work.isEmpty ? "cached" : "rendered")
            } catch let error as OffWindowPreviews.Failure {
                switch error {
                case .developing: reply("render", "refused developing")
                case .busy: reply("render", "refused busy")
                case .sourceChanged: reply("render", "refused source changed")
                case .sourceUnavailable: reply("render", "refused source unavailable")
                case .invalidRequest, .unavailable: reply("render", "refused preview unavailable")
                }
            } catch {
                reply("render", "refused cancelled")
            }
        }
    }
}
#endif
