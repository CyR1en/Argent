public struct BuildStamp: Codable, Equatable, Sendable {
    public let value: String

    public init(_ value: String) {
        self.value = value
    }
}
