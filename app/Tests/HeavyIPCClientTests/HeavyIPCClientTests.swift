// SPDX-License-Identifier: MIT
import Foundation
import LilasIPC
import LilasIPCServer
import XCTest
@testable import HeavyCore
@testable import HeavyIPC
@testable import HeavyIPCClient

private func tempDir() throws -> String {
    let dir = NSTemporaryDirectory() + "hc-\(UUID().uuidString.prefix(6))"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return dir
}

private func daemonSnapshot(now: Double, running: [Int], queued: [(Int, Double)], cap: Int = 4) -> Snapshot {
    Snapshot(now: now, ncpu: 8, busy: 2.5, free: 60, limit: 6, cap: cap, min_free: 25, level: "ok", title: "t", detail: "d",
             memHog: nil, warn: false, oldest_wait: 0, warm_cores: 0, warm_secs: 10, warm_per_job: 2,
             machine: [[now - 1, 2.0, 60, 0], [now, 2.5, 60, 0]], stats: Stats(starts: 0, fails: 0, wait_median: nil, wait_max: nil),
             wip: running.map { Task(key: "k\($0)", pid: $0, project: "p", cmd: "c", cwd: "/", since: now - 5, cpu: 1, rss: 1, samples: []) },
             queue: queued.map { Waiting(pid: $0.0, project: "p", cmd: "c", cwd: "/", since: $0.1) }, usage: [])
}

final class IPCMenuTests: XCTestCase {
    func testMenuNumbersMatchTheDaemonSnapshot() {
        let now = 10_000.0
        let status = HeavyItems.status(from: daemonSnapshot(now: now, running: [101, 102], queued: [(201, now - 30), (202, now - 20)]))
        let menu = IPCMenu.snapshot(from: status, now: now, ncpu: 8)
        XCTAssertEqual(menu.wip.map(\.pid), [101, 102])
        XCTAssertEqual(menu.queue.map(\.pid), [201, 202])
        XCTAssertEqual(menu.cap, 4)
        XCTAssertEqual(menu.busy, 2.5)
        XCTAssertEqual(menu.machine.count, 2)
        XCTAssertEqual(menu.level, "queued")
        XCTAssertTrue(menu.usage.isEmpty)
    }

    func testNumbersTheDaemonDoesNotShareAreMarkedUnknown() {
        let menu = IPCMenu.snapshot(from: HeavyItems.status(from: daemonSnapshot(now: 1, running: [1], queued: [])), now: 1, ncpu: 8)
        XCTAssertLessThan(menu.free, 0, "memory is not reported over IPC")
        XCTAssertTrue(menu.machineRows.allSatisfy { $0.free < 0 })
        XCTAssertLessThan(menu.stats.starts, 0)
        XCTAssertLessThan(menu.stats.fails, 0)
        XCTAssertEqual(menu.busy, 2.5, "values that are reported stay real")
    }

    func testLateBadgeMakesTheMenuLate() {
        let now = 10_000.0
        let status = HeavyItems.status(from: daemonSnapshot(now: now, running: [1], queued: [(9, now - 700)]))
        let menu = IPCMenu.snapshot(from: status, now: now, ncpu: 8)
        XCTAssertEqual(menu.level, "late")
        XCTAssertTrue(menu.warn)
    }

    func testIdleAndFullGate() {
        let idle = IPCMenu.snapshot(from: HeavyItems.status(from: daemonSnapshot(now: 1, running: [], queued: [])), now: 1, ncpu: 8)
        XCTAssertEqual(idle.level, "ok")
        let full = IPCMenu.snapshot(from: HeavyItems.status(from: daemonSnapshot(now: 1, running: [1, 2], queued: [], cap: 2)), now: 1, ncpu: 8)
        XCTAssertEqual(full.level, "busy")
    }

    func testStatusWithoutMetricsStillMapsItems() {
        let status = StatusResult(health: .ok, summary: "x", metrics: [], items: [Item(id: "run-7", title: "Running job", state: "running")])
        let menu = IPCMenu.snapshot(from: status, now: 5, ncpu: 4)
        XCTAssertEqual(menu.wip.map(\.pid), [7])
        XCTAssertGreaterThanOrEqual(menu.cap, 1)
    }

    func testItemIdsWithoutAPidAreIgnored() {
        XCTAssertNil(IPCMenu.pid(of: Item(id: "other-3", title: "", state: "")))
        XCTAssertNil(IPCMenu.pid(of: Item(id: "run-x", title: "", state: "")))
        XCTAssertEqual(IPCMenu.pid(of: Item(id: "queue-12", title: "", state: "")), 12)
    }

