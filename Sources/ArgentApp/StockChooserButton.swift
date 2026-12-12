import ArgentCore
import SwiftUI

/// Opens the film samples on the dock. The cartridge and name follow the roll's stock, or in the frame
/// view the open frame's, marked when it is the frame's own.
struct StockChooserButton: View {
    let isExpanded: Bool
    let action: () -> Void
    @Environment(RollModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let frame = model.shownFrame
        let isOwn = frame.map(model.hasOwnStock) ?? false
        let name = model.shownStockName ?? "No stock"
        let help = Self.help(stockCount: model.builtInStockIndices.count, isFrame: frame != nil, isOwn: isOwn, roll: model.stockName)
        Button(action: action) {
            HStack(spacing: 9) {
                FilmCanister(stockID: model.shownStock?.id, canisterColor: model.shownStock?.canisterColor,
                             scale: 1.55, boxSpeed: model.shownStock?.boxSpeed)
                stockLabel(scope: ControlsScope(frame: frame).title, name: name, isOwn: isOwn)
                Image(systemName: "chevron.up")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(isExpanded ? 180 : 0))
                    .foregroundStyle(isExpanded ? Graphite.dockAccent : Graphite.secondaryText)
            }
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.graphite(.quiet, size: .small, isOn: isExpanded))
        .disabled(model.stockNames.isEmpty)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: isExpanded)
        .help("\(name) · \(help)")
        .accessibilityLabel(frame == nil ? "Choose film stock" : "Choose film stock for this frame")
        .accessibilityValue((model.shownStockName ?? "None") + RollControlsView.ownership(ControlsScope(frame: frame), isOwn: isOwn)
                            + (isExpanded ? ", expanded" : ", collapsed"))
        .accessibilityHint(isExpanded ? "Close the stock chooser."
                           : frame == nil ? "Choose a stock for the whole roll." : "Choose a stock for this frame only.")
    }

    private func stockLabel(scope: String, name: String, isOwn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                Text(verbatim: scope)
                    .font(Graphite.Typeface.caption.weight(.medium))
                    .foregroundStyle(isExpanded ? Graphite.dockAccent : Graphite.secondaryText)
                if isOwn {
                    Circle().fill(Graphite.dockAccent).frame(width: 5, height: 5).accessibilityHidden(true)
                }
            }
            Text(verbatim: name)
                .font(DisplayFace.font(size: 14, face: "SemiBold"))
                .foregroundStyle(Graphite.text)
                .contentTransition(.opacity)
        }
        .lineLimit(1)
        // Keep the adjacent controls still when changing stocks.
        .frame(width: 88, alignment: .leading)
    }

    /// The stock's number key, as the Stock menu has it: the first nine stocks, in library order.
    static func key(for index: Int) -> KeyboardShortcut? {
        guard (0..<9).contains(index) else { return nil }
        return KeyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [])
    }

    /// "The film stock for the whole roll: every frame develops through it. Keys 1 to 6." In the frame view,
    /// the open frame's: "This frame's own film stock. The roll's is Portra 400. Keys 1 to 6."
    static func help(stockCount: Int, isFrame: Bool = false, isOwn: Bool = false, roll: String? = nil) -> String {
        let keys = min(stockCount, 9)
        let line = !isFrame ? "The film stock for the whole roll: every frame without its own develops through it."
            : isOwn ? "This frame's own film stock." + (roll.map { " The roll's is \($0)." } ?? "")
            : "This frame's film stock, the same as the roll's. Choosing another gives the frame its own."
        switch keys {
        case 0: return line
        case 1: return line + " Key 1."
        default: return line + " Keys 1 to \(keys)."
        }
    }
}

struct FilmCanister: View {
    let stockID: String?
    var canisterColor: Stock.CanisterColor? = nil
    /// How many times its 13 by 19 points it is drawn: 1 beside a stock's name, more where the canister is the subject.
    var scale: CGFloat = 1
    var boxSpeed: Float?

    private var label: Color {
        if let canisterColor {
            return Color(red: Double(canisterColor.red), green: Double(canisterColor.green), blue: Double(canisterColor.blue))
        }
        return switch stockID {
        case "argent-neutral": Color(white: 0.62)
        case "kodak-portra-160": Color(red: 0.73, green: 0.75, blue: 0.54)
        case "kodak-portra-800": Color(red: 0.80, green: 0.63, blue: 0.52)
        case "kodak-gold-200": Color(red: 0.90, green: 0.70, blue: 0.36)
        case "kodak-ultramax-400": Color(red: 0.53, green: 0.65, blue: 0.73)
        case "kodak-ektar-100": Color(red: 0.74, green: 0.52, blue: 0.52)
        case "fujifilm-superia-400", "fujifilm-pro-400h", "fujifilm-c200": Color(red: 0.51, green: 0.69, blue: 0.55)
        case "kodak-portra-160-natural": Color(red: 0.69, green: 0.65, blue: 0.54)
        case "kodak-colorplus-200": Color(red: 0.89, green: 0.62, blue: 0.31)
        case "kodak-vision3-500t": Color(red: 0.47, green: 0.66, blue: 0.78)
        case "kodak-vision3-500t-cinema": Color(red: 0.44, green: 0.55, blue: 0.70)
        case "cinestill-800t": Color(red: 0.73, green: 0.42, blue: 0.46)
        default: Color(red: 0.85, green: 0.72, blue: 0.48)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 2 * scale, style: .continuous)
        VStack(spacing: 0) {
            Capsule().fill(Color(white: 0.50)).frame(width: 7 * scale, height: 2 * scale)
            VStack(spacing: 0) {
                Color(white: 0.47).frame(height: scale)
                Color(white: 0.14).frame(height: 2 * scale)
                label
                    .overlay(alignment: .topTrailing) {
                        VStack(spacing: scale) {
                            Rectangle()
                            Rectangle()
                        }
                        .foregroundStyle(.black.opacity(0.65))
                        .frame(width: 3 * scale, height: 4 * scale)
                        .padding(scale)
                    }
                    .overlay(alignment: .bottomLeading) {
                        if let boxSpeed, boxSpeed > 0 {
                            Text(verbatim: String(format: "%.0f", boxSpeed))
                                .font(.system(size: 4.1 * scale, weight: .black))
                                .foregroundStyle(.black.opacity(0.9))
                                .minimumScaleFactor(0.6)
                                .lineLimit(1)
                                .padding(.horizontal, 1.5 * scale)
                        }
                    }
                Color(white: 0.14).frame(height: 2 * scale)
                Color(white: 0.46).frame(height: scale)
            }
            .clipShape(shape)
            .overlay {
                LinearGradient(colors: [.black.opacity(0.36), .clear, .white.opacity(0.22), .clear, .black.opacity(0.43)],
                               startPoint: .leading, endPoint: .trailing)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(.black.opacity(0.25), lineWidth: 0.5) }
            }
        }
        .frame(width: 13 * scale, height: 19 * scale)
        .accessibilityHidden(true)
    }
}
