// SPDX-License-Identifier: MIT
import Darwin
import Foundation
import LilasIPC
import LilasIPCServer
import XCTest
@testable import HeavyCore
@testable import HeavyIPC

private func tempDir(_ tag: String = "t") throws -> String {
    let dir = NSTemporaryDirectory() + "hv-\(tag)-\(UUID().uuidString.prefix(6))"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    return dir
}

private func snapshot(now: Double, running: Int = 1, queued: [(pid: Int, since: Double)] = [], cap: Int = 4, level: String = "ok") -> Snapshot {
    Snapshot(now: now, ncpu: 8, busy: 1.5, free: 60, limit: 6, cap: cap, min_free: 25, level: level, title: "t", detail: "d",
             memHog: nil, warn: false, oldest_wait: 0, warm_cores: 0, warm_secs: 10, warm_per_job: 2,
             machine: [[now, 1.5, 60, 0]], stats: Stats(starts: 0, fails: 0, wait_median: nil, wait_max: nil),
             wip: (0..<running).map { Task(key: "k\($0)", pid: 100 + $0, project: sentinel, cmd: "/usr/bin/make -j8 \(sentinel)", cwd: "/x", since: now - 5, cpu: 1, rss: 1, samples: []) },
             queue: queued.map { Waiting(pid: $0.pid, project: sentinel, cmd: "heavy make \(sentinel)", cwd: "/x", since: $0.since) }, usage: [])
}

private let sentinel = "SENTINEL-acme-9f3"

final class QueueTimeoutTests: XCTestCase {
    func testQueueTimeoutEmitsEvent() {
        let detector = QueueTimeoutDetector()
        let now = 10_000.0
        XCTAssertTrue(detector.observe(snapshot(now: now, queued: [(9, now - 100)]), timeout: 600).isEmpty, "not yet")
        let events = detector.observe(snapshot(now: now + 600, queued: [(9, now - 100)]), timeout: 600)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.type, "heavy.queue.timeout")
        XCTAssertEqual(events.first?.severity, .warning)
        XCTAssertEqual(events.first?.hasValidBody, true)
        XCTAssertFalse(String(decoding: try! JSONEncoder().encode(events), as: UTF8.self).contains(sentinel), "names stay out of events")
        XCTAssertTrue(detector.observe(snapshot(now: now + 700, queued: [(9, now - 100)]), timeout: 600).isEmpty, "once per job")
        _ = detector.observe(snapshot(now: now + 800), timeout: 600)
        XCTAssertEqual(detector.observe(snapshot(now: now + 2000, queued: [(9, now + 1000)]), timeout: 600).count, 1, "a reused pid announces again")
    }
}

final class StatusMappingTests: XCTestCase {
    func testLateBadgeFollowsTheConfiguredQueueTimeout() throws {
        let now = 5_000.0
        let waited = snapshot(now: now, queued: [(9, now - 30)])
        XCTAssertEqual(HeavyItems.status(from: waited).items.first { $0.id == "queue-9" }?.badges, [], "under the default limit")
        XCTAssertEqual(HeavyItems.status(from: waited, queueTimeoutSecs: 10).items.first { $0.id == "queue-9" }?.badges, ["late"])
    }

    func testStuckBadgeMarksOnlyRunningJobsPastTheLimit() throws {
        let now = 5_000.0
        let running = snapshot(now: now, running: 2, queued: [(9, now - 30)])   // each running job started 5 s ago
        func badges(_ stuckSecs: Int?) -> [String: [String]] {
            let status = stuckSecs.map { HeavyItems.status(from: running, stuckSecs: $0) } ?? HeavyItems.status(from: running)
            return Dictionary(uniqueKeysWithValues: status.items.map { ($0.id, $0.badges) })
        }
        XCTAssertEqual(badges(nil)["run-100"], [], "under the default two hours")
        XCTAssertEqual(badges(3)["run-100"], ["stuck"])
        XCTAssertEqual(badges(3)["run-101"], ["stuck"])
        XCTAssertEqual(badges(3)["queue-9"], [], "a queued job is never stuck")
        XCTAssertEqual(badges(0)["run-100"], [], "0 turns it off")
        XCTAssertEqual(HeavyConfig(values: [:], ncpu: 8).stuckSecs, 7200)
        XCTAssertEqual(HeavyConfig(values: ["STUCK_SECS": "0"], ncpu: 8).stuckSecs, 0)
    }

