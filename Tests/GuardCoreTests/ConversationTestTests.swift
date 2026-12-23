import Foundation
import XCTest
import GuardCore

@MainActor
private final class FakeOpener {
    private(set) var ids: [UUID] = []
    private(set) var completions: [@MainActor (Bool) -> Void] = []

    func open(_ id: UUID, _ completion: @escaping @MainActor (Bool) -> Void) {
        ids.append(id)
        completions.append(completion)
    }
}

final class ConversationTestTests: XCTestCase {
    private static let fakeID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private static let link = "codex://threads/00000000-0000-4000-8000-000000000001"

    @MainActor
    func testValidLinkOpensAndIsAccepted() async {
        let subject = ConversationTest()
        let opener = FakeOpener()
        var states: [ConversationTest.State] = []
        subject.onChange = { [weak subject] in
            if let subject { states.append(subject.state) }
        }
        XCTAssertEqual(subject.state, .idle)

        subject.start(Self.link) { opener.open($0, $1) }
        XCTAssertEqual(opener.ids, [Self.fakeID])
        XCTAssertEqual(subject.state, .opening)

        opener.completions[0](true)
        XCTAssertEqual(states, [.opening, .accepted])

        subject.inputChanged()
        XCTAssertEqual(states, [.opening, .accepted, .idle])
    }

    @MainActor
    func testInvalidInputNeverOpens() async {
        let subject = ConversationTest()
        let opener = FakeOpener()
        let inputs = [
            "", "codex://threads/", "codex://threads/not-a-uuid",
            "https://example.com", " " + Self.link, Self.link + "/extra"
        ]

        for input in inputs {
            subject.start(input) { opener.open($0, $1) }
            XCTAssertEqual(subject.state, .invalid, "Input: \(input)")
            subject.inputChanged()
            XCTAssertEqual(subject.state, .idle)
        }
        XCTAssertTrue(opener.ids.isEmpty)
    }

    @MainActor
    func testOverlappingStartsAreIgnoredEvenAfterEdit() async {
        let subject = ConversationTest()
        let opener = FakeOpener()

        subject.start(Self.link) { opener.open($0, $1) }
        subject.start(Self.link) { opener.open($0, $1) }
        subject.inputChanged()
        subject.start(Self.link) { opener.open($0, $1) }
        subject.start("invalid") { opener.open($0, $1) }

        XCTAssertEqual(opener.ids.count, 1)
        XCTAssertEqual(subject.state, .opening)
    }

    @MainActor
    func testEditedAndRestoredInputDiscardsEitherResult() async {
        for result in [true, false] {
            let subject = ConversationTest()
            let opener = FakeOpener()

            subject.start(Self.link) { opener.open($0, $1) }
            subject.inputChanged() // edited
            subject.inputChanged() // restored
            XCTAssertEqual(subject.state, .opening)

            opener.completions[0](result)
            XCTAssertEqual(subject.state, .idle)

            subject.start(Self.link) { opener.open($0, $1) }
            opener.completions[1](true)
            XCTAssertEqual(subject.state, .accepted)
        }
    }

    @MainActor
    func testFailureCanBeRetried() async {
        let subject = ConversationTest()
        let opener = FakeOpener()

        subject.start(Self.link) { opener.open($0, $1) }
        opener.completions[0](false)
        XCTAssertEqual(subject.state, .failed)

        subject.start(Self.link) { opener.open($0, $1) }
        XCTAssertEqual(subject.state, .opening)
        opener.completions[1](true)
        XCTAssertEqual(subject.state, .accepted)
        XCTAssertEqual(opener.ids.count, 2)
    }

    @MainActor
    func testDuplicateAndPreviousGenerationCallbacksAreIgnored() async {
        let subject = ConversationTest()
        let opener = FakeOpener()

        subject.start(Self.link) { opener.open($0, $1) }
        opener.completions[0](true)
        opener.completions[0](false)
        XCTAssertEqual(subject.state, .accepted)

        subject.start(Self.link) { opener.open($0, $1) }
        opener.completions[0](true)
        XCTAssertEqual(subject.state, .opening)

        opener.completions[1](false)
        opener.completions[0](true)
        opener.completions[1](true)
        XCTAssertEqual(subject.state, .failed)
    }

    @MainActor
    func testLateCallbackAfterDeallocationIsHarmless() async {
        let opener = FakeOpener()
        var changes = 0
        var subject: ConversationTest? = ConversationTest()
        let isReleased = { [weak subject] in subject == nil }
        subject?.onChange = { changes += 1 }
        subject?.start(Self.link) { opener.open($0, $1) }
        XCTAssertEqual(changes, 1)

        subject = nil
        XCTAssertTrue(isReleased())

        opener.completions[0](true)
        XCTAssertEqual(changes, 1)
    }

    @MainActor
    func testSynchronousCompletion() async {
        let subject = ConversationTest()

        subject.start(Self.link) { _, completion in completion(true) }
        XCTAssertEqual(subject.state, .accepted)

        subject.start(Self.link) { _, completion in completion(false) }
        XCTAssertEqual(subject.state, .failed)
    }
}
