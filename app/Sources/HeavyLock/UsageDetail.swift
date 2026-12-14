// 24-hour detail of one project: jobs on a timeline, machine load, most frequent commands.
// SPDX-License-Identifier: MIT
import HeavyCore
import Foundation

struct UsageJob {
    let start: Double
    let end: Double
    let wait: Double
    let rc: Int?
    let running: Bool
    let cmd: String
    let peakCpu: Double   // CPU %, 100 = one core
    let peakRss: Double   // KB
    let coreHours: Double

    /// Stopped by a signal (130 / 143) or ended without a run time in the log
    var interrupted: Bool { !running && (rc == nil || rc == 130 || rc == 143) }
    var failed: Bool { !running && !interrupted && rc != 0 }
}

struct CmdGroup {
    let prefix: String
    let runs: Int
    let coreHours: Double
    let avgDuration: Double
    let fails: Int
}

struct UsageDetail {
    static let window: Double = 86400
    static let buckets = 96
    static let maxLanes = 6

    let project: String
    let now: Double
    let jobs: [UsageJob]        // sorted by start
    let lanes: [Int]            // swim lane of each job
    let cores: [Double]         // 96 buckets of 15 minutes: this project's average CPU use, in cores
    let machine: [Double]       // same buckets: the whole machine's average busy cores
    let ncpu: Int
    let axisMax: Double         // shared vertical scale of `cores` and `machine`, in cores
    let groups: [CmdGroup]
    let coreHours: Double
    let peakRss: Double
    let avgWait: Double
    let maxWait: Double
    var queryMs: Double = 0

    /// Index of the 15-minute bucket containing time `t`
    func bucket(of t: Double) -> Int { min(Self.buckets - 1, max(0, Int((t - (now - Self.window)) / 900))) }
    /// Number of jobs started inside bucket `b`
    func jobCount(bucket b: Int) -> Int { jobs.filter { bucket(of: $0.start) == b }.count }

    /// Derive lanes, groups and totals from raw jobs. `minSpan` is the shortest drawn segment in seconds, so
    /// segments that are drawn at least that wide never overlap inside a lane.
    static func make(project: String, now: Double, jobs raw: [UsageJob], cores: [Double], machine: [Double], ncpu: Int, minSpan: Double) -> UsageDetail {
        let jobs = raw.sorted { $0.start < $1.start }
        let lanes = jobs.reduce(into: (ends: [Double](), out: [Int]())) { acc, j in
            let visualEnd = max(j.end, j.start + minSpan)
            if let free = acc.ends.firstIndex(where: { $0 <= j.start }) {
                acc.ends[free] = visualEnd; acc.out.append(free)
            } else if acc.ends.count < maxLanes {
                acc.ends.append(visualEnd); acc.out.append(acc.ends.count - 1)
            } else {
                acc.ends[maxLanes - 1] = min(acc.ends[maxLanes - 1], visualEnd); acc.out.append(maxLanes - 1)
            }
        }.out
        let byPrefix = Dictionary(grouping: jobs) { commandPrefix($0.cmd) }
        let groups = byPrefix.map { prefix, js in
            CmdGroup(prefix: prefix, runs: js.count, coreHours: js.map(\.coreHours).reduce(0, +),
                     avgDuration: js.map { $0.end - $0.start }.reduce(0, +) / Double(js.count), fails: js.filter(\.failed).count)
        }.sorted { ($0.runs, $0.coreHours) != ($1.runs, $1.coreHours) ? ($0.runs, $0.coreHours) > ($1.runs, $1.coreHours) : $0.prefix < $1.prefix }
        let waits = jobs.map(\.wait)
        let peak = max(cores.max() ?? 0, machine.max() ?? 0)
        let axisMax = niceMax(peak, peak > 16 ? 4 : (peak > 8 ? 2 : 1))
        return UsageDetail(project: project, now: now, jobs: jobs, lanes: lanes, cores: cores, machine: machine, ncpu: ncpu, axisMax: axisMax, groups: Array(groups.prefix(5)),
                           coreHours: jobs.map(\.coreHours).reduce(0, +), peakRss: jobs.map(\.peakRss).max() ?? 0,
                           avgWait: waits.isEmpty ? 0 : waits.reduce(0, +) / Double(waits.count), maxWait: waits.max() ?? 0)
    }
}

