// Maps a heavyd snapshot to the protocol's status result.
// SPDX-License-Identifier: MIT
import Foundation
import HeavyCore
import LilasIPC

public enum HeavyItems {
    public static let metricNames = ["slots.used", "slots.total", "queue.length", "cpu.busy"]
    public static let itemKinds = ["heavy.job"]
    static let maxItems = 50

    /// Titles are fixed text: project names, commands and paths never leave the daemon through IPC.
    /// A queued job carries the `late` badge once it waited longer than `queueTimeoutSecs`: the same limit
    /// `QueueTimeoutDetector` announces it at (`QUEUE_TIMEOUT_SECS`), so a client that reads only the status agrees with the event.
    /// A running job carries the `stuck` badge once it ran longer than `stuckSecs` (`STUCK_SECS`, 0 = off): the gate
    /// no longer counts it towards MIN and has told the user how to stop it.
    public static func status(
        from snapshot: Snapshot?, queueTimeoutSecs: Int = QueueTimeoutDetector.defaultTimeoutSecs,
        stuckSecs: Int = HeavyConfig.defaultStuckSecs
    ) -> StatusResult {
        guard let snapshot else { return StatusResult(health: .degraded, summary: "heavyd is starting") }
        let series = snapshot.machineRows.suffix(30).map { MetricPoint(ts: $0.ts, value: $0.busy) }
        let metrics = [
            Metric(name: "slots.used", value: Double(snapshot.wip.count), unit: "slots"),
            Metric(name: "slots.total", value: Double(snapshot.cap), unit: "slots"),
            Metric(name: "queue.length", value: Double(snapshot.queue.count), unit: "jobs"),
            Metric(name: "cpu.busy", value: snapshot.busy, unit: "cores", series: series.isEmpty ? nil : series),
        ]
        let running = snapshot.wip.map {
            Item(id: "run-\($0.pid)", title: "Running job", state: "running",
                 badges: stuckSecs > 0 && snapshot.now - $0.since > Double(stuckSecs) ? ["stuck"] : [])
        }
        let queued = snapshot.queue.map {
            Item(id: "queue-\($0.pid)", title: "Queued job", state: "queued",
                 badges: snapshot.now - $0.since > Double(queueTimeoutSecs) ? ["late"] : [],
                 actions: ["heavy.job.bump", "heavy.job.cancel"])
        }
        let health: Health = snapshot.level == "late" ? .degraded : .ok
        return StatusResult(
            health: health, summary: "\(snapshot.wip.count)/\(snapshot.cap) running, \(snapshot.queue.count) queued",
            metrics: metrics, items: Array((running + queued).prefix(maxItems)))
    }
}
