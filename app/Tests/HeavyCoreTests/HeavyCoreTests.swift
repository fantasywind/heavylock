// SPDX-License-Identifier: MIT
import XCTest
@testable import HeavyCore

private func tempDir() throws -> String {
    let dir = NSTemporaryDirectory() + "heavycore-test-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

private func sampleSnapshot(now: Double) -> Snapshot {
    Snapshot(now: now, ncpu: 8, busy: 1.5, free: 60, limit: 6, cap: 4, min_free: 25, level: "ok", title: "Ready", detail: "4.5 cores free",
             memHog: nil, warn: false, oldest_wait: 0, warm_cores: 0, warm_secs: 10, warm_per_job: 2,
             machine: [[now, 1.5, 60, 0]], stats: Stats(starts: 1, fails: 0, wait_median: 2, wait_max: 2),
             wip: [Task(key: "1-2", pid: 1, project: "p", cmd: "make", cwd: "/x", since: now - 3, cpu: 10, rss: 2048, samples: [[now, 10, 2048]])],
             queue: [Waiting(pid: 9, project: "p", cmd: "make", cwd: "/x", since: now - 1)], usage: [])
}

final class ConfigTests: XCTestCase {
    func testStateFollowsHeavyHomeEnvironment() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/config"
        try "HOME=/from/file\nMAX=3\n".write(toFile: file, atomically: true, encoding: .utf8)
        setenv("HEAVY_CONFIG", file, 1)
        defer { unsetenv("HEAVY_CONFIG"); unsetenv("HEAVY_HOME") }
        XCTAssertEqual(HeavyConfig.load().state, "/from/file")
        setenv("HEAVY_HOME", dir + "/state", 1)
        XCTAssertEqual(HeavyConfig.load().state, dir + "/state")
        XCTAssertEqual(HeavyConfig.load().max, 3)
        setenv("HEAVY_MAX", "5", 1)
        defer { unsetenv("HEAVY_MAX") }
        XCTAssertEqual(HeavyConfig.load().max, 5)
    }
}

final class DaemonLinkTests: XCTestCase {
    func testSnapshotRoundTripWhileHeartbeatIsFresh() throws {
        let state = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: state) }
        let now = Date().timeIntervalSince1970
        XCTAssertNil(DaemonLink.snapshot(state: state, now: now), "no daemon yet")
        try DaemonLink.publish(state: state, snapshot: sampleSnapshot(now: now), version: "t")
        let got = try XCTUnwrap(DaemonLink.snapshot(state: state, now: now + 1))
        XCTAssertEqual(got.wip.first?.cmd, "make")
        XCTAssertEqual(got.queue.first?.pid, 9)
        XCTAssertEqual(got.machineRows.first?.busy, 1.5)
    }

    func testStaleHeartbeatMeansNoDaemon() throws {
        let state = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: state) }
        let now = Date().timeIntervalSince1970
        try DaemonLink.publish(state: state, snapshot: sampleSnapshot(now: now), version: "t")
        XCTAssertNil(DaemonLink.snapshot(state: state, now: now + DaemonLink.staleAfter + 1))
    }

    func testDeadPidMeansNoDaemon() throws {
        let state = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: state) }
        let now = Date().timeIntervalSince1970
        // a pid that cannot exist (above the kernel's pid limit)
        try DaemonLink.publish(state: state, snapshot: sampleSnapshot(now: now), pid: 99_999_999, version: "t")
        XCTAssertNil(DaemonLink.liveHeartbeat(state: state, now: now))
    }

    func testRetireRemovesOnlyOwnHeartbeat() throws {
        let state = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: state) }
        let now = Date().timeIntervalSince1970
        try DaemonLink.publish(state: state, snapshot: sampleSnapshot(now: now), pid: getpid(), version: "t")
        DaemonLink.retire(state: state, pid: getpid() + 1)
        XCTAssertNotNil(DaemonLink.heartbeat(state: state))
        DaemonLink.retire(state: state)
        XCTAssertNil(DaemonLink.heartbeat(state: state))
    }

    func testLockIsExclusive() throws {
        let state = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: state) }
        let first = try XCTUnwrap(DaemonLink.acquireLock(state: state))
        XCTAssertNil(DaemonLink.acquireLock(state: state), "second instance must not get the lock")
        close(first)
        let again = try XCTUnwrap(DaemonLink.acquireLock(state: state))
        close(again)
    }
}

final class SamplerTests: XCTestCase {
    func testReadOnlySamplerWritesNothingToStatsDb() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir); unsetenv("HEAVY_HOME"); unsetenv("HEAVY_CONFIG") }
        setenv("HEAVY_HOME", dir + "/state", 1)
        setenv("HEAVY_CONFIG", dir + "/none", 1)
        let sampler = Sampler()
        sampler.persistInterval = 0.5
        sampler.persists = false
        _ = sampler.tick()
        Thread.sleep(forTimeInterval: 1.1)
        let snap = sampler.tick()
        XCTAssertEqual(snap.ncpu, sampler.ncpu)
        XCTAssertEqual(sampler.state, dir + "/state")
        XCTAssertEqual(sampler.db?.rows("SELECT COUNT(*) FROM machine").first?.first as? Double, 0)
    }

    func testPersistingSamplerWritesMachineRows() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir); unsetenv("HEAVY_HOME"); unsetenv("HEAVY_CONFIG") }
        setenv("HEAVY_HOME", dir + "/state", 1)
        setenv("HEAVY_CONFIG", dir + "/none", 1)
        let sampler = Sampler()
        sampler.persistInterval = 0.5
        _ = sampler.tick()
        Thread.sleep(forTimeInterval: 1.1)
        _ = sampler.tick()
        XCTAssertGreaterThanOrEqual(sampler.db?.rows("SELECT COUNT(*) FROM machine").first?.first as? Double ?? 0, 1)
    }
}
