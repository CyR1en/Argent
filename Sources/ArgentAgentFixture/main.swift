import ArgentAgent
import CoreGraphics
import Foundation
import ImageIO

private struct FixtureBackend: AgentBackend {
    let exampleResults: [String: AgentObject]

    func call(_ call: AgentCall, clientName: String?,
              progress: @escaping @Sendable (Double, Double?) async -> Void) async -> AgentToolResult {
        await progress(1, 2)
        do {
            try await Task.sleep(for: .milliseconds(100))
        } catch {
            return AgentToolResult()
        }
        let pictures: [Data]
        switch call.tool {
        case "view_frame", "view_roll", "compare_frames":
            guard let jpeg = Self.jpeg else {
                return AgentToolResult(fields: ["next": .string("Run the fixture again.")], code: .previewUnavailable)
            }
            pictures = [jpeg]
        default:
            pictures = []
        }
        await progress(2, 2)
        return AgentToolResult(fields: exampleResults[call.tool] ?? [:], pictures: pictures)
    }

    static let jpeg: Data? = {
        let side = 600
        let size = 300_000
        var pixels = Data(count: side * side * 3)
        var seed: UInt32 = 30
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for index in bytes.indices {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                bytes[index] = UInt8(seed >> 24)
            }
        }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 24,
                                  bytesPerRow: side * 3, space: space, bitmapInfo: CGBitmapInfo(rawValue: 0),
                                  provider: provider, decode: nil, shouldInterpolate: false,
                                  intent: .defaultIntent) else { return nil }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options = [kCGImageDestinationLossyCompressionQuality: 0.4] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination), encoded.length <= size - 4 else { return nil }

        let jpeg = encoded as Data
        // A JPEG comment pads the fixture to the same transfer size on each encoder.
        var result = Data(jpeg.prefix(2))
        var padding = size - jpeg.count
        while padding > 0 {
            let segment = min(65_537, padding)
            let length = padding - segment < 4 && padding > segment ? segment - 4 : segment
            let payload = length - 2
            result.append(contentsOf: [0xff, 0xfe, UInt8(payload >> 8), UInt8(truncatingIfNeeded: payload)])
            result.append(Data(repeating: 0x20, count: length - 4))
            padding -= length
        }
        result.append(jpeg.dropFirst(2))
        return result
    }()
}

let arguments = Array(CommandLine.arguments.dropFirst())
let stage = AgentCatalogue.activeStage
let tools = AgentCatalogue.tools(at: stage)
if arguments == ["--jpeg"] {
    guard let jpeg = FixtureBackend.jpeg else { exit(EX_SOFTWARE) }
    try FileHandle.standardOutput.write(contentsOf: jpeg)
} else if arguments == ["--examples"] {
    do {
        let examples = try Dictionary(uniqueKeysWithValues: tools.map { tool in
            (tool.name, try MCPValidation.fixtureExample(for: tool, at: stage))
        })
        try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(examples))
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(EX_DATAERR)
    }
} else if arguments.count == 2, arguments[0] == "--check-output" {
    guard let tool = tools.first(where: { $0.name == arguments[1] }) else {
        exit(EX_USAGE)
    }
    let schema = tool.outputSchema.json(at: stage)
    let limit = 256 * 1024
    guard let bytes = try FileHandle.standardInput.read(upToCount: limit + 1), bytes.count <= limit,
          let fields = try? JSONDecoder().decode(AgentObject.self, from: bytes),
          MCPValidation.validatesToolOutput(fields, against: schema) else {
        FileHandle.standardError.write(Data("fixture_output_schema_mismatch\n".utf8))
        exit(EX_DATAERR)
    }
    try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(schema))
} else {
    do {
        let exampleResults = Dictionary(uniqueKeysWithValues: tools.compactMap { tool in
            let form = tool.form(at: stage)
            return form.example.map { (form.name, $0.result) }
        })
        try await MCPServer(backend: FixtureBackend(exampleResults: exampleResults),
                            version: "1.0.0", name: "argent-agent-fixture", stage: stage).run()
    } catch {
        FileHandle.standardError.write(Data("mcp_stdio_failed\n".utf8))
        exit(EX_IOERR)
    }
}
