// Data passed from the sampler to the views, plus formatting helpers.
// SPDX-License-Identifier: MIT
import Foundation

struct Machine { let ts: Double; let busy: Double; let free: Double; let queue: Double }

struct Task {
    let key: String
    let pid: Int
    let project: String
    let cmd: String
    let cwd: String
    let since: Double
    let cpu: Double
    let rss: Double
    let samples: [[Double]]
}

struct Waiting { let pid: Int; let project: String; let cmd: String; let cwd: String; let since: Double }
struct Usage { let project: String; let core_hours: Double; let peak_rss: Double; let runs: Int; let wait_total: Double; let wait_max: Double; let missed: Int }
struct Stats { let starts: Int; let fails: Int; let wait_median: Double?; let wait_max: Double? }

struct Snapshot {
    let now: Double
    let ncpu: Int
    let busy: Double
    let free: Double
    let limit: Int
    let cap: Int
    let min_free: Int
    let level: String
    let title: String
    let detail: String
    /// largest memory user while memory is the reason ("fseventsd 11.6 GB"), nil otherwise
    let memHog: String?
    let warn: Bool
    let oldest_wait: Double
    let warm_cores: Double
    let warm_secs: Double
    let warm_per_job: Double
    let machine: [[Double]]
    let stats: Stats
    let wip: [Task]
    let queue: [Waiting]
    let usage: [Usage]

    var machineRows: [Machine] { machine.map { Machine(ts: $0[0], busy: $0[1], free: $0[2], queue: $0[3]) } }
}

func fmtDur(_ sec: Double) -> String {
    let s = Int(max(sec, 0))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return String(format: "%dm%02ds", s / 60, s % 60) }
    return String(format: "%dh%02dm", s / 3600, (s % 3600) / 60)
}

func fmtMem(_ kb: Double) -> String {
    let mb = kb / 1024
    return mb >= 1024 ? String(format: "%.1f GB", mb / 1024) : String(format: "%.0f MB", mb)
}

func niceMax(_ v: Double, _ step: Double) -> Double { max(step, (v / step).rounded(.up) * step) }
