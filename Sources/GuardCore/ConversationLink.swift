import Foundation

public enum ConversationLink {
    private static let prefix = "codex://threads/"

    public static func parse(_ input: String?) -> UUID? {
        guard let input, input.hasPrefix(prefix) else { return nil }
        let value = String(input.dropFirst(prefix.count))
        guard let id = UUID(uuidString: value), value.lowercased() == id.uuidString.lowercased() else {
            return nil
        }
        return id
    }

    public static func canonicalURL(for id: UUID) -> URL? {
        URL(string: prefix + id.uuidString.lowercased())
    }
}
