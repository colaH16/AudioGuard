import Dispatch
import Foundation
import XCTest
@testable import GuardCore

final class ProbeRunnerTests: XCTestCase {
    private let runner = ProbeRunner()
    private let worker = DispatchQueue(label: "AudioGuard.ProbeRunnerTests", qos: .userInitiated)

    private func probe(_ script: String, timeout: TimeInterval = 2) async -> ProbeResult {
        let runner = self.runner
        return await withCheckedContinuation { continuation in
            worker.async {
                continuation.resume(returning: runner.run(
                    executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", script],
                    timeout: timeout
                ))
            }
        }
    }

    func testAcceptsZeroAndNonzeroDeviceCounts() async {
        let devices = await probe("printf 'READY\\n17\\n'")
        let empty = await probe("printf 'READY\\n0\\n'")
        XCTAssertEqual(devices, .devices(17))
        XCTAssertEqual(empty, .devices(0))
    }

    func testRejectsMalformedOutputAndFailedProcesses() async {
        let missingReady = await probe("printf '17\\n'")
        let nonzeroStatus = await probe("printf 'READY\\n17\\n'; exit 1")
        let extraOutput = await probe("printf 'READY\\n17\\nextra\\n'")
        XCTAssertEqual(missingReady, .invalid)
        XCTAssertEqual(nonzeroStatus, .invalid)
        XCTAssertEqual(extraOutput, .invalid)
    }

    func testTimeoutRequiresReadyAndRunnerCanProbeAgain() async {
        let withoutReady = await probe("exec /bin/sleep 10", timeout: 0.5)
        let afterReady = await probe("printf 'READY\\n'; exec /bin/sleep 10", timeout: 0.5)
        let next = await probe("printf 'READY\\n1\\n'")
        XCTAssertEqual(withoutReady, .invalid)
        XCTAssertEqual(afterReady, .timeout)
        XCTAssertEqual(next, .devices(1))
    }

    // AC-002, AC-005. Startup, HAL and teardown have different outcomes.
    func testOnlyAnUnansweredReadyIsAHang() async {
        let late = await probe("sleep 0.3; printf 'READY\\n'; sleep 0.1; printf '1\\n'", timeout: 0.25)
        let answered = await probe("printf 'READY\\n2\\n'; exec /bin/sleep 2", timeout: 0.2)
        let broken = await probe("printf 'READY\\n?'; exec /bin/sleep 2", timeout: 0.2)
        XCTAssertEqual(late, .devices(1))
        XCTAssertEqual(answered, .invalid)
        XCTAssertEqual(broken, .invalid)
    }
}
