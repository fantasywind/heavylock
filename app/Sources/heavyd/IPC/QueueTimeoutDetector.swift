// Turns "a job has waited too long in the queue" into one event per job.
// SPDX-License-Identifier: MIT
import Foundation
import HeavyCore
import LilasIPC

public final class QueueTimeoutDetector {
    public static let eventType = "heavy.queue.timeout"
    public static let defaultTimeoutSecs = 600

    private var announced: Set<Int> = []

    public init() {}

    /// Events for jobs that have waited longer than `timeout` seconds and were not announced before.
    /// A job that leaves the queue is forgotten, so a reused pid can be announced again.
    public func observe(_ snapshot: Snapshot, timeout: Int) -> [Event] {
        let waiting = Set(snapshot.queue.map(\.pid))
        announced.formIntersection(waiting)
        return snapshot.queue.sorted { $0.since < $1.since }.compactMap { job in
            let waited = snapshot.now - job.since
            guard waited > Double(timeout), !announced.contains(job.pid) else { return nil }
            announced.insert(job.pid)
            return Event(
                id: "queue-timeout-\(job.pid)-\(Int(job.since))", source: "heavy", type: Self.eventType, severity: .warning,
                title: "Heavy job is waiting",
                body: "\(HeavyItems.label(project: job.project, cmd: job.cmd)) has waited \(fmtDur(waited))",
                actions: ["heavy.job.bump"], ts: snapshot.now)
        }
    }
}
