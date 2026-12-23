import GuardCore
import XCTest

final class ConversationLinkTests: XCTestCase {
    func testValidLinkProducesCanonicalURL() throws {
        let id = "00000000-0000-4000-8000-0000000000AB"
        let parsed = try XCTUnwrap(ConversationLink.parse("codex://threads/\(id)"))

        XCTAssertEqual(parsed.uuidString, id)
        XCTAssertEqual(
            ConversationLink.canonicalURL(for: parsed)?.absoluteString,
            "codex://threads/\(id.lowercased())"
        )
    }

    func testAbsentOrMalformedLinksCannotProduceAnIdentifier() {
        let id = "00000000-0000-4000-8000-0000000000ab"
        let valid = "codex://threads/\(id)"
        let invalid: [String?] = [
            nil, "", id, "codex://threads/", "codex://threads/not-a-uuid",
            "https://threads/\(id)", "codex://other/\(id)", "codex://threads:80/\(id)",
            "codex://user@threads/\(id)", "codex://threads//\(id)",
            "codex://threads/%30\(id.dropFirst())", "\(valid)/", "\(valid)?x=1",
            "\(valid)#fragment", " \(valid)", "\(valid)\n"
        ]

        for value in invalid {
            XCTAssertNil(ConversationLink.parse(value), String(describing: value))
        }
    }
}
