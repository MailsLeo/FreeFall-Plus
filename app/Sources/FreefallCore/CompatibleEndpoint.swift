import Foundation

/// The planner's HTTP endpoint, distinct from the local brain's WebSocket.
public struct CompatibleEndpoint: Equatable, Sendable {
    public static let name = "OpenAI Compatible"
    public static let keyVariable = "OPENAI_COMPATIBLE_API_KEY"
    public static let urlVariable = "FREEFALL_OPENAI_COMPATIBLE_BASE_URL"
    public let base: String
    public let recipient: String?
    public var account: String { "\(Self.keyVariable)@\(base)" }
    public var completions: String { base + "/chat/completions" }

    public init?(_ input: String) {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains("\\"), !text.contains("%"), !text.contains(where: \.isWhitespace),
              var parts = URLComponents(string: text), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        let local = Disclosure.isLoopback(host: host)
        let scheme = parts.scheme?.lowercased()
        guard scheme == "https" || (local && scheme == "http") else { return nil }
        parts.scheme = scheme
        parts.host = host
        text = parts.path
        while text.hasSuffix("/") { text.removeLast() }
        if text.hasSuffix("/chat/completions") { text.removeLast("/chat/completions".count) }
        parts.path = text
        guard let address = parts.url else { return nil }
        base = address.absoluteString
        recipient = local ? nil : host + (parts.port.map { ":\($0)" } ?? "")
    }

    /// Use only a key stored for this exact endpoint, never an inherited credential.
    public func environment(_ baseEnvironment: [String: String]) -> [String: String] {
        var env = baseEnvironment
        env[Self.urlVariable] = base
        env.removeValue(forKey: Self.keyVariable)
        return env
    }
}
