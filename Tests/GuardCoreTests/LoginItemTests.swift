@testable import GuardCore
import XCTest
import ServiceManagement

final class LoginItemTests: XCTestCase {
    @MainActor
    func testMissingMainAppEntryAllowsFirstRegistrationAndRemoval() async {
        var status = SMAppService.Status.notFound
        var writes = 0
        let item = LoginItem(
            read: { LoginItem.state(for: status) },
            register: { writes += 1; status = .enabled },
            unregister: { writes += 1; status = .notFound }
        )
        item.refresh()
        XCTAssertEqual(item.state, .off)
        XCTAssertEqual(writes, 0)
        await item.toggle()
        XCTAssertEqual(item.state, .on)
        await item.toggle()
        XCTAssertEqual(item.state, .off)
        XCTAssertNil(item.error)
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(LoginItem.state(for: .notRegistered), .off)
        XCTAssertEqual(LoginItem.state(for: .requiresApproval), .approval)
    }

    @MainActor
    func testRefreshReflectsSystemStateWithoutWriting() async {
        let system = Fixture(.off)
        let item = system.makeItem()

        for state in [LoginItem.State.off, .on, .approval, .unavailable] {
            system.state = state
            item.refresh()
            XCTAssertEqual(item.state, state)
            XCTAssertFalse(item.busy)
        }
        XCTAssertEqual(system.writes, [])
    }

    @MainActor
    func testFirstClickOnStaleMenuRefreshesWithoutChangingSystemSetting() async {
        let system = Fixture(.off)
        let item = system.makeItem()
        item.refresh()
        system.state = .on

        await item.toggle()

        XCTAssertEqual(item.state, .on)
        XCTAssertEqual(system.writes, [])
        XCTAssertNil(item.error)

        await item.toggle()
        XCTAssertEqual(item.state, .off)
        XCTAssertEqual(system.writes, [.unregister])
    }

    @MainActor
    func testOffRegistersAndOnUnregisters() async {
        let system = Fixture(.off)
        let item = system.makeItem()
        item.refresh()

        await item.toggle()
        XCTAssertEqual(item.state, .on)
        XCTAssertEqual(system.writes, [.register])
        XCTAssertNil(item.error)
        XCTAssertFalse(item.busy)

        await item.toggle()
        XCTAssertEqual(item.state, .off)
        XCTAssertEqual(system.writes, [.register, .unregister])
        XCTAssertNil(item.error)
        XCTAssertFalse(item.busy)
    }

    @MainActor
    func testApprovalIsDistinctFromAnErrorAndCanBeUnregistered() async {
        let system = Fixture(.off)
        system.registerResult = .approval
        let item = system.makeItem()
        item.refresh()

        await item.toggle()
        XCTAssertEqual(item.state, .approval)
        XCTAssertEqual(system.writes, [.register])
        XCTAssertNil(item.error)

        await item.toggle()
        XCTAssertEqual(item.state, .off)
        XCTAssertEqual(system.writes, [.register, .unregister])
        XCTAssertNil(item.error)
    }

    @MainActor
    func testUnavailableSettingIsNeverWritten() async {
        let system = Fixture(.unavailable)
        let item = system.makeItem()
        item.refresh()

        await item.toggle()

        XCTAssertEqual(item.state, .unavailable)
        XCTAssertEqual(system.writes, [])
        XCTAssertFalse(item.busy)
    }

    @MainActor
    func testSuccessfulCallsWithUnchangedRegistrationReportAMismatch() async {
        for initialState in [LoginItem.State.off, .on] {
            let system = Fixture(initialState)
            system.registerResult = .off
            system.unregisterResult = .on
            let item = system.makeItem()
            item.refresh()

            await item.toggle()

            XCTAssertEqual(item.state, initialState)
            XCTAssertNotNil(item.error)
            XCTAssertEqual(system.writes, initialState == .off ? [.register] : [.unregister])
            XCTAssertFalse(item.busy)
        }
    }

    @MainActor
    func testErrorsStillReReadTheOperatingSystem() async {
        let registration = Fixture(.off)
        registration.registerResult = .approval
        registration.failRegister = true
        let enabling = registration.makeItem()
        enabling.refresh()

        await enabling.toggle()

        XCTAssertEqual(enabling.state, .approval)
        XCTAssertNotNil(enabling.error)
        XCTAssertEqual(registration.writes, [.register])
        XCTAssertFalse(enabling.busy)

        let removal = Fixture(.on)
        removal.unregisterResult = .off
        removal.failUnregister = true
        let disabling = removal.makeItem()
        disabling.refresh()

        await disabling.toggle()

        XCTAssertEqual(disabling.state, .off)
        XCTAssertNotNil(disabling.error)
        XCTAssertEqual(removal.writes, [.unregister])
        XCTAssertFalse(disabling.busy)
    }

    @MainActor
    func testConcurrentToggleDoesNotWriteWhileUnregisterIsInFlight() async {
        let started = expectation(description: "mock unregistration started")
        var resumeUnregister: CheckedContinuation<Void, Never>?
        let system = Fixture(.on)
        system.beforeUnregister = {
            guard system.writes.count == 1 else { return }
            await withCheckedContinuation { continuation in
                resumeUnregister = continuation
                started.fulfill()
            }
        }
        let item = system.makeItem()
        item.refresh()
        let firstToggle = Task { await item.toggle() }
        await fulfillment(of: [started], timeout: 2)
        guard let resumeUnregister else {
            firstToggle.cancel()
            return
        }

        XCTAssertTrue(item.busy)
        await item.toggle()
        XCTAssertEqual(system.writes, [.unregister])
        resumeUnregister.resume()
        await firstToggle.value
        system.beforeUnregister = nil

        XCTAssertEqual(item.state, .off)
        XCTAssertEqual(system.writes, [.unregister])
        XCTAssertFalse(item.busy)
    }

    @MainActor
    private final class Fixture {
        enum Write: Equatable { case register, unregister }
        enum Failure: Error { case simulated }

        var state: LoginItem.State
        var registerResult: LoginItem.State = .on
        var unregisterResult: LoginItem.State = .off
        var failRegister = false
        var failUnregister = false
        var beforeUnregister: (() async -> Void)?
        var writes: [Write] = []

        init(_ state: LoginItem.State) { self.state = state }

        func makeItem() -> LoginItem {
            LoginItem(
                read: { self.state },
                register: {
                    self.writes.append(.register)
                    self.state = self.registerResult
                    if self.failRegister { throw Failure.simulated }
                },
                unregister: {
                    self.writes.append(.unregister)
                    await self.beforeUnregister?()
                    self.state = self.unregisterResult
                    if self.failUnregister { throw Failure.simulated }
                }
            )
        }
    }
}
