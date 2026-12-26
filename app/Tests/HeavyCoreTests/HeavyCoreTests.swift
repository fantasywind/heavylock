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
    /// A 1 s timer whose ticks come a few milliseconds early or late still writes one row per 5 s, not per 6.
    func testRowsStayFiveSecondsApartWithAJitteryTimer() {
        var last = 1000.0, writes = 0
        for tick in 1...3000 {
            let now = 1000 + Double(tick) + (tick % 2 == 0 ? 0.03 : -0.03) - Double(tick % 7) * 0.002
            if Sampler.isDue(now, since: last, interval: 5) { last = now; writes += 1 }
        }
        XCTAssertEqual(writes, 600)
        XCTAssertFalse(Sampler.isDue(1004.2, since: 1000, interval: 5), "not a second early")
    }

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

    /// Two samplers on one state directory (heavyd stuck, app took over, heavyd recovers): only the lock holder writes.
    func testTwoSamplersNeverBothWriteSamples() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir); unsetenv("HEAVY_HOME"); unsetenv("HEAVY_CONFIG") }
        setenv("HEAVY_HOME", dir + "/state", 1)
        setenv("HEAVY_CONFIG", dir + "/none", 1)
        // one running job: this test process
        let holder = dir + "/state/holders/h-1"
        try FileManager.default.createDirectory(atPath: holder, withIntermediateDirectories: true)
        try "\(getpid())".write(toFile: holder + "/pid", atomically: true, encoding: .utf8)
        try "/tmp :: make test".write(toFile: holder + "/cmd", atomically: true, encoding: .utf8)

        let a = Sampler(), b = Sampler()
        for x in [a, b] { x.persistInterval = 0.3 }
        func rounds(_ n: Int, bFirst: Bool = false) {
            for _ in 0..<n { if bFirst { _ = b.tick(); _ = a.tick() } else { _ = a.tick(); _ = b.tick() }; Thread.sleep(forTimeInterval: 0.4) }
        }
        func samples() -> Double { a.db?.rows("SELECT COUNT(*) FROM samples").first?.first as? Double ?? -1 }
        func sumCpuSamples() -> Double { a.db?.rows("SELECT SUM(samples) FROM tasks").first?.first as? Double ?? -1 }

        rounds(5)
        XCTAssertTrue(a.isWriter)
        XCTAssertFalse(b.isWriter, "the second sampler must wait for the lock")
        XCTAssertEqual(b.persistCount, 0)
        XCTAssertGreaterThan(a.persistCount, 0)
        XCTAssertEqual(samples(), Double(a.persistCount), "one row per persist of the single writer")
        XCTAssertEqual(sumCpuSamples(), Double(a.persistCount), "tasks.samples counts each persist once")

        // the writer steps aside: the other takes over, still one writer at a time
        a.releaseWriterLock()
        let before = a.persistCount
        rounds(4, bFirst: true)
        XCTAssertTrue(b.isWriter)
        XCTAssertFalse(a.isWriter && b.isWriter)
        XCTAssertEqual(a.persistCount, before + 0, "the old writer wrote nothing after releasing")
        XCTAssertGreaterThan(b.persistCount, 0)
        XCTAssertEqual(samples(), Double(a.persistCount + b.persistCount))
    }

    /// A writer killed with SIGKILL cannot release anything; the kernel drops its flock, so another sampler takes over.
    func testWriterLockPassesOnAfterSigkill() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir); unsetenv("HEAVY_HOME"); unsetenv("HEAVY_CONFIG") }
        setenv("HEAVY_HOME", dir + "/state", 1)
        setenv("HEAVY_CONFIG", dir + "/none", 1)
        try FileManager.default.createDirectory(atPath: dir + "/state", withIntermediateDirectories: true)
        let lock = DaemonLink.samplerLockPath(dir + "/state")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-c", "import fcntl,sys,time;f=open(sys.argv[1],'w');fcntl.flock(f,fcntl.LOCK_EX);print('held',flush=True);time.sleep(60)", lock]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        _ = out.fileHandleForReading.availableData   // waits for "held"
        let sampler = Sampler()
        XCTAssertFalse(sampler.acquireWriterLock(), "held by the other process")
        kill(p.processIdentifier, SIGKILL)
        p.waitUntilExit()
        XCTAssertTrue(sampler.acquireWriterLock(), "the lock must pass on after SIGKILL")
    }
}