/// Group key for a command line: the tool plus its subcommand ("pnpm test", "git push"), with launchers
/// (fnm exec, npx, pnpm exec, env, time ...) and environment assignments removed.
func commandPrefix(_ cmd: String) -> String {
    func base(_ s: String) -> String { (s as NSString).lastPathComponent }
    func isFlag(_ s: String) -> Bool { s.hasPrefix("-") }
    let launchers: Set<String> = ["npx", "bunx", "env", "time", "nice", "caffeinate", "command", "exec"]
    let interpreters: Set<String> = ["node", "bash", "sh", "zsh", "ruby", "deno", "bun", "python", "python3"]
    let valueFlags: Set<String> = ["--filter", "-F", "-C", "--dir", "--cwd", "--prefix", "--workspace", "-w", "-u"]
    func dropFlags(_ t: [String]) -> [String] {
        var out = t
        while let f = out.first, isFlag(f) {
            out.removeFirst()
            if valueFlags.contains(f), !out.isEmpty { out.removeFirst() }
        }
        return out
    }
    func dropAssignments(_ t: [String]) -> [String] {
        Array(t.drop { $0.range(of: #"^[A-Za-z_][A-Za-z0-9_]*="#, options: .regularExpression) != nil })
    }
    var t = dropAssignments(cmd.split(separator: " ").map(String.init))
    var again = true
    while again, let f = t.first {
        again = false
        t = dropAssignments(t)
        let b = base(f)
        if b == "fnm", t.dropFirst().first == "exec" {
            t = dropFlags(Array(t.dropFirst(2))); again = true
        } else if launchers.contains(b) {
            t = dropFlags(Array(t.dropFirst())); again = true
        } else if ["pnpm", "npm", "yarn"].contains(b) {
            let rest = dropFlags(Array(t.dropFirst()))
            if let sub = rest.first, sub == "exec" || sub == "dlx" { t = dropFlags(Array(rest.dropFirst())); again = true }
        }
    }
    guard let first = t.first else { return cmd.isEmpty ? "?" : String(cmd.prefix(28)) }
    let tool = base(first)
    let rest = ["pnpm", "npm", "yarn"].contains(tool) ? dropFlags(Array(t.dropFirst())) : Array(t.dropFirst())
    let label: String
    if interpreters.contains(tool) || tool.hasPrefix("python") {
        let script = rest.first { !isFlag($0) && ($0.contains("/") || $0.contains(".")) }
        label = script.map { "\(tool) \(base($0))" } ?? tool
    } else if let sub = rest.first, sub.range(of: #"^[A-Za-z][A-Za-z0-9:_-]*$"#, options: .regularExpression) != nil {
        label = "\(tool) \(sub)"
    } else {
        label = tool
    }
    return label.count > 28 ? String(label.prefix(27)) + "…" : label
}

extension Sampler {
    /// 24-hour detail of one project (the same grouping as the usage row: worktrees merge into their repository).
    /// Reads stats.db only; call on the sampler's queue.
    func usageDetail(project: String, now: Double, ncpu: Int, minSpan: Double) -> UsageDetail {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let db else { return .make(project: project, now: now, jobs: [], cores: [], machine: [], ncpu: ncpu, minSpan: minSpan) }
        let day = now - UsageDetail.window
        let tasks = db.rows("SELECT key, pid, started, ended, project, cmd FROM tasks WHERE ended >= ? OR ended IS NULL", [day])
            .filter { baseProject($0[4] as? String ?? "") == project }
        let rawNames = Set(tasks.compactMap { $0[4] as? String })
        let marks = Array(repeating: "?", count: rawNames.count).joined(separator: ",")
        // CPU and memory per task inside the window, same sum as the usage row (5 s samples)
        let statRows: [[Any?]] = rawNames.isEmpty ? [] : db.rows(
            "SELECT s.key, CAST((s.ts - ?) / 900 AS INTEGER), SUM(s.cpu), MAX(s.cpu), MAX(s.rss) FROM samples s JOIN tasks t ON t.key = s.key WHERE s.ts >= ? AND t.project IN (\(marks)) GROUP BY s.key, 2",
            [day, day] + rawNames.sorted())
        let stat: [String: (cpuSum: Double, cpuMax: Double, rss: Double)] = statRows.reduce(into: [:]) { acc, r in
            guard let key = r[0] as? String else { return }
            let p = acc[key] ?? (0, 0, 0)
            acc[key] = (p.cpuSum + (r[2] as? Double ?? 0), max(p.cpuMax, r[3] as? Double ?? 0), max(p.rss, r[4] as? Double ?? 0))
        }
        // This project's CPU per bucket: sum of 5 s samples (cpu % of one core) over 900 s
        let used: [Int: Double] = statRows.reduce(into: [:]) { acc, r in
            if let b = r[1] as? Double { acc[Int(b), default: 0] += r[2] as? Double ?? 0 }
        }
        // Start / end events carry wait and rc and also cover jobs shorter than one 5 s sample, which have no task row.
        // The usage row counts start events by working directory, so jobs are built from them (same definition);
        // a task pairs with its start event by pid and a timestamp within 10 s.
        struct Ev { let ts: Double; let pid: Int; let isStart: Bool; let wait: Double?; let rc: Int?; let cwd: String; let cmd: String }
        let evRows: [[Any?]] = db.rows("SELECT ts, kind, pid, wait, rc, cwd, cmd FROM events WHERE kind IN ('start','end') AND ts >= ? ORDER BY ts", [day - 10])
        let all: [Ev] = evRows.compactMap { r in
            guard let ts = r[0] as? Double, let pid = r[2] as? Double else { return nil }
            return Ev(ts: ts, pid: Int(pid), isStart: r[1] as? String == "start", wait: r[3] as? Double, rc: (r[4] as? Double).map(Int.init),
                      cwd: r[5] as? String ?? "", cmd: r[6] as? String ?? "")
        }
        let starts = all.filter { $0.isStart && $0.ts >= day && baseProject(projectOf($0.cwd)) == project }
        let endsByPid: [Int: [Ev]] = Dictionary(grouping: all.filter { !$0.isStart }, by: \.pid)
        var taskRows = tasks.compactMap { r -> (key: String, pid: Int, started: Double, ended: Double?, cmd: String)? in
            guard let key = r[0] as? String, let pid = (r[1] as? Double).map(Int.init), let started = r[2] as? Double else { return nil }
            return (key, pid, started, r[3] as? Double, r[5] as? String ?? "")
        }
        func endEvent(_ pid: Int, from t: Double, until limit: Double) -> Ev? {
            endsByPid[pid]?.first { $0.ts >= t - 1 && $0.ts <= limit }
        }
        func job(start: Double, wait: Double, task: (key: String, pid: Int, started: Double, ended: Double?, cmd: String)?, ev: Ev?, pid: Int, cmd: String) -> UsageJob {
            let ended = task?.ended
            let endEv = endEvent(pid, from: start, until: (ended ?? now) + 10)
            let s = task.flatMap { stat[$0.key] }
            return UsageJob(start: start, end: endEv?.ts ?? ended ?? now, wait: wait, rc: endEv?.rc, running: task != nil ? (ended == nil && endEv == nil) : endEv == nil,
                            cmd: cmd, peakCpu: s?.cpuMax ?? 0, peakRss: s?.rss ?? 0, coreHours: (s?.cpuSum ?? 0) / 100 * 5 / 3600)
        }
        var jobs: [UsageJob] = starts.map { ev in
            let i = taskRows.firstIndex { $0.pid == ev.pid && abs($0.started - ev.ts) <= 10 }
            let task = i.map { taskRows.remove(at: $0) }
            return job(start: task?.started ?? ev.ts, wait: ev.wait ?? 0, task: task, ev: ev, pid: ev.pid, cmd: ev.cmd.isEmpty ? (task?.cmd ?? "") : ev.cmd)
        }
        // tasks without a start event in the log (log gaps)
        jobs += taskRows.map { t in job(start: t.started, wait: 0, task: t, ev: nil, pid: t.pid, cmd: t.cmd) }
        let loadRows: [[Any?]] = db.rows("SELECT CAST((ts - ?) / 900 AS INTEGER), AVG(busy) FROM machine WHERE ts >= ? GROUP BY 1", [day, day])
        let load: [Int: Double] = Dictionary(uniqueKeysWithValues: loadRows.compactMap { r in
            (r[0] as? Double).map { (Int($0), r[1] as? Double ?? 0) }
        })
        let machine = (0..<UsageDetail.buckets).map { max(0, load[$0] ?? 0) }
        let cores = (0..<UsageDetail.buckets).map { (used[$0] ?? 0) / 100 * 5 / 900 }
        var d = UsageDetail.make(project: project, now: now, jobs: jobs, cores: cores, machine: machine, ncpu: ncpu, minSpan: minSpan)
        d.queryMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        return d
    }
}
