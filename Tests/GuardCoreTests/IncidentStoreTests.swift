import Darwin
import Foundation
@testable import GuardCore
import XCTest

final class IncidentStoreTests: XCTestCase {
    private static let sample = """
        Process: synthetic-private-device
        Path: /Users/fixture/secret.raw
        Call graph:
            12 Thread_42: device-secret
            + 10 dispatch_queue_drain (in libdispatch.dylib) + 35
            + 7 hiddenDevice123456 (in CoreAudio) + 2
            + 3 localSecret (in PrivatePlugin) + 3
        Total number in stack (recursive counted multiple, when >=5):
            9 private trailer
        """

    func testPublishKeepsRawFilesPrivateAndRedactsThePublicCopy() throws {
        try withStore { base, store in
            let uid = geteuid()
            let now = Date(timeIntervalSince1970: 100_000)
            let id = try store.begin(uid: uid, now: now)
            let raw = try writeSample(base, id: id)

            try store.publish(id: id, uid: uid, status: "recovered", count: 2, now: now)

            let publicFolder = diagnostics(base, uid)
            let payload = try String(contentsOf: publicFolder.appendingPathComponent(id + ".txt"), encoding: .utf8)
            XCTAssertEqual(payload, IncidentStore.redact(Data(Self.sample.utf8)))
            XCTAssertTrue(payload.contains("10 dispatch_queue_drain (libdispatch.dylib)"))
            XCTAssertTrue(payload.contains("7 <redacted> (CoreAudio)"))
            XCTAssertTrue(payload.contains("3 <redacted> (other)"))
            for secret in ["device-secret", "private-device", "/Users", "123456", "PrivatePlugin", "private trailer"] {
                XCTAssertFalse(payload.contains(secret))
            }

            let record = try readPublicRecord(base, uid, id)
            XCTAssertEqual(record["count"] as? Int, 2)
            XCTAssertEqual(record["status"] as? String, "recovered")
            XCTAssertEqual(record["captured"] as? Bool, true)
            XCTAssertEqual(try mode(raw), 0o600)
            XCTAssertEqual(try mode(raw.deletingLastPathComponent()), 0o700)
            XCTAssertEqual(try mode(publicFolder), 0o700)
            let publicDump = publicFolder.appendingPathComponent(id + ".txt")
            XCTAssertEqual(try mode(publicDump), 0o400)
            let descriptor = open(publicDump.path, O_RDONLY)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            if descriptor >= 0 {
                defer { close(descriptor) }
                if let acl = acl_get_fd(descriptor) {
                    defer { acl_free(UnsafeMutableRawPointer(acl)) }
                    var entry: acl_entry_t?
                    XCTAssertNotEqual(acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry), 0)
                } else {
                    XCTAssertEqual(errno, ENOENT)
                }
            }
        }
    }

    func testPruneKeepsFiveDumpsAndSevenDaysOfMetadata() throws {
        try withStore { base, store in
            let uid = geteuid()
            let now = Date(timeIntervalSince1970: 800_000)
            let expiredAt = now.addingTimeInterval(-7 * 86_400)
            let expired = try store.begin(uid: uid, now: expiredAt)
            try writeSample(base, id: expired)
            try store.publish(id: expired, uid: uid, status: "recovered", count: 1, now: expiredAt)

            var incidentIDs: [String] = []
            for index in 0..<6 {
                let date = now.addingTimeInterval(Double(index - 6))
                let id = try store.begin(uid: uid, now: date)
                try writeSample(base, id: id)
                try store.publish(id: id, uid: uid, status: "recovered", count: 1, now: date)
                incidentIDs.append(id)
            }

            try store.prune(now: now)
            try store.prune(now: now)
            let files = try FileManager.default.contentsOfDirectory(atPath: diagnostics(base, uid).path)
            let privateFiles = try FileManager.default.contentsOfDirectory(atPath: base.appendingPathComponent("Private").path)
            XCTAssertEqual(Set(files.filter { $0.hasSuffix(".txt") }), Set(incidentIDs.dropFirst().map { $0 + ".txt" }))
            XCTAssertEqual(Set(privateFiles.filter { $0.hasSuffix(".sample") }), Set(incidentIDs.dropFirst().map { $0 + ".sample" }))
            XCTAssertEqual(Set(files.filter { $0.hasSuffix(".json") }), Set(incidentIDs.map { $0 + ".json" }))
            XCTAssertFalse(privateFiles.contains(expired + ".json"))
            XCTAssertEqual(try readPublicRecord(base, uid, XCTUnwrap(incidentIDs.first))["captured"] as? Bool, false)
        }
    }

    func testRefusesInvalidIdentifiersAndSymlinkedUIDDirectories() throws {
        try withStore { base, store in
            let uid = geteuid()
            let now = Date()
            XCTAssertThrowsError(try store.publish(id: "../outside", uid: uid, status: "failed", count: 0, now: now))
            let other = base.appendingPathComponent("Other", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: diagnostics(base, uid), withDestinationURL: other)
            let id = try store.begin(uid: uid, now: now)
            XCTAssertThrowsError(try store.publish(id: id, uid: uid, status: "failed", count: 0, now: now))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), [])
        }
    }

    func testRefusesSymlinkedPrivateDirectoryAndWidePermissions() throws {
        try withStore { base, _ in
            let symlinked = base.appendingPathComponent("Symlinked", isDirectory: true)
            try FileManager.default.createDirectory(at: symlinked, withIntermediateDirectories: false)
            let privateDir = base.appendingPathComponent("Private", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: symlinked.appendingPathComponent("Private"),
                                                       withDestinationURL: privateDir)
            XCTAssertThrowsError(try IncidentStore(base: symlinked))
            XCTAssertEqual(chmod(privateDir.path, 0o755), 0)
            XCTAssertThrowsError(try IncidentStore(base: base))
        }
    }

    private func withStore(_ run: (URL, IncidentStore) throws -> Void) throws {
        let tempPath = FileManager.default.temporaryDirectory.path
        let resolvedPath = try XCTUnwrap(realpath(tempPath, nil))
        defer { free(resolvedPath) }
        let parent = URL(fileURLWithPath: String(cString: resolvedPath), isDirectory: true)
        let base = parent.appendingPathComponent("AudioGuard-test-" + UUID().uuidString, isDirectory: true)
        let store = try IncidentStore(base: base)
        defer { try? FileManager.default.removeItem(at: base) }
        try run(base, store)
    }

    @discardableResult
    private func writeSample(_ base: URL, id: String) throws -> URL {
        let raw = base.appendingPathComponent("Private").appendingPathComponent(id + ".sample")
        try Data(Self.sample.utf8).write(to: raw)
        XCTAssertEqual(chmod(raw.path, 0o600), 0)
        return raw
    }

    private func diagnostics(_ base: URL, _ uid: uid_t) -> URL {
        base.appendingPathComponent("Diagnostics").appendingPathComponent(String(uid))
    }

    private func readPublicRecord(_ base: URL, _ uid: uid_t, _ id: String) throws -> [String: Any] {
        let file = diagnostics(base, uid).appendingPathComponent(id + ".json")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? Int)
    }
}