    func testStatusReportsSlotsAndQueue() throws {
        let now = 5_000.0
        let status = HeavyItems.status(from: snapshot(now: now, running: 2, queued: [(9, now - 700)], cap: 4, level: "late"))
        func metric(_ name: String) -> Double? { status.metrics.first { $0.name == name }?.value }
        XCTAssertEqual(metric("slots.used"), 2)
        XCTAssertEqual(metric("slots.total"), 4)
        XCTAssertEqual(metric("queue.length"), 1)
        XCTAssertEqual(status.health, .degraded)
        let queued = try XCTUnwrap(status.items.first { $0.id == "queue-9" })
        XCTAssertEqual(queued.actions, ["heavy.job.bump", "heavy.job.cancel"])
        XCTAssertEqual(queued.badges, ["late"])
        XCTAssertEqual(status.items.first { $0.id == "run-100" }?.title, "Running job")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(status), as: UTF8.self).contains(sentinel))
    }
}

final class ConfigProviderTests: XCTestCase {
    func testSetValidatesThenWritesTheConfigFile() throws {
        let dir = try tempDir("cfg")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        setenv("HEAVY_CONFIG", dir + "/config", 1)
        defer { unsetenv("HEAVY_CONFIG") }
        let provider = HeavyConfigProvider()
        XCTAssertEqual(try provider.get(keys: ["NOTIFY"])["NOTIFY"], .bool(true))
        let written = try provider.set(values: ["MAX": 3, "RESERVE_CORES": 2, "NOTIFY": false])
        XCTAssertEqual(written["MAX"], .number(3))
        XCTAssertEqual(try provider.get(keys: ["NOTIFY"])["NOTIFY"], .bool(false))
        XCTAssertThrowsError(try provider.set(values: ["MAX": 0]))
        XCTAssertEqual(try provider.get(keys: ["STUCK_SECS"])["STUCK_SECS"], .number(7200))
        XCTAssertEqual(try provider.set(values: ["STUCK_SECS": 0])["STUCK_SECS"], .number(0), "0 switches it off")
        XCTAssertEqual(try provider.set(values: ["STUCK_SECS": 3600])["STUCK_SECS"], .number(3600))
        XCTAssertThrowsError(try provider.set(values: ["STUCK_SECS": -1]))
        XCTAssertThrowsError(try provider.set(values: ["STUCK_SECS": "2h"]))
        XCTAssertThrowsError(try provider.set(values: ["MAX": 2.5]))
        XCTAssertThrowsError(try provider.set(values: ["MAX": "4"]))
        XCTAssertThrowsError(try provider.set(values: ["MIN_FREE_PCT": 10]), "not a key heavyd exposes")
        XCTAssertThrowsError(try provider.set(values: ["MAX": 5, "BOGUS": 1]))
        XCTAssertEqual(try provider.get(keys: ["MAX"])["MAX"], .number(3), "a rejected request changes nothing")
    }
}

final class QueueControlTests: XCTestCase {
    private func fixture(start: String? = "Mon Dec 15 10:00:00 2026", cmd: String? = "bash /opt/bin/heavy make", alive: Bool = true)
        throws -> (QueueControl, String, signalled: Box<[Int32]>) {
        let state = try tempDir("qc")
        try FileManager.default.createDirectory(atPath: state + "/queue", withIntermediateDirectories: true)
        let signalled = Box<[Int32]>([])
        let control = QueueControl(state: state, startTime: { _ in start }, commandLine: { _ in cmd },
                                   isAlive: { _ in alive }, signal: { pid in signalled.value.append(pid) })
        return (control, state, signalled)
    }