    func testPerJobNumbersAreUnknownNotZero() {
        let now = 10_000.0
        let menu = IPCMenu.snapshot(from: HeavyItems.status(from: daemonSnapshot(now: now, running: [1], queued: [(2, now - 50)])), now: now, ncpu: 8)
        XCTAssertLessThan(try XCTUnwrap(menu.wip.first).cpu, 0)
        XCTAssertLessThan(try XCTUnwrap(menu.wip.first).rss, 0)
        XCTAssertLessThan(try XCTUnwrap(menu.wip.first).since, 0, "IPC has no start time")
        XCTAssertLessThan(try XCTUnwrap(menu.queue.first).since, 0)
        XCTAssertTrue(menu.machineRows.allSatisfy { $0.queue < 0 }, "no queue history is invented")
        XCTAssertEqual(menu.machineRows.map(\.busy), [2.0, 2.5], "real CPU history stays")
    }

    func testOnlyAMissingDaemonFallsBackToTheOldPaths() {
        XCTAssertEqual(IPCMenu.source(after: .noDaemon, heartbeatLive: false, lastAt: nil), .legacy)
        XCTAssertEqual(IPCMenu.source(after: .noDaemon, heartbeatLive: true, lastAt: 5), .held(.unreachable(lastAt: 5)))
        XCTAssertEqual(IPCMenu.source(after: .untrustedServer, heartbeatLive: false, lastAt: 5), .held(.untrusted), "never the snapshot file")
        XCTAssertEqual(IPCMenu.source(after: .backoff, heartbeatLive: false, lastAt: 9), .held(.unreachable(lastAt: 9)))
        XCTAssertEqual(IPCMenu.source(after: .transport("x"), heartbeatLive: false, lastAt: nil), .held(.unreachable(lastAt: nil)))
    }

    func testPlaceholderShowsNoNumbers() {
        let menu = IPCMenu.placeholder(now: 1, ncpu: 8)
        XCTAssertEqual(menu.level, "pending")
        XCTAssertLessThan(menu.free, 0)
        XCTAssertLessThan(menu.busy, 0)
        XCTAssertTrue(menu.wip.isEmpty && menu.queue.isEmpty)
    }

    func testHintTexts() {
        XCTAssertFalse(IPCMenu.hintText(.unreachable(lastAt: nil)).isEmpty)
        XCTAssertTrue(IPCMenu.hintText(.unreachable(lastAt: 1_700_000_000)).contains(":"), "carries the time of the last data")
    }
}

final class BackoffTests: XCTestCase {
    func testDelayDoublesUpToTheCapAndResets() {
        var b = Backoff(base: 1, cap: 8)
        XCTAssertTrue(b.ready(at: 0))
        b.failed(at: 100); XCTAssertEqual(b.nextAttempt, 101)
        b.failed(at: 101); XCTAssertEqual(b.nextAttempt, 103)
        b.failed(at: 103); XCTAssertEqual(b.nextAttempt, 107)
        b.failed(at: 107); XCTAssertEqual(b.nextAttempt, 115)
        b.failed(at: 115); XCTAssertEqual(b.nextAttempt, 123, "capped at 8")
        XCTAssertFalse(b.ready(at: 120))
        XCTAssertTrue(b.ready(at: 123))
        b.succeeded()
        XCTAssertTrue(b.ready(at: 0))
        b.failed(at: 200); XCTAssertEqual(b.nextAttempt, 201)
    }
}

final class ServerTrustTests: XCTestCase {
    func testNobodyIsTrustedWithoutTeamIdOrDevMode() {
        XCTAssertNil(ServerTrust.verifier(config: [:], env: [:], isDebug: true).requirement)
        XCTAssertNil(ServerTrust.verifier(config: ["IPC_TEAM_ID": ""], env: [:], isDebug: true).requirement)
        XCTAssertEqual(ServerTrust.verifier(config: [:], env: ["HEAVY_IPC_DEV": "1"], isDebug: true).requirement, "identifier \"heavyd\"")
    }

    func testTeamIdPinsTheDeveloperChain() {
        let requirement = ServerTrust.verifier(config: ["IPC_TEAM_ID": "ABCDE12345"], env: [:], isDebug: false).requirement
        XCTAssertEqual(requirement, "anchor apple generic and identifier \"heavyd\" and certificate leaf[subject.OU] = \"ABCDE12345\"")
    }

