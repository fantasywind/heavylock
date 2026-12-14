// Maps a heavyd snapshot to the protocol's status result.
// SPDX-License-Identifier: MIT
import Foundation
import HeavyCore
import LilasIPC

public enum HeavyItems {
    public static let metricNames = ["slots.used", "slots.total", "queue.length", "cpu.busy"]
    public static let itemKinds = ["heavy.job"]
    static let maxItems = 50

    /// "<project> <tool>": the tool name only, never its arguments (they may hold secrets).
    static func label(project: String, cmd: String) -> String {
        let tool = (cmd.split(separator: " ").first.map(String.init) ?? "job") as NSString
        let text = project.isEmpty ? tool.lastPathComponent : "\(project) \(tool.lastPathComponent)"
        return String(text.prefix(60))
    }

    public static func status(from snapshot: Snapshot?) -> StatusResult {
        guard let snapshot else { return StatusResult(health: .degraded, summary: "heavyd is starting") }
        let series = snapshot.machineRows.suffix(30).map { MetricPoint(ts: $0.ts, value: $0.busy) }
        let metrics = [
            Metric(name: "slots.used", value: Double(snapshot.wip.count), unit: "slots"),
            Metric(name: "slots.total", value: Double(snapshot.cap), unit: "slots"),
            Metric(name: "queue.length", value: Double(snapshot.queue.count), unit: "jobs"),
            Metric(name: "cpu.busy", value: snapshot.busy, unit: "cores", series: series.isEmpty ? nil : series),
        ]
        let running = snapshot.wip.map {
            Item(id: "run-\($0.pid)", title: label(project: $0.project, cmd: $0.cmd), state: "running")
        }
        let queued = snapshot.queue.map {
            Item(id: "queue-\($0.pid)", title: label(project: $0.project, cmd: $0.cmd), state: "queued",
                 badges: snapshot.now - $0.since > Double(QueueTimeoutDetector.defaultTimeoutSecs) ? ["late"] : [],
                 actions: ["heavy.job.bump", "heavy.job.cancel"])
        }
        let health: Health = snapshot.level == "late" ? .degraded : .ok
        return StatusResult(
            health: health, summary: "\(snapshot.wip.count)/\(snapshot.cap) running, \(snapshot.queue.count) queued",
            metrics: metrics, items: Array((running + queued).prefix(maxItems)))
    }
}