    final class Box<T>: @unchecked Sendable { var value: T; init(_ value: T) { self.value = value } }

    func testBumpWritesMarkerAndRejectsUnqueued() throws {
        let (control, state, _) = try fixture()
        defer { try? FileManager.default.removeItem(atPath: state) }
        XCTAssertThrowsError(try control.bump(pid: 4242))
        try "v2 x".write(toFile: state + "/queue/1700000000-0004242", atomically: true, encoding: .utf8)
        _ = try control.bump(pid: 4242)
        let markers = try FileManager.default.contentsOfDirectory(atPath: state + "/prio")
        XCTAssertEqual(markers.count, 1)
        XCTAssertTrue(markers[0].hasSuffix("-0004242"))
        try "old".write(toFile: state + "/queue/1700000001-0000077", atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try control.bump(pid: 4242), "an old-format ticket blocks bump, as in bin/heavy")
    }

    func testCancelSignalsOnlyWhenTicketMatchesTheProcess() throws {
        let heavy = try tempDir("bin") + "/heavy"
        FileManager.default.createFile(atPath: heavy, contents: Data("#!/bin/bash\n".utf8))
        defer { try? FileManager.default.removeItem(atPath: (heavy as NSString).deletingLastPathComponent) }
        let (control, state, signalled) = try fixture(cmd: "bash \(heavy) make")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let ticket = state + "/queue/1700000000-0000555"
        try "v2 Mon Dec 15 10:00:00 2026\n".write(toFile: ticket, atomically: true, encoding: .utf8)
        _ = try control.cancel(pid: 555)
        XCTAssertEqual(signalled.value, [555])
        XCTAssertFalse(FileManager.default.fileExists(atPath: ticket))

        try "v2 Tue Jan  1 00:00:00 2030\n".write(toFile: ticket, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try control.cancel(pid: 555), "start time differs: a reused pid is not signalled")
        XCTAssertEqual(signalled.value, [555])
    }

    func testCancelMatchesATicketThatKeepsTheTrailingBlanksOfLocalizedPs() throws {
        let heavy = try tempDir("bin") + "/heavy"
        FileManager.default.createFile(atPath: heavy, contents: Data("#!/bin/bash\n".utf8))
        defer { try? FileManager.default.removeItem(atPath: (heavy as NSString).deletingLastPathComponent) }
        let (control, state, signalled) = try fixture(start: "三 12月/16 21:19:57 2026", cmd: "bash \(heavy) make")
        defer { try? FileManager.default.removeItem(atPath: state) }
        try "v2 三 12月/16 21:19:57 2026  \n".write(toFile: state + "/queue/1700000000-0000557", atomically: true, encoding: .utf8)
        _ = try control.cancel(pid: 557)
        XCTAssertEqual(signalled.value, [557])
    }

    func testCancelOfNonHeavyProcessRemovesStaleTicketWithoutSignal() throws {
        let (control, state, signalled) = try fixture(cmd: "/usr/bin/vim notes")
        defer { try? FileManager.default.removeItem(atPath: state) }
        let ticket = state + "/queue/1700000000-0000556"
        try "v2 Mon Dec 15 10:00:00 2026\n".write(toFile: ticket, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try control.cancel(pid: 556))
        XCTAssertTrue(signalled.value.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ticket))
    }
}

final class ServiceIntegrationTests: XCTestCase {
    private func make() throws -> (HeavyIPCService, String) {
        let state = try tempDir("svc")
        setenv("HEAVY_CONFIG", state + "/config", 1)
        let service = HeavyIPCService(state: state, version: "t", config: HeavyConfig(values: [:], ncpu: 8),
                                      env: ["HEAVY_TEST": "1"])
        try service.start()
        return (service, state)
    }

    private func finish(_ service: HeavyIPCService, _ state: String) {
        service.stop()
        unsetenv("HEAVY_CONFIG")
        try? FileManager.default.removeItem(atPath: state)
    }

