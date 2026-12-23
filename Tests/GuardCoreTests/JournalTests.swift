import Darwin
import Foundation
import XCTest
@testable import GuardCore

final class JournalTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        if let base {
            try FileManager.default.removeItem(at: base)
        }
    }

    func testMissingAttemptAndStoredReplacementsSurviveReopening() throws {
        let directory = base.appendingPathComponent("journal")
        let journal = try Journal(directory: directory)
        XCTAssertNil(try journal.load())

        let initial = makeAttempt()
        try journal.store(initial)
        XCTAssertEqual(try Journal(directory: directory).load(), initial)

        var recovered = initial
        let replacement = ServiceIdentity(pid: 102, start: 2_000)
        XCTAssertEqual(recovered.observe(.devices(1), service: replacement, now: 190), .waiting)
        XCTAssertEqual(recovered.observe(.devices(1), service: replacement, now: 200), .recovered)
        try journal.store(recovered)

        let reopened = try Journal(directory: directory)
        XCTAssertEqual(try reopened.load(), recovered)
        XCTAssertTrue(try XCTUnwrap(reopened.load()).permitsNext(at: 220))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["attempt.json"])

        var info = stat()
        let entry = directory.appendingPathComponent("attempt.json")
        XCTAssertEqual(lstat(entry.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o077, 0)
        XCTAssertEqual(info.st_uid, geteuid())
        XCTAssertEqual(info.st_nlink, 1)
    }

    func testCorruptOrInvalidAttemptIsDistinctFromMissingState() throws {
        let directory = base.appendingPathComponent("journal")
        let journal = try Journal(directory: directory)
        let entry = directory.appendingPathComponent("attempt.json")

        try Data("{".utf8).write(to: entry)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: entry.path)
        XCTAssertThrowsError(try journal.load()) { error in
            XCTAssertTrue(error is DecodingError)
        }

        let invalid = [
            makeAttempt(pid: 1),
            makeAttempt(owner: 0),
            makeAttempt(boot: ""),
            makeAttempt(now: -1)
        ]
        for attempt in invalid {
            try JSONEncoder().encode(attempt).write(to: entry)
            XCTAssertThrowsError(try journal.load()) { error in
                XCTAssertEqual((error as? POSIXError)?.code, .EINVAL)
            }
        }

        try Data(repeating: 0, count: 8192).write(to: entry)
        XCTAssertThrowsError(try journal.load()) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EPERM)
        }
    }

    func testJournalRejectsSymbolicLinksForDirectoryAndAttempt() throws {
        let directory = base.appendingPathComponent("journal")
        let journal = try Journal(directory: directory)
        try journal.store(makeAttempt())
        let alias = base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        XCTAssertThrowsError(try Journal(directory: alias)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EPERM)
        }

        let entry = directory.appendingPathComponent("attempt.json")
        let target = base.appendingPathComponent("target.json")
        try FileManager.default.moveItem(at: entry, to: target)
        try FileManager.default.createSymbolicLink(at: entry, withDestinationURL: target)
        XCTAssertThrowsError(try journal.load()) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EPERM)
        }
        XCTAssertEqual(try JSONDecoder().decode(Attempt.self, from: Data(contentsOf: target)), makeAttempt())
    }

    func testJournalRejectsHardLinkedAttempt() throws {
        let directory = base.appendingPathComponent("journal")
        let journal = try Journal(directory: directory)
        try journal.store(makeAttempt())
        let entry = directory.appendingPathComponent("attempt.json")
        let alias = base.appendingPathComponent("alias.json")
        try FileManager.default.linkItem(at: entry, to: alias)
        XCTAssertThrowsError(try journal.load()) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EPERM)
        }
    }

    func testJournalRejectsDirectoryAndAttemptWithNonOwnerPermissions() throws {
        let directory = base.appendingPathComponent("journal")
        let journal = try Journal(directory: directory)
        let entry = directory.appendingPathComponent("attempt.json")
        try journal.store(makeAttempt())

        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try Journal(directory: directory)) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EPERM)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let reopened = try Journal(directory: directory)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: entry.path)
        XCTAssertThrowsError(try reopened.load()) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EPERM)
        }
    }

    func testFailedReplacementPreservesExistingEntryAndCleansTemporaryWrite() throws {
        let directory = base.appendingPathComponent("journal")
        let journal = try Journal(directory: directory)
        let entry = directory.appendingPathComponent("attempt.json")
        try FileManager.default.createDirectory(at: entry, withIntermediateDirectories: false)
        let marker = entry.appendingPathComponent("marker")
        let contents = Data("existing directory".utf8)
        try contents.write(to: marker)

        XCTAssertThrowsError(try journal.store(makeAttempt())) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EIO)
        }
        XCTAssertEqual(try Data(contentsOf: marker), contents)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["attempt.json"])
    }

    private func makeAttempt(
        pid: Int32 = 101, owner: uid_t = 501, boot: String = "boot", now: Double = 100
    ) -> Attempt {
        Attempt(
            target: ServiceIdentity(pid: pid, start: 1_000), owner: owner,
            incident: "incident", boot: boot, now: now
        )
    }
}
