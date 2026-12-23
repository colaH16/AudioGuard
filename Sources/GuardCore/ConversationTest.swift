import Foundation

@MainActor
package final class ConversationTest {
    package enum State: Equatable {
        case idle, invalid, opening, accepted, failed
    }

    package private(set) var state: State = .idle {
        didSet { if state != oldValue { onChange?() } }
    }
    package var onChange: (() -> Void)?

    private var generation: UInt64 = 0
    private var inFlight: UInt64?
    private var isStale = false

    package init() {}

    /// Any edit invalidates the pending result, even if the text is later restored.
    package func inputChanged() {
        if inFlight != nil {
            isStale = true
        } else {
            state = .idle
        }
    }

    package func start(
        _ input: String,
        open: (UUID, @escaping @MainActor (Bool) -> Void) -> Void
    ) {
        guard inFlight == nil else { return }
        guard let id = ConversationLink.parse(input) else {
            state = .invalid
            return
        }

        generation += 1
        let request = generation
        inFlight = request
        isStale = false
        state = .opening

        open(id) { [weak self] success in
            self?.finish(request, success: success)
        }
    }

    private func finish(_ request: UInt64, success: Bool) {
        guard inFlight == request else { return }
        inFlight = nil
        if isStale {
            state = .idle
        } else {
            state = success ? .accepted : .failed
        }
    }
}
