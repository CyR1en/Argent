import ArgentRoll
import SwiftUI

/// The command bar's roll center. The parent supplies the glass and the stock/settings actions.
struct RollDock: View {
    var body: some View {
        ViewThatFits(in: .horizontal) {
            RollDockLine(compact: false)
            RollDockLine(compact: true)
            RollDockLine(compact: true, showsGrain: false)
            RollDockLine(compact: true, showsGrain: false, showsBalance: false)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 40)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Whole roll")
    }
}

private struct RollDockLine: View {
    let compact: Bool
    var showsGrain = true
    var showsBalance = true
    @Environment(RollModel.self) private var model

    var body: some View {
        HStack(spacing: compact ? 2 : 4) {
            RollDockField(title: "Rated at", value: ratedAtFace, selection: ratedAt, compact: compact,
                          spokenValue: ratedAtDescription) {
                ForEach(RollControls.RatedAt.allCases, id: \.self) { position in
                    Text(verbatim: RollControlsView.ratedAtItem(position, boxSpeed: boxSpeed)).tag(position)
                }
            }
            .disabled(model.roll == nil)
            .help("The roll's Rated at: \(ratedAtDescription). Every frame without its own develops at it.")

            if showsBalance, !model.rollUsesOnlyMonochrome {
                RollDockField(title: "Lab balance", value: model.controls.labBalance.title,
                              selection: labBalance, compact: compact) {
                    ForEach(RollControls.LabBalance.allCases, id: \.self) { balance in
                        Text(balance.title).tag(balance)
                    }
                }
                .disabled(model.roll == nil)
                .help("The roll's Lab balance. Every frame without its own prints with it.")
            }

            if showsGrain {
                RollDockField(title: "Grain", value: model.output.grain.title, selection: grain, compact: compact) {
                    ForEach(OutputSettings.Grain.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .help("Grain for every frame without its own setting.")
            }
        }
    }

    private var boxSpeed: Float { model.currentStock?.boxSpeed ?? 0 }
    private var ratedAtFace: String { RollControlsView.ratedAtFace(model.controls.ratedAt, boxSpeed: boxSpeed) }
    private var ratedAtDescription: String { RollControlsView.ratedAtItem(model.controls.ratedAt, boxSpeed: boxSpeed) }
    private var ratedAt: Binding<RollControls.RatedAt> {
        Binding(get: { model.controls.ratedAt }, set: { model.setRollRatedAt($0) })
    }
    private var labBalance: Binding<RollControls.LabBalance> {
        Binding(get: { model.controls.labBalance }, set: { model.setRollLabBalance($0) })
    }
    private var grain: Binding<OutputSettings.Grain> {
        Binding(get: { model.output.grain }, set: { model.output.grain = $0 })
    }
}

/// A two-line face backed by a native picker menu, including its checked value and keyboard access.
private struct RollDockField<Value: Hashable, Items: View>: View {
    let title: String
    let value: String
    let selection: Binding<Value>
    let compact: Bool
    var spokenValue: String? = nil
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu {
            Picker(title, selection: selection, content: items)
                .pickerStyle(.inline)
                .labelsHidden()
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title)
                    .font(Graphite.Typeface.caption.weight(.medium))
                    .foregroundStyle(Graphite.secondaryText)
                HStack(spacing: 5) {
                    Text(verbatim: value)
                        .font(Graphite.Typeface.chipTitle)
                        .monospacedDigit()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Graphite.secondaryText)
                }
                .foregroundStyle(Graphite.text)
            }
            .lineLimit(1)
            .padding(.horizontal, compact ? 5 : 10)
            .frame(minWidth: compact ? nil : 80, minHeight: 40, alignment: .leading)
            .contentShape(Rectangle())
        }
        .graphiteMenu()
        .joinsHoverGlide(radius: Graphite.Metric.controlRadius)
        .accessibilityRepresentation {
            Picker(title, selection: selection, content: items)
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityLabel(title)
                .accessibilityValue((spokenValue ?? value) + ", whole roll")
        }
    }
}
