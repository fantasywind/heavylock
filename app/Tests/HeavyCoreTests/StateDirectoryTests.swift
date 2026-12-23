// SPDX-License-Identifier: MIT
import XCTest
@testable import HeavyCore

final class StateDirectoryTests: XCTestCase {
    private let root = NSTemporaryDirectory() + "heavycore-state-\(UUID().uuidString)"
    private let gate = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../bin/heavy").standardized.path

    override func tearDownWithError() throws { try? FileManager.default.removeItem(atPath: root) }

    private func mode(_ path: String) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? Int) ?? 0
    }

    private func heavy(_ state: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gate)
        process.arguments = ["true"]
        process.environment = ["HOME": root, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HEAVY_HOME": state,
                               "HEAVY_CONFIG": root + "/none", "HEAVY_TEST": "1", "HEAVY_TEST_BUSY": "0",
                               "HEAVY_TEST_PRESSURE": "1", "HEAVY_TEST_FREE": "90"]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    /// Everything the daemon does that can create the directory.
    private var daemonWriters: [(String, (String) throws -> Void)] {
        [("publish", { try DaemonLink.publish(state: $0, snapshot: Self.snapshot, version: "0.4.0") }),
         ("lock", { if let fd = DaemonLink.acquireLock(state: $0) { close(fd) } }),
         ("sampler", { state in
             setenv("HEAVY_HOME", state, 1); setenv("HEAVY_CONFIG", state + ".none", 1)
             defer { unsetenv("HEAVY_HOME"); unsetenv("HEAVY_CONFIG") }
             _ = Sampler()
         }),
         ("writer lock", { state in
             setenv("HEAVY_HOME", state, 1); setenv("HEAVY_CONFIG", state + ".none", 1)
             defer { unsetenv("HEAVY_HOME"); unsetenv("HEAVY_CONFIG") }
             let sampler = Sampler()
             try FileManager.default.removeItem(atPath: state)
             XCTAssertTrue(sampler.acquireWriterLock())
             sampler.releaseWriterLock()
         })]
    }

    private static let snapshot = Snapshot(
        now: 0, ncpu: 1, busy: 0, free: 0, limit: 1, cap: 1, min_free: 0, level: "idle", title: "", detail: "", memHog: nil,
        warn: false, oldest_wait: 0, warm_cores: 0, warm_secs: 0, warm_per_job: 0, machine: [],
        stats: Stats(starts: 0, fails: 0, wait_median: nil, wait_max: nil), wip: [], queue: [], usage: [], pressure: 1,
        swapUsed: 0, swapTotal: 0, diskFree: 0, thermal: 0)

    func testPrivateWhoeverComesFirst() throws {
        for (name, create) in daemonWriters {
            let state = root + "/daemon-" + name + "/state"
            try create(state)
            XCTAssertEqual(mode(state), 0o700, name)
            try heavy(state)
            XCTAssertEqual(mode(state), 0o700, name)
        }
        let state = root + "/gate/state"
        try heavy(state)
        XCTAssertEqual(mode(state), 0o700)
        for (name, create) in daemonWriters {
            try create(state)
            XCTAssertEqual(mode(state), 0o700, name)
        }
    }

    func testAWiderDirectoryIsNarrowedAndItsParentIsNot() throws {
        for (name, create) in daemonWriters + [("gate", { try self.heavy($0) })] {
            let parent = root + "/wide-" + name
            try FileManager.default.createDirectory(atPath: parent + "/state", withIntermediateDirectories: true)
            chmod(parent, 0o755)
            chmod(parent + "/state", 0o755)
            try create(parent + "/state")
            XCTAssertEqual(mode(parent + "/state"), 0o700, name)
            XCTAssertEqual(mode(parent), 0o755, name)
        }
    }
}
