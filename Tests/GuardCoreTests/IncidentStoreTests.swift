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

    func testRedactPreservesExactlyFiftyThousandLinesThenTruncates() {
        let frame = "1 a (in CoreAudio)\n"
        let rendered = "1 a (CoreAudio)\n"
        let input = "1 Thread_7: synthetic\n" + String(repeating: frame, count: 49_999)
        let full = "Thread 1\n" + String(repeating: rendered, count: 49_999)

        // Non-renderable lines and anything after the trailer must not trigger truncation.
        let ignored = "not renderable\nTotal number in stack\n" + frame
        XCTAssertTrue(IncidentStore.redact(graph(input + ignored)) == full, "Exact line limit changed")

        // The marker counts as a line: 1 thread + 49_998 frames + marker = 50_000.
        let truncated = "Thread 1\n" + String(repeating: rendered, count: 49_998) + "[truncated]\n"
        for extra in [frame, "1 Thread_8: synthetic\n"] {
            XCTAssertTrue(IncidentStore.redact(graph(input + extra + frame)) == truncated, "Bad line truncation")
        }
    }

    func testRedactPreservesExactlyEightMiBThenRemovesWholeLinesForMarker() {
        let limit = 8 * 1_024 * 1_024
        let symbol = String(repeating: "a", count: 200)
        func source(_ indent: Int) -> String {
            String(repeating: " ", count: indent * 2) + "1 \(symbol) (in CoreAudio)\n"
        }
        func rendered(_ indent: Int) -> String {
            String(repeating: " ", count: indent) + "1 \(symbol) (CoreAudio)\n"
        }
        XCTAssertEqual(rendered(41).utf8.count, 256)
        XCTAssertEqual(rendered(23).utf8.count, 238)

        // 32_767 * 256 + 238 + two 9-byte thread lines = 8 MiB.
        let input = String(repeating: source(41), count: 32_767) + source(23)
            + "1 Thread_1: synthetic\n1 Thread_2: synthetic\n"
        let kept = String(repeating: rendered(41), count: 32_767) + rendered(23)
        let full = kept + "Thread 1\nThread 2\n"
        XCTAssertEqual(full.utf8.count, limit)
        XCTAssertTrue(IncidentStore.redact(graph(input)) == full, "Exact byte limit changed")

        // Dropping one 9-byte line cannot fit the 12-byte marker, so both must go.
        let expected = kept + "[truncated]\n"
        XCTAssertLessThanOrEqual(expected.utf8.count, limit)
        XCTAssertTrue(
            IncidentStore.redact(graph(input + "1 Thread_3: synthetic\n")) == expected, "Bad byte truncation")
    }

    func testRedactKeepsManyThreadsAndRedactsLatePrivateFrames() throws {
        var input = "", expected = ""
        for index in 1...1_500 {
            input += "1 Thread_\(index): device-secret\n  1 work (in CoreAudio)\n"
            expected += "Thread \(index)\n 1 work (CoreAudio)\n"
        }
        input += "  7 hiddenDevice123456 (in CoreAudio)\n  3 localSecret (in PrivatePlugin)\n"
        expected += " 7 <redacted> (CoreAudio)\n 3 <redacted> (other)\n"

        let output = try XCTUnwrap(IncidentStore.redact(graph(input)))
        XCTAssertTrue(output == expected, "Unexpected output beyond 2_000 lines")
        for secret in ["device-secret", "hiddenDevice", "123456", "localSecret", "PrivatePlugin", "[truncated]"] {
            XCTAssertFalse(output.contains(secret), "Unexpected text: \(secret)")
        }
    }

    func testRepeatPublishKeepsRawAndTextAcrossReopenAndSecondIncident() throws {
        try withStore { base, store in
            let uid = geteuid()
            let now = Date(timeIntervalSince1970: 100_000)
            let id = try store.begin(uid: uid, now: now)
            let raw = try writeSample(base, id: id)
            try store.publish(id: id, uid: uid, status: "requested", count: 1, now: now)

            let text = diagnostics(base, uid).appendingPathComponent(id + ".txt")
            let originalRaw = try Data(contentsOf: raw)
            let originalText = try Data(contentsOf: text)
            XCTAssertEqual(originalRaw, Data(Self.sample.utf8))

            let originalInode = try FileManager.default.attributesOfItem(atPath: text.path)[.systemFileNumber] as? NSNumber
            XCTAssertNotNil(originalInode)
            let reopened = try IncidentStore(base: base)
            let later = now.addingTimeInterval(60)
            try reopened.publish(id: id, uid: uid, status: "recovered", count: 2, now: later)
            XCTAssertEqual(try Data(contentsOf: raw), originalRaw)
            XCTAssertEqual(try Data(contentsOf: text), originalText)

            let secondID = try reopened.begin(uid: uid, now: later)
            XCTAssertNotEqual(secondID, id)
            let secondRaw = try writeSample(base, id: secondID)
            let laterRaw = graph("4 Thread_1: synthetic\n4 later (in CoreAudio)\n")
            try laterRaw.write(to: secondRaw)
            try reopened.publish(id: secondID, uid: uid, status: "recovered", count: 1, now: later)

            let secondText = diagnostics(base, uid).appendingPathComponent(secondID + ".txt")
            try reopened.prune(now: later)
            XCTAssertEqual(try Data(contentsOf: secondRaw), laterRaw)
            XCTAssertNotEqual(try Data(contentsOf: secondText), originalText)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: text.path)[.systemFileNumber] as? NSNumber, originalInode)
            XCTAssertEqual(try readPublicRecord(base, uid, id)["status"] as? String, "recovered")
            XCTAssertEqual(try Data(contentsOf: raw), originalRaw)
            XCTAssertEqual(try Data(contentsOf: text), originalText)
        }
    }

    private func graph(_ body: String) -> Data {
        Data(("Call graph:\n" + body).utf8)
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
