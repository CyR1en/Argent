import ArgentRoll
import SwiftUI

struct CardOfferNotice: View {
    let card: Card
    @Environment(RollModel.self) private var model

    var body: some View {
        Notice(symbol: "sdcard", text: RollModel.offerText(card), truncation: .middle) {
            Button("Not now") { model.dismissCard(card) }
                .buttonStyle(.graphite(.quiet, size: .small))
                .help("Hide this until the card is inserted again")
            Button("Import") { model.startImport(card) }
                .buttonStyle(.graphite(.secondary, size: .small))
                .disabled(!model.canImport(card))
                .help(model.importHelp(card))
            Button("Open") { model.openCard(card) }
                .buttonStyle(.graphite(.secondary, size: .small))
                .disabled(!model.canOpenOfferedCard)
                .help(model.isDeveloping ? "Open the card when the develop is done" : "Open the card as a roll. Shift-Command-O.")
        }
    }
}

struct MessageNotice: View {
    let message: String
    @Environment(RollModel.self) private var model

    var body: some View {
        Notice(symbol: "info.circle", text: message) {
            CloseButton(help: "Hide this message") { model.message = nil }
        }
    }
}
