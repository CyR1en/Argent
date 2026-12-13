#if DEBUG
import ArgentCore
import ArgentRoll

extension AgentAutomation {
    static func handle(_ command: Render, _ argument: String, model: RollModel, service: AgentService, reply: @escaping Reply) {
        guard let (name, pixels, space) = renderArguments(argument) else {
            reply("render", "usage: agent render NAME PIXELS [sRGB|displayP3|adobeRGB]")
            return
        }
        let matches = model.roll?.frames.filter { $0.name == name } ?? []
        guard let films = model.films, matches.count == 1, let frame = matches.first else {
            reply("render", "refused frame unavailable or ambiguous")
            return
        }
        let stock = model.stockIndex(for: frame)
        let picture = OffWindowPreviews.Picture.film(stock: stock, settings: model.settings(for: frame, stock: stock),
                                                      stockOverride: model.previewStock(for: frame, stock: stock))
        let request = OffWindowPreviews.Request(frame: frame, picture: picture, space: space ?? model.output.space, pixels: pixels)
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

    private static func renderArguments(_ argument: String) -> (name: Substring, pixels: Int, space: OutputSpace?)? {
        guard let separator = argument.lastIndex(of: " ") else { return nil }
        var name = argument[..<separator]
        var size = argument[argument.index(after: separator)...]
        let space = OutputSpace(rawValue: String(size))
        if space != nil {
            guard let separator = name.lastIndex(of: " ") else { return nil }
            size = name[name.index(after: separator)...]
            name = name[..<separator]
        }
        guard !name.isEmpty, let pixels = Int(size), (1...OffWindowPreviews.maximumLongSide).contains(pixels) else { return nil }
        return (name, pixels, space)
    }
}
#endif