    func testSocketLivesInStateDirectoryWithOwnerOnlyModes() throws {
        let (service, state) = try make()
        defer { finish(service, state) }
        XCTAssertEqual(service.socketPath, state + "/heavyd.sock")
        var info = stat()
        XCTAssertEqual(stat(state, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        XCTAssertEqual(stat(service.socketPath, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
    }

    func testSocketOverrideIsIgnoredOutsideDevAndTest() {
        let env = ["HEAVY_IPC_SOCKET": "/tmp/evil.sock"]
        let dev = env.merging(["HEAVY_IPC_DEV": "1"]) { $1 }
        XCTAssertEqual(HeavyIPCService.socketPath(state: "/s", env: env, isDebug: true), "/s/heavyd.sock")
        XCTAssertEqual(HeavyIPCService.socketPath(state: "/s", env: dev, isDebug: true), "/tmp/evil.sock")
        XCTAssertEqual(HeavyIPCService.socketPath(state: "/s", env: dev, isDebug: false), "/s/heavyd.sock", "release ignores the env")
    }

    func testSameUserClientReadsCapabilitiesAndStatus() async throws {
        let (service, state) = try make()
        defer { finish(service, state) }
        service.ingest(snapshot(now: Date().timeIntervalSince1970, queued: [(9, Date().timeIntervalSince1970 - 5)]))
        let client = IPCClient(socketPath: service.socketPath, clientName: "test")
        let caps = try await client.capabilities()
        XCTAssertEqual(caps.methods, IPCProtocol.Method.all)
        XCTAssertEqual(Set(caps.metrics), ["slots.used", "slots.total", "queue.length", "cpu.busy"])
        XCTAssertEqual(caps.actions.first { $0.id == "heavy.job.cancel" }?.risk, .normal)
        XCTAssertEqual(caps.eventTypes, ["heavy.queue.timeout"])
        let status = try await client.status()
        XCTAssertEqual(status.metrics.first { $0.name == "slots.total" }?.value, 4)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(status), as: UTF8.self).contains(sentinel))
        let values = try await client.configGet().values
        XCTAssertEqual(values["MAX"], HeavyConfigProvider.read(HeavyConfig.load())["MAX"])
    }

    func testSameUserClientBumpsAndCancelRunsWithoutConfirm() async throws {
        let (service, state) = try make()
        defer { finish(service, state) }
        let client = IPCClient(socketPath: service.socketPath, clientName: "test")
        // pid 9 is not queued: the action runs and reports failure instead of throwing
        let bump = try await client.invoke(action: "heavy.job.bump", args: ["pid": 9])
        XCTAssertFalse(bump.ok)
        // cancel is a normal write (ADR 0114): no confirmation
        let cancel = try await client.invoke(action: "heavy.job.cancel", args: ["pid": 9])
        XCTAssertFalse(cancel.ok)
        let set = try await client.configSet(values: ["MAX": 3])
        XCTAssertEqual(set.values["MAX"], .number(3))
    }

    func testSubscriberReceivesQueueTimeoutEvent() async throws {
        let (service, state) = try make()
        defer { finish(service, state) }
        let client = IPCClient(socketPath: service.socketPath, clientName: "test")
        let subscription = try await client.subscribe(types: ["heavy.queue.timeout"])
        let now = Date().timeIntervalSince1970
        let emitted = service.ingest(snapshot(now: now, queued: [(9, now - 900)]))
        XCTAssertEqual(emitted.count, 1)
        var iterator = subscription.events.makeAsyncIterator()
        let event = await iterator.next()
        XCTAssertEqual(event?.type, "heavy.queue.timeout")
        // turned off: nothing is published
        _ = try HeavyConfigProvider().set(values: ["NOTIFY": false])
        XCTAssertTrue(service.ingest(snapshot(now: now, queued: [(10, now - 900)])).isEmpty)
    }
}
