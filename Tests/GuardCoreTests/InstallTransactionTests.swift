import Darwin
import Foundation
@testable import GuardCore
import XCTest

final class InstallTransactionTests: XCTestCase {
    func testInstallAndUpdateActivateExpectedPlistAndPayload() throws {
        try withFixture { fixture in
            try fixture.transaction.install()

            XCTAssertEqual(fixture.launchd.loaded, [HelperLayout.label])
            XCTAssertEqual(fixture.launchd.activatedVersions, ["v1"])
            XCTAssertEqual(fixture.launchd.stopped, [])
            XCTAssertEqual(try fixture.installedVersion("GuardService"), "v1")
            XCTAssertEqual(try fixture.installedVersion("GuardProbe"), "v1")

            let plist = try fixture.readPlist()
            XCTAssertEqual(Set(plist.keys), ["Label", "Program", "MachServices"])
            XCTAssertEqual(plist["Label"] as? String, HelperLayout.label)
            XCTAssertEqual(plist["Program"] as? String, fixture.directory + "/GuardService")
            XCTAssertEqual(plist["MachServices"] as? [String: Bool], [HelperLayout.label: true])
            let before = try Data(contentsOf: URL(fileURLWithPath: fixture.plist))

            try fixture.stagePayload(version: "v2")
            try fixture.transaction.install()

            XCTAssertEqual(fixture.launchd.loaded, [HelperLayout.label])
            XCTAssertEqual(fixture.launchd.stopped, [HelperLayout.label])
            XCTAssertEqual(fixture.launchd.activatedVersions, ["v1", "v2"])
            XCTAssertEqual(try fixture.installedVersion("GuardService"), "v2")
            XCTAssertEqual(try fixture.installedVersion("GuardProbe"), "v2")
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: fixture.plist)), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory + ".old"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory + ".new"))
        }
    }

    func testInterruptedCleanupCanBeRetriedOrReinstalled() throws {
        for reinstall in [false, true] {
            try withFixture { fixture in
                try fixture.transaction.install()
                try fixture.launchd.bootout(HelperLayout.label)
                let pending = fixture.directory + ".new"
                let fm = FileManager.default
                try fm.removeItem(atPath: fixture.plist)
                try fm.moveItem(atPath: fixture.directory, toPath: pending)
                try fm.removeItem(atPath: pending + "/GuardService")

                if reinstall {
                    try fixture.stagePayload(version: "v2")
                    try fixture.transaction.install()
                    XCTAssertEqual(try fixture.installedVersion("GuardProbe"), "v2")
                    XCTAssertEqual(fixture.launchd.loaded, [HelperLayout.label])
                } else {
                    try fixture.transaction.remove()
                    XCTAssertFalse(fm.fileExists(atPath: fixture.directory))
                    XCTAssertTrue(fixture.launchd.loaded.isEmpty)
                }
                XCTAssertFalse(fm.fileExists(atPath: pending))
            }
        }
    }

    func testRemoveIsIdempotent() throws {
        try withFixture { fixture in
            try fixture.transaction.install()
            try fixture.transaction.remove()
            try fixture.transaction.remove()

            XCTAssertTrue(fixture.launchd.loaded.isEmpty)
            XCTAssertEqual(fixture.launchd.stopped, [HelperLayout.label])
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.plist))
        }
    }

    func testRejectsTamperedStagingPayloadWithoutChangingActiveInstall() throws {
        try withFixture { fixture in
            try fixture.transaction.install()
            let service = URL(fileURLWithPath: fixture.stage + "/GuardService")
            try Data("\(Bridge.service)\ntampered".utf8).write(to: service)

            XCTAssertThrowsError(try fixture.transaction.install())
            XCTAssertEqual(fixture.launchd.stopped, [])
            XCTAssertEqual(fixture.launchd.loaded, [HelperLayout.label])
            XCTAssertEqual(try fixture.installedVersion("GuardService"), "v1")
        }
    }

    func testRejectsSymlinksHardLinksAndWritableStagingFiles() throws {
        for unsafeFile in UnsafeFile.allCases {
            try withFixture { fixture in
                let original = fixture.stage + "/GuardProbe"
                let spare = fixture.stage + "/probe-sentinel"
                switch unsafeFile {
                case .symbolicLink:
                    try FileManager.default.moveItem(atPath: original, toPath: spare)
                    XCTAssertEqual(symlink(spare, original), 0)
                case .hardLink:
                    XCTAssertEqual(link(original, spare), 0)
                case .writable:
                    XCTAssertEqual(chmod(original, 0o775), 0)
                }

                XCTAssertThrowsError(try fixture.transaction.install(), "\(unsafeFile)")
                XCTAssertTrue(fixture.launchd.activatedVersions.isEmpty)
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory))
                XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.plist))
            }
        }
    }

    func testRejectsModifiedInstalledPlistWithoutStoppingJob() throws {
        try withFixture { fixture in
            try fixture.transaction.install()
            var changed = try fixture.readPlist()
            changed["Program"] = "/unexpected/GuardService"
            let data = try PropertyListSerialization.data(fromPropertyList: changed, format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: fixture.plist))

            XCTAssertThrowsError(try fixture.transaction.install())
            XCTAssertThrowsError(try fixture.transaction.remove())
            XCTAssertEqual(fixture.launchd.loaded, [HelperLayout.label])
            XCTAssertTrue(fixture.launchd.stopped.isEmpty)
            XCTAssertEqual((try fixture.readPlist())["Program"] as? String, "/unexpected/GuardService")
        }
    }

    func testLegacyConflictLeavesLegacyJobRunning() throws {
        try withFixture { fixture in
            let legacyLabel = "app.cola16.AudioGuard.service"
            fixture.launchd.loaded.insert(legacyLabel)

            XCTAssertThrowsError(try fixture.transaction.install())
            XCTAssertEqual(fixture.launchd.loaded, [legacyLabel])
            XCTAssertTrue(fixture.launchd.stopped.isEmpty)
            XCTAssertTrue(fixture.launchd.activatedVersions.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory))
        }
    }

    func testFailedFirstBootstrapRollsBackFiles() throws {
        try withFixture { fixture in
            fixture.launchd.failNextBootstrap = true

            XCTAssertThrowsError(try fixture.transaction.install())
            XCTAssertTrue(fixture.launchd.loaded.isEmpty)
            for path in [fixture.directory, fixture.directory + ".new", fixture.plist, fixture.plist + ".new"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: path), path)
            }
        }
    }

    func testFailedUpdateRestoresPreviousPayloadAndLoadedJob() throws {
        try withFixture { fixture in
            try fixture.transaction.install()
            try fixture.stagePayload(version: "v2")
            fixture.launchd.failNextBootstrap = true

            XCTAssertThrowsError(try fixture.transaction.install())
            XCTAssertEqual(fixture.launchd.loaded, [HelperLayout.label])
            XCTAssertEqual(fixture.launchd.activatedVersions, ["v1", "v1"])
            XCTAssertEqual(try fixture.installedVersion("GuardService"), "v1")
            XCTAssertEqual(try fixture.installedVersion("GuardProbe"), "v1")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory + ".old"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory + ".new"))
        }
    }

    func testUnexpectedFilesPreventAnyPayloadDeletionOrUpdate() throws {
        try withFixture { fixture in
            try fixture.transaction.install()
            let sentinel = fixture.directory + "/unknown"
            let bytes = Data("keep me".utf8)
            try bytes.write(to: URL(fileURLWithPath: sentinel))
            try fixture.stagePayload(version: "v2")

            XCTAssertThrowsError(try fixture.transaction.install())
            XCTAssertThrowsError(try fixture.transaction.remove())
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: sentinel)), bytes)
            XCTAssertEqual(try fixture.installedVersion("GuardService"), "v1")
            XCTAssertEqual(fixture.launchd.loaded, [HelperLayout.label])
            XCTAssertTrue(fixture.launchd.stopped.isEmpty)
        }
    }

    private enum UnsafeFile: CaseIterable { case symbolicLink, hardLink, writable }

    private func withFixture(_ body: (Fixture) throws -> Void) throws {
        var template = Array("/private/tmp/audioguard-transaction-XXXXXX".utf8CString)
        let root = try template.withUnsafeMutableBufferPointer { buffer in
            String(cString: try XCTUnwrap(mkdtemp(buffer.baseAddress)))
        }
        defer { try? FileManager.default.removeItem(atPath: root) }
        // macOS inherits /private/tmp's wheel group. Use the test account's
        // group for new children instead of relaxing installer owner checks.
        XCTAssertEqual(chown(root, getuid(), getgid()), 0)
        try body(Fixture(root: root))
    }

    private struct Fixture {
        let stage: String
        let directory: String
        let plist: String
        let launchd = MockLaunchControl()

        init(root: String) throws {
            stage = root + "/stage"
            directory = root + "/managed/Helper"
            plist = root + "/job.plist"
            try FileManager.default.createDirectory(atPath: stage, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try stagePayload(version: "v1")
        }

        var transaction: InstallTransaction {
            InstallTransaction(stage: stage, directory: directory, plist: plist, owner: getuid(),
                               group: getgid(), launchd: launchd, verify: Self.verify, requireSafeACL: { _ in })
        }

        func stagePayload(version: String) throws {
            for (name, id) in [
                ("GuardInstaller", Bridge.client + ".installer"),
                ("GuardService", Bridge.service),
                ("GuardProbe", Bridge.client + ".probe")
            ] {
                let path = stage + "/" + name
                try Data("\(id)\n\(version)".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
                XCTAssertEqual(chmod(path, 0o755), 0)
            }
        }

        func installedVersion(_ name: String) throws -> String {
            try Self.version(at: directory + "/" + name)
        }

        func readPlist() throws -> [String: Any] {
            try Self.decodePlist(plist)
        }

        static func decodePlist(_ path: String) throws -> [String: Any] {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let object = try PropertyListSerialization.propertyList(from: data, format: nil)
            return try XCTUnwrap(object as? [String: Any])
        }

        static func version(at path: String) throws -> String {
            let fields = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
            return String(try XCTUnwrap(fields.last))
        }

        private static func verify(_ path: String, _ expectedID: String) -> Bool {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
            let fields = text.split(separator: "\n")
            return fields.count == 2 && fields[0] == expectedID && ["v1", "v2"].contains(fields[1])
        }
    }

    private final class MockLaunchControl: LaunchControl {
        var loaded: Set<String> = []
        var stopped: [String] = []
        var activatedVersions: [String] = []
        var failNextBootstrap = false

        func isLoaded(_ label: String) throws -> Bool { loaded.contains(label) }

        func bootstrap(_ plist: String) throws {
            if failNextBootstrap {
                failNextBootstrap = false
                throw InstallError("Simulated bootstrap failure")
            }
            let contents = try Fixture.decodePlist(plist)
            let label = try XCTUnwrap(contents["Label"] as? String)
            let program = try XCTUnwrap(contents["Program"] as? String)
            activatedVersions.append(try Fixture.version(at: program))
            loaded.insert(label)
        }

        func bootout(_ label: String) throws {
            stopped.append(label)
            loaded.remove(label)
        }
    }
}
