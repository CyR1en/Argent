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
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        GlassEffectContainer(spacing: Graphite.Metric.s) {
            ViewThatFits(in: .horizontal) {
                strip(compact: false)
                strip(compact: true)
            }
        }
    }

    private func strip(compact: Bool) -> some View {
        TitleStripLayout {
            Wordmark()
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

    private var tabs: some View {
        let name = model.openLibraryRoll?.displayName ?? model.roll?.name
        let status = RailTooltip.content(for: .develop, model: model).status
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius + 2, style: .continuous)
        return HStack(spacing: 2) {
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
        .padding(2)
        .hoverGlide(axis: .horizontal, ink: 0.08, depth: 0.94)
        .environment(\.isOnGlass, true)
        .background {
            if reduceTransparency {
                shape.fill(Graphite.floatingOpaque)
            }
        }
        .overlay {
            if contrast == .increased {
                shape.strokeBorder(Graphite.strongBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .glassEffect(reduceTransparency ? .identity : .regular, in: shape)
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
    @Environment(\.hoverGlide) private var hoverGlide
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Graphite.Metric.segmentRadius, style: .continuous)
        let highlighted = isCurrent || (hovered && isEnabled)
        let ink = highlighted || contrast == .increased ? Graphite.text : Graphite.secondaryText
        let glides = !isCurrent && hoverGlide != nil
        Button(action: action) {
            HStack(spacing: 6) {
                Group {
                    if progress != nil || wantsAttention {
                        RailGlyph(symbol: symbol, size: 22, iconSize: 13.5, isActive: highlighted,
                                  progress: progress, wantsAttention: wantsAttention)
                    } else {
                        Image(systemName: symbol)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(isCurrent ? RollsStyle.accent : ink)
                            .frame(width: 16)
                    }
                }
                .accessibilityHidden(true)
                Text(verbatim: title)
                    .font(DisplayFace.font(size: 13, face: "Medium"))
                    .foregroundStyle(ink)
                    .lineLimit(1)
            }
            .padding(.horizontal, 13)
            .frame(height: Graphite.Metric.controlHeight)
            .background {
                if isCurrent {
                    shape.fill(Graphite.segmentThumb)
                        .overlay {
                            if contrast == .increased {
                                shape.strokeBorder(Graphite.strongBorder, lineWidth: 1)
                            }
                        }
                        .shadow(color: Color.black.opacity(0.22), radius: 1.5, y: 0.5)
                } else if hovered && isEnabled && !glides {
                    shape.fill(Graphite.hoverFill)
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.42)
        .onHover { hovered = $0 }
        .joinsHoverGlide(radius: Graphite.Metric.segmentRadius, isJoined: !isCurrent)
        .animation(reduceMotion ? nil : Graphite.Motion.quick, value: hovered)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}
