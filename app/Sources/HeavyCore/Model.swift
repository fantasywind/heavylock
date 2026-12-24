// Data passed from the sampler to the views (and from heavyd to the app), plus formatting helpers.
// SPDX-License-Identifier: MIT
import Foundation

public struct Machine {
    public let ts: Double, busy: Double, free: Double, queue: Double
}

public struct Task: Codable {
    public let key: String
    public let pid: Int
    public let project: String
    public let cmd: String
    public let cwd: String
    public let since: Double
    public let cpu: Double
    public let rss: Double
    public let samples: [[Double]]

    public init(key: String, pid: Int, project: String, cmd: String, cwd: String, since: Double, cpu: Double, rss: Double, samples: [[Double]]) {
        self.key = key; self.pid = pid; self.project = project; self.cmd = cmd; self.cwd = cwd
        self.since = since; self.cpu = cpu; self.rss = rss; self.samples = samples
    }
}

public struct Waiting: Codable {
    public let pid: Int, project: String, cmd: String, cwd: String, since: Double

    public init(pid: Int, project: String, cmd: String, cwd: String, since: Double) {
        self.pid = pid; self.project = project; self.cmd = cmd; self.cwd = cwd; self.since = since
    }
}

public struct Usage: Codable {
    public let project: String, core_hours: Double, peak_rss: Double, runs: Int, wait_total: Double, wait_max: Double, missed: Int

    public init(project: String, core_hours: Double, peak_rss: Double, runs: Int, wait_total: Double, wait_max: Double, missed: Int) {
        self.project = project; self.core_hours = core_hours; self.peak_rss = peak_rss; self.runs = runs
        self.wait_total = wait_total; self.wait_max = wait_max; self.missed = missed
    }
}

public struct Stats: Codable {
    public let starts: Int, fails: Int, wait_median: Double?, wait_max: Double?

    public init(starts: Int, fails: Int, wait_median: Double?, wait_max: Double?) {
        self.starts = starts; self.fails = fails; self.wait_median = wait_median; self.wait_max = wait_max
    }
}

public struct Snapshot: Codable {
    public let now: Double
    public let ncpu: Int
    public let busy: Double
    public let free: Double
    public let limit: Int
    public let cap: Int
    public let min_free: Int
    public let level: String
    public let title: String
    public let detail: String
    /// largest memory user while memory is the reason ("fseventsd 11.6 GB"), nil otherwise
    public let memHog: String?
    public let warn: Bool
    public let oldest_wait: Double
    public let warm_cores: Double
    public let warm_secs: Double
    public let warm_per_job: Double
    public let machine: [[Double]]
    public let stats: Stats
    public let wip: [Task]
    public let queue: [Waiting]
    public let usage: [Usage]
    // optional: a newer app must still read the file of an older heavyd
    public let pressure: Int?
    public let swap_used: Int?
    public let swap_total: Int?
    public let disk_free: Int?
    public let thermal: Int?
    public let cores_busy: [Double]?

    public init(now: Double, ncpu: Int, busy: Double, free: Double, limit: Int, cap: Int, min_free: Int,
                level: String, title: String, detail: String, memHog: String?, warn: Bool, oldest_wait: Double,
                warm_cores: Double, warm_secs: Double, warm_per_job: Double, machine: [[Double]], stats: Stats,
                wip: [Task], queue: [Waiting], usage: [Usage], pressure: Int? = nil, swapUsed: Int? = nil, swapTotal: Int? = nil,
                diskFree: Int? = nil, thermal: Int? = nil, coresBusy: [Double]? = nil) {
        self.now = now; self.ncpu = ncpu; self.busy = busy; self.free = free; self.limit = limit; self.cap = cap
        self.min_free = min_free; self.level = level; self.title = title; self.detail = detail; self.memHog = memHog
        self.warn = warn; self.oldest_wait = oldest_wait; self.warm_cores = warm_cores; self.warm_secs = warm_secs
        self.warm_per_job = warm_per_job; self.machine = machine; self.stats = stats; self.wip = wip
        self.queue = queue; self.usage = usage
        self.pressure = pressure; self.swap_used = swapUsed; self.swap_total = swapTotal; self.disk_free = diskFree; self.thermal = thermal
        cores_busy = coresBusy
    }

    public var machineRows: [Machine] { machine.map { Machine(ts: $0[0], busy: $0[1], free: $0[2], queue: $0[3]) } }
}

public func fmtDur(_ sec: Double) -> String {
    let s = Int(max(sec, 0))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return String(format: "%dm%02ds", s / 60, s % 60) }
    return String(format: "%dh%02dm", s / 3600, (s % 3600) / 60)
}

public func fmtMem(_ kb: Double) -> String {
    let mb = kb / 1024
    return mb >= 1024 ? String(format: "%.1f GB", mb / 1024) : String(format: "%.0f MB", mb)
}

public func niceMax(_ v: Double, _ step: Double) -> Double { max(step, (v / step).rounded(.up) * step) }