    func testDevModeOnlyInDebugBuilds() {
        let env = ["HEAVY_IPC_DEV": "1"]
        XCTAssertTrue(ServerTrust.devMode(env: env, isDebug: true))
        XCTAssertFalse(ServerTrust.devMode(env: env, isDebug: false), "a release build ignores the env")
        XCTAssertNil(ServerTrust.verifier(config: [:], env: env, isDebug: false).requirement)
    }

    func testSocketPathOverrideNeedsTestOrDevMode() {
        XCTAssertEqual(ServerTrust.socketPath(state: "/s", env: [:], isDebug: true), "/s/heavyd.sock")
        XCTAssertEqual(ServerTrust.socketPath(state: "/s", env: ["HEAVY_IPC_SOCKET": "/x.sock"], isDebug: true), "/s/heavyd.sock")
        XCTAssertEqual(ServerTrust.socketPath(state: "/s", env: ["HEAVY_IPC_SOCKET": "/x.sock", "HEAVY_TEST": "1"], isDebug: false), "/x.sock")
        XCTAssertEqual(ServerTrust.socketPath(state: "/s", env: ["HEAVY_IPC_SOCKET": "/x.sock", "HEAVY_IPC_DEV": "1"], isDebug: false), "/s/heavyd.sock")
    }

    func testMissingAuditTokenIsNotTrusted() {
        XCTAssertFalse(ServerTrust.verifier(config: [:], env: ["HEAVY_IPC_DEV": "1"], isDebug: true).isTrusted(auditToken: nil))
    }
}

private struct AllowAll: PeerVerifier {
    func verify(_ evidence: PeerEvidence?) -> PeerVerification { .rejected("test") }
}

final class LinkTests: XCTestCase {
    func testNoSocketMeansNoDaemonAndNoDelay() async throws {
        let state = try tempDir()
        defer { try? FileManager.default.removeItem(atPath: state) }
        let link = HeavyIPCLink(state: state, config: [:], env: [:])
        for _ in 0..<3 {
            guard case .unavailable(.noDaemon) = await link.fetch() else { return XCTFail("expected noDaemon") }
        }
    }

    func testAnUnsignedServerIsRefusedThenBackedOff() async throws {
        let state = try tempDir()
        setenv("HEAVY_CONFIG", state + "/config", 1)
        defer { unsetenv("HEAVY_CONFIG"); try? FileManager.default.removeItem(atPath: state) }
        // a live server that is the test process itself: not signed as heavyd, so the client must not talk to it
        let service = HeavyIPCService(state: state, version: "t", config: HeavyConfig(values: [:], ncpu: 8),
                                      peerVerifier: AllowAll(), env: ["HEAVY_TEST": "1"])
        try service.start()
        defer { service.stop() }
        let link = HeavyIPCLink(state: state, config: [:], env: [:])
        guard case .unavailable(.untrustedServer) = await link.fetch(now: 1000) else { return XCTFail("expected untrustedServer") }
        guard case .unavailable(.backoff) = await link.fetch(now: 1000.5) else { return XCTFail("expected backoff") }
        guard case .unavailable(.untrustedServer) = await link.fetch(now: 1002) else { return XCTFail("expected a second try after the delay") }
    }

    func testUntrustedServerIsRefusedByTheClientBeforeAnyRequest() async throws {
        let state = try tempDir()
        setenv("HEAVY_CONFIG", state + "/config", 1)
        defer { unsetenv("HEAVY_CONFIG"); try? FileManager.default.removeItem(atPath: state) }
        let service = HeavyIPCService(state: state, version: "t", config: HeavyConfig(values: [:], ncpu: 8),
                                      peerVerifier: AllowAll(), env: ["HEAVY_TEST": "1"])
        try service.start()
        defer { service.stop() }
        let client = IPCClient(socketPath: service.socketPath, clientName: "t", timeoutMs: 2000,
                               serverVerifier: ServerTrust.verifier(config: [:], env: [:], isDebug: false))
        do { _ = try await client.status(); XCTFail("must refuse") } catch {
            XCTAssertEqual(error as? IPCError, .unavailable(.untrustedServer))
        }
    }

    func testFailureMapping() {
        XCTAssertEqual(HeavyIPCLink.failure(IPCError.unavailable(.noSocket)), .noDaemon)
        XCTAssertEqual(HeavyIPCLink.failure(IPCError.unavailable(.refused)), .noDaemon)
        XCTAssertEqual(HeavyIPCLink.failure(IPCError.unavailable(.untrustedServer)), .untrustedServer)
        XCTAssertEqual(HeavyIPCLink.failure(IPCError.timedOut(afterMs: 1)), .transport("timedOut(afterMs: 1)"))
    }
}
