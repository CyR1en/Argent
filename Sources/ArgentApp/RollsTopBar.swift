import ArgentRoll
import SwiftUI

enum RollsNavigation {
    case top, side
}

struct RollsTopBar: View {
    let browser: RollsBrowser
    let navigation: RollsNavigation
    @Environment(RollModel.self) private var model
    @Environment(AgentState.self) private var agents: AgentState?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ViewThatFits(in: .horizontal) {
            strip(compact: false)
            strip(compact: true)
        }
        .overlay(alignment: .bottom) {
            if navigation == .top {
                (contrast == .increased ? Graphite.strongBorder : Graphite.hairline)
                    .frame(height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private func strip(compact: Bool) -> some View {
        TitleStripLayout(trailing: Graphite.Metric.edge) {
            HStack(spacing: Graphite.Metric.s) {
                mark
                Wordmark().tracking(-0.6)
            }
            .allowsHitTesting(false)
            if navigation == .top {
                tabs
            } else {
                Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            }
            HStack(spacing: Graphite.Metric.s) {
                if AgentTitleButton.isVisible(in: agents) {
                    AgentTitleButton(compact: compact)
                }
                RollsOptionsMenu(browser: browser)
            }
            .fixedSize()
        }
    }

    private var mark: some View {
        HStack(spacing: 0.5) {
            Color(red: 201 / 255, green: 117 / 255, blue: 64 / 255)
            Graphite.text
        }
        .frame(width: 20, height: 20)
        .clipShape(.rect(cornerRadius: 4))
        .overlay {
            HStack(spacing: 0.5) {
                Color(red: 1, green: 202 / 255, blue: 145 / 255)
                Graphite.chrome
            }
            .frame(width: 11.5, height: 11.5)
            .clipShape(Circle())
        }
        .accessibilityHidden(true)
    }

    private var tabs: some View {
        let name = model.openLibraryRoll?.displayName ?? model.roll?.name
        let status = RailTooltip.content(for: .develop, model: model).status
        return HStack(spacing: 3) {
            RollsTab(title: "Library", symbol: "film", isCurrent: true) {
                browser.scrollToTop()
            }
            .help("Scroll to the top of the library")
            RollsTab(title: "Contact sheet", symbol: "square.grid.2x2") {
                model.showRoll()
            }
            .disabled(name == nil)
            .help(name.map { "Contact sheet · \($0)" } ?? "Open a roll first")
            RollsTab(title: "Develop", symbol: "square.and.arrow.up",
                     progress: model.developFraction, wantsAttention: model.developWantsAttention) {
                model.showDevelopPage()
            }
            .disabled(name == nil)
            .help(status ?? name.map { "Develop · \($0) (⌘D)" } ?? "Open a roll first")
            .accessibilityValue(status ?? "")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace")
    }
}

private struct RollsTab: View {
    let title: String
    let symbol: String
    var isCurrent = false
    var progress: Double?
    var wantsAttention = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.actionRadius, style: .continuous)
        let highlighted = isCurrent || (hovered && isEnabled)
        let ink = highlighted || contrast == .increased ? Graphite.text : Graphite.secondaryText
        Button(action: action) {
            HStack(spacing: Graphite.Metric.s) {
                Group {
                    if progress != nil || wantsAttention {
                        RailGlyph(symbol: symbol, size: 28, iconSize: 14, isActive: highlighted,
                                  progress: progress, wantsAttention: wantsAttention)
                    } else {
                        Image(systemName: symbol)
                            .font(.system(size: 14))
                            .foregroundStyle(isCurrent ? RollsStyle.accent : ink)
                    }
                }
                .frame(width: 16)
                .accessibilityHidden(true)
                Text(verbatim: title)
                    .font(DisplayFace.font(size: 13.5, face: "Medium"))
                    .foregroundStyle(ink)
                    .lineLimit(1)
            }
            .padding(.horizontal, 15)
            .frame(height: Graphite.Metric.actionHeight)
            .background {
                if highlighted {
                    shape.fill(Graphite.ink(0.09))
                        .overlay {
                            if isCurrent {
                                shape.strokeBorder(contrast == .increased ? Graphite.strongBorder : Graphite.ink(0.055), lineWidth: 1)
                            }
                        }
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.78)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: hovered)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}
