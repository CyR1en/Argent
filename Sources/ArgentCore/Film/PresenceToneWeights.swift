import Foundation

struct PresenceToneWeights: Sendable, Equatable {
    enum Table: Int, CaseIterable {
        case clarityPositive, clarityNegative, texturePositive, textureNegative

        func side(of constants: PresenceConstants) -> PresenceConstants.DetailSide {
            switch self {
            case .clarityPositive: constants.clarity.positive
            case .clarityNegative: constants.clarity.negative
            case .texturePositive: constants.texture.positive
            case .textureNegative: constants.texture.negative
            }
        }
    }

    static let samplesPerTable = ManualToneTables.sampleCount

    let start: Float
    let step: Float
    let samples: [Float]

    init(start: Float, step: Float, tables: [Table: [Float]]) {
        precondition(Table.allCases.allSatisfy { tables[$0]?.count == Self.samplesPerTable }, "four tables of samplesPerTable samples")
        self.start = start
        self.step = step
        samples = Table.allCases.flatMap { tables[$0] ?? [] }
    }

    init(constants: PresenceConstants, referenceStops: Float, stock: Stock, settings: DevelopSettings) throws {
        let transfer = ManualToneTables.Transfer(referenceStops: referenceStops, stock: stock, settings: settings)
        let tables = Table.allCases.map { table in
            let weight = table.side(of: constants).weight
            return (table, transfer.lightness.map { weight.at(lightness: $0) })
        }
        self.init(start: transfer.start, step: transfer.step, tables: Dictionary(uniqueKeysWithValues: tables))
    }

    func offset(of table: Table) -> Int { table.rawValue * Self.samplesPerTable }

    func value(_ table: Table, at x: Float) -> Float {
        let slice = samples[offset(of: table)..<offset(of: table) + Self.samplesPerTable]
        let last = Float(Self.samplesPerTable - 1)
        let scaled = (x - start) * (1 / step)
        let position = scaled.isNaN ? 0 : min(max(scaled, 0), last)
        let low = min(Int(position), Self.samplesPerTable - 2)
        let a = slice[slice.startIndex + low], b = slice[slice.startIndex + low + 1]
        return a + (b - a) * (position - Float(low))
    }
}
