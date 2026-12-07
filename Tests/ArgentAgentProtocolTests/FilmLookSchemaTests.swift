@testable import ArgentAgent
import Foundation
import Testing

/// The roll's film look on the wire: what `list_stocks` lists of a stock's process, print media, capture lights, optics
/// and film formats, and the choices `set_roll_look` takes and replies with.
struct FilmLookSchemaTests {
    private let opening = AgentValue.string("11111111-1111-4111-8111-111111111111")
    private let revision = AgentValue.string(String(repeating: "a", count: 64))

    @Test func setRollLookTakesTheFilmLook() {
        let schema = AgentCatalogue.setRollLook.inputSchema.json(at: .two)
        let base: AgentObject = ["opening_id": opening, "revision": revision]
        let valid: [AgentObject] = [
            ["process_id": .string("push1")], ["process_id": .null],
            ["print_medium_id": .string("vision-2383")], ["print_medium_id": .null],
            ["film_format": .string("35mm")], ["film_format": .string("120")],
            ["capture_illuminant_id": .string("tungsten-3200")], ["capture_illuminant_id": .null],
            ["spatial_optics": .bool(true)], ["spatial_optics": .bool(false)],
            ["paper_grade": .integer(-1)], ["paper_grade": .integer(5)],
            ["process_id": .string("push1"), "print_medium_id": .null, "film_format": .string("120"),
             "capture_illuminant_id": .string("tungsten-3200"), "spatial_optics": .bool(true),
             "stock": .object(["id": .string("fixture-colour"), "revision": revision])],
        ]
        for fields in valid {
            #expect(MCPValidation.validate(.object(base.merging(fields) { $1 }), against: schema) == nil, "\(fields)")
        }
        let invalid: [AgentObject] = [
            ["process_id": .integer(1)], ["print_medium_id": .bool(true)], ["film_format": .string("70mm")],
            ["film_format": .null], ["capture_illuminant_id": .array([])], ["spatial_optics": .string("on")],
            ["spatial_optics": .null], ["optics": .bool(true)],
        ]
        for fields in invalid {
            #expect(MCPValidation.validate(.object(base.merging(fields) { $1 }), against: schema)?.code == .invalidArguments,
                    "\(fields)")
        }
        for grade in [-2, 6] {
            let args: AgentObject = base.merging(["paper_grade": .integer(Int64(grade))]) { $1 }
            #expect(MCPValidation.validate(.object(args), against: schema)?.code == .outOfRange, "grade \(grade)")
        }
    }

    @Test func setRollLookRepliesWithTheFilmLook() throws {
        let schema = AgentCatalogue.setRollLook.outputSchema.json(at: .two)
        let example = try #require(AgentCatalogue.setRollLook.example?.result)
        #expect(MCPValidation.validatesToolOutput(example, against: schema))
        guard case .object(var look)? = example["look"] else { Issue.record("The example has no look"); return }
        var reply = example
        look["process_id"] = .string("push1")
        look["print_medium_id"] = .string("vision-2383")
        look["film_format"] = .string("120")
        look["capture_illuminant_id"] = .string("tungsten-3200")
        look["spatial_optics"] = .bool(true)
        reply["look"] = .object(look)
        #expect(MCPValidation.validatesToolOutput(reply, against: schema))
        // Every reply says the whole film look, the stock's own included.
        for key in ["process_id", "print_medium_id", "film_format", "capture_illuminant_id", "spatial_optics"] {
            var partial = look
            partial[key] = nil
            reply["look"] = .object(partial)
            #expect(!MCPValidation.validatesToolOutput(reply, against: schema), "\(key)")
        }
        look["film_format"] = .string("70mm")
        reply["look"] = .object(look)
        #expect(!MCPValidation.validatesToolOutput(reply, against: schema))
    }

    @Test func listStocksListsAFilmLookOnlyWhereAStockHasOne() throws {
        let schema = AgentCatalogue.listStocks.outputSchema.json(at: .two)
        let example = try #require(AgentCatalogue.listStocks.example?.result)
        #expect(MCPValidation.validatesToolOutput(example, against: schema))
        guard case .array(let rows)? = example["stocks"], rows.count == 2, case .object(let plain) = rows[0],
              case .object(let layered) = rows[1] else { Issue.record("The example lists two stocks"); return }
        // A stock without a film look lists exactly what it did before.
        #expect(Set(plain.keys) == ["id", "revision", "name", "origin", "monochrome", "box_speed", "has_halation"])
        #expect(Set(layered.keys).isSuperset(of: ["process_variants", "print_variants", "capture_illuminants", "has_optics",
                                                  "supported_film_formats"]))
        let broken: [(String, AgentValue)] = [
            ("print_variants", .array([.object(["id": .string("x"), "name": .string("X"), "medium": .string("canvas")])])),
            ("process_variants", .array([.object(["id": .string("push1"), "name": .string("Push")])])),
            ("capture_illuminants", .array([.object(["id": .string("D55"), "name": .string("Daylight")])])),
            ("supported_film_formats", .array([.string("70mm")])),
            ("has_optics", .string("yes")),
        ]
        for (key, value) in broken {
            var row = layered
            row[key] = value
            #expect(!MCPValidation.validatesToolOutput(["stocks": .array([.object(plain), .object(row)])], against: schema),
                    "\(key)")
        }
    }
}
