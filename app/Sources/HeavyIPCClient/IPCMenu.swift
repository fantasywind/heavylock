// Pure mapping from heavyd's IPC status to the menu model the app draws. No I/O and no clock of its own.
// SPDX-License-Identifier: MIT
import Foundation
import HeavyCore
import LilasIPC

/// When the app first saw each job. IPC items carry no start time (project names, commands and paths stay in
/// the daemon), so waiting and running times count from the first status that listed the job.
public struct FirstSeen: Equatable {
    private var times: [String: Double] = [:]

    public init() {}

    /// The first-seen time of `id`; jobs absent from `ids` are forgotten so a reused pid starts over.
    public mutating func observe(ids: [String], now: Double) {
        times = times.filter { ids.contains($0.key) }
        for id in ids where times[id] == nil { times[id] = now }
    }

    public func time(_ id: String, fallback: Double) -> Double { times[id] ?? fallback }
}

/// What the footer hint says when the app is not talking to heavyd.
public enum DaemonHint: Equatable {
    case install
    case untrusted
}

public enum IPCMenu {
    public static let runningPrefix = "run-"
    public static let queuedPrefix = "queue-"
    /// Marks a number the daemon does not share over IPC; the views show "—" for it
    public static let unknown: Double = -1
    public static let lateBadge = "late"
    /// Same threshold as the sampler: a job that waited longer is "late"
    public static let lateAfter: Double = 600

    public static func metric(_ status: StatusResult, _ name: String) -> Metric? {
        status.metrics.first { $0.name == name }
    }

    /// The pid inside an item id such as `run-123` or `queue-123`.
    public static func pid(of item: Item) -> Int? {
        for prefix in [runningPrefix, queuedPrefix] where item.id.hasPrefix(prefix) {
            return Int(item.id.dropFirst(prefix.count))
        }
        return nil
    }

    /// Snapshot for the existing menu views. Fields the daemon does not share over IPC (project, command, folder,
    /// per-job CPU and memory, the 24-hour usage list) stay empty, so the views show the counts and the gate state.
    public static func snapshot(from status: StatusResult, now: Double, ncpu: Int, firstSeen: inout FirstSeen) -> Snapshot {
        let running = status.items.filter { $0.id.hasPrefix(runningPrefix) }
        let queued = status.items.filter { $0.id.hasPrefix(queuedPrefix) }
        firstSeen.observe(ids: (running + queued).map(\.id), now: now)

        let used = metric(status, "slots.used").map { Int($0.value) } ?? running.count
        let cap = max(metric(status, "slots.total").map { Int($0.value) } ?? 0, used, 1)
        let busyCores = metric(status, "cpu.busy")?.value ?? 0
        let series = metric(status, "cpu.busy")?.series ?? []
        let machine = series.map { [$0.ts, $0.value, unknown, 0] }

        let jobs: [(Int, Double)] = queued.compactMap { item in
            pid(of: item).map { ($0, firstSeen.time(item.id, fallback: now)) }
        }
        let late = queued.contains { $0.badges.contains(lateBadge) }
        let oldest = jobs.map { now - $0.1 }.max() ?? 0
        let (level, title, detail): (String, String, String)
        switch (queued.isEmpty, used >= cap) {
        case (false, _): (level, title, detail) = late ? ("late", L("Waiting too long"), L("At the concurrency limit")) : ("queued", L("Queued"), L("At the concurrency limit"))
        case (true, true): (level, title, detail) = ("busy", L("New jobs will queue"), L("At the concurrency limit"))
        default: (level, title, detail) = ("ok", L("Ready"), LF("%.1f cores free", max(Double(ncpu) - busyCores, 0)))
        }
        let tasks = running.compactMap { item -> Task? in
            guard let pid = pid(of: item) else { return nil }
            return Task(key: item.id, pid: pid, project: "pid \(pid)", cmd: "", cwd: "",
                        since: firstSeen.time(item.id, fallback: now), cpu: 0, rss: 0, samples: [])
        }
        let waiting = jobs.map { Waiting(pid: $0.0, project: "pid \($0.0)", cmd: "", cwd: "", since: $0.1) }
        return Snapshot(
            now: now, ncpu: ncpu, busy: busyCores, free: unknown, limit: max(ncpu - 1, 1), cap: cap, min_free: 0,
            level: level, title: title, detail: detail, memHog: nil, warn: late, oldest_wait: oldest,
            warm_cores: 0, warm_secs: 0, warm_per_job: 1, machine: machine,
            stats: Stats(starts: Int(unknown), fails: Int(unknown), wait_median: nil, wait_max: nil),
            wip: tasks, queue: waiting, usage: [])
    }

    /// Footer hint: only when neither IPC nor an older daemon's heartbeat is feeding the app.
    public static func hint(for reason: LinkFailure?, heartbeatLive: Bool) -> DaemonHint? {
        guard let reason, !heartbeatLive else { return nil }
        switch reason {
        case .noDaemon: return .install
        case .untrustedServer: return .untrusted
        case .transport, .backoff: return nil
        }
    }

    public static func hintText(_ hint: DaemonHint) -> String {
        switch hint {
        case .install: return L("heavyd is not installed. Run heavy daemon install")
        case .untrusted: return L("heavyd could not be verified")
        }
    }

    /// Machine-readable view of what the menu shows, for `HeavyLock --probe`.
    public static func probe(_ snapshot: Snapshot, source: String) -> [String: Any] {
        [
            "source": source,
            "cap": snapshot.cap,
            "running": snapshot.wip.map(\.pid).sorted(),
            "queued": snapshot.queue.map(\.pid).sorted(),
            "level": snapshot.level,
        ]
    }
}

/// Why IPC is not in use right now.
public enum LinkFailure: Equatable {
    /// No socket, or nothing listens on it
    case noDaemon
    /// Something answers on the socket but is not the signed heavyd
    case untrustedServer
    /// Connected but the exchange failed (timeout, protocol, closed early)
    case transport(String)
    /// Waiting out the reconnect delay
    case backoff
}

/// Reconnect delay: doubles after each failure up to a cap, resets on success.
public struct Backoff: Equatable {
    public let base: Double
    public let cap: Double
    public private(set) var failures = 0
    public private(set) var nextAttempt: Double = 0

    public init(base: Double = 1, cap: Double = 30) { self.base = base; self.cap = cap }

    public var delay: Double { failures == 0 ? 0 : min(base * pow(2, Double(failures - 1)), cap) }

    public func ready(at now: Double) -> Bool { now >= nextAttempt }

    public mutating func failed(at now: Double) {
        failures += 1
        nextAttempt = now + delay
    }

    public mutating func succeeded() { failures = 0; nextAttempt = 0 }
}
