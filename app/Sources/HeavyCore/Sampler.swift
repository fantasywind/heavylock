// Sampler: reads gate state and per-job CPU / memory once a second with system APIs, and writes
// 5-second aggregates to SQLite (<state>/stats.db):
//   tasks        one row per job (see JobStore.swift), kept 90 days
//   samples      per-job 5 s average CPU and max memory, kept 7 days
//   machine      machine CPU / free memory / running / queued every 5 s, kept 7 days
//   machine_ext  memory pressure, swap, free disk space and thermal state of the same instants, kept 7 days
//   machine_hour the machine values of each hour (see HourlyRollup.swift), kept 90 days
//   events       start / end / hook events imported incrementally from heavy.log, kept 90 days
// Cleanup runs hourly, incremental vacuum daily.
// SPDX-License-Identifier: MIT
import Darwin
import Foundation
import SQLite3

// MARK: - SQLite

public final class DB {
    private var h: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init?(_ path: String) {
        let fresh = !FileManager.default.fileExists(atPath: path)
        guard sqlite3_open_v2(path, &h, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(h, 3000)
        if fresh { exec("PRAGMA auto_vacuum=INCREMENTAL") }
        exec("PRAGMA journal_mode=WAL")
        exec("PRAGMA synchronous=NORMAL")
    }
    deinit { sqlite3_close(h) }

    @discardableResult
    public func exec(_ sql: String) -> Bool { sqlite3_exec(h, sql, nil, nil, nil) == SQLITE_OK }

    private func prepare(_ sql: String, _ args: [Any?]) -> OpaquePointer? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK else { return nil }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case let v as Double: sqlite3_bind_double(st, idx, v)
            case let v as Int: sqlite3_bind_int64(st, idx, Int64(v))
            case let v as String: sqlite3_bind_text(st, idx, v, -1, DB.transient)
            default: sqlite3_bind_null(st, idx)
            }
        }
        return st
    }

    @discardableResult
    public func run(_ sql: String, _ args: [Any?] = []) -> Bool {
        guard let st = prepare(sql, args) else { return false }
        let code = sqlite3_step(st)
        sqlite3_finalize(st)
        return code == SQLITE_DONE || code == SQLITE_ROW
    }

    /// numeric columns as Double, text as String, NULL as nil
    public func rows(_ sql: String, _ args: [Any?] = []) -> [[Any?]] {
        guard let st = prepare(sql, args) else { return [] }
        defer { sqlite3_finalize(st) }
        var out: [[Any?]] = []
        while sqlite3_step(st) == SQLITE_ROW {
            out.append((0..<sqlite3_column_count(st)).map { c -> Any? in
                switch sqlite3_column_type(st, c) {
                case SQLITE_INTEGER, SQLITE_FLOAT: return sqlite3_column_double(st, c)
                case SQLITE_TEXT: return String(cString: sqlite3_column_text(st, c))
                default: return nil
                }
            })
        }
        return out
    }

    public func meta(_ k: String) -> String? { rows("SELECT v FROM meta WHERE k=?", [k]).first?.first as? String }
    public func setMeta(_ k: String, _ v: String) {
        run("INSERT INTO meta(k, v) VALUES(?, ?) ON CONFLICT(k) DO UPDATE SET v=excluded.v", [k, v])
    }
}

// MARK: - Helpers

public func regexGroups(_ pattern: String, _ s: String, options: NSRegularExpression.Options = []) -> [String?]? {
    guard let re = try? NSRegularExpression(pattern: pattern, options: options),
          let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
    return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } }
}

public func sysctlInt(_ name: String) -> Int? {
    var v: Int32 = 0
    var size = MemoryLayout<Int32>.size
    return sysctlbyname(name, &v, &size, nil, 0) == 0 ? Int(v) : nil
}

public func median(_ xs: [Double]) -> Double? {
    guard !xs.isEmpty else { return nil }
    let s = xs.sorted()
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

public func downsample(_ points: [[Double]], _ n: Int = 300) -> [[Double]] {
    guard points.count > n, let t0 = points.first?[0], let t1 = points.last?[0] else { return points }
    let span = max(t1 - t0, 1)
    var buckets: [Int: [Double]] = [:]
    for p in points {
        let i = min(n - 1, Int((p[0] - t0) / span * Double(n)))
        if let b = buckets[i], b[1] >= p[1] { continue }
        buckets[i] = p
    }
    return buckets.keys.sorted().map { buckets[$0]! }
}

/// Size, inode and modification time of a file with one `lstat`. `FileManager.attributesOfItem` costs far more and, for a
/// path, may first ask the system about its volume.
func fileInfo(_ path: String) -> (size: Int, inode: UInt64, mtime: Double)? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return (Int(info.st_size), UInt64(info.st_ino), Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
}

// MARK: - Sampling

struct ProcRow { let ppid: Int32; let start: UInt64; let cpuNs: Double; let rss: Double; var name: UInt64 = 0 }

struct Entry {
    let pid: Int
    let since: Double
    let cwd: String
    let cmd: String
    let cpu: Double   // CPU % of the whole process tree
    let rss: Double   // resident memory of the process tree, KB
    var key: String { "\(pid)-\(Int(since))" }
}

public final class Sampler {
    /// Off while heavyd is the sampler: the instance still reads live data but writes nothing to stats.db.
    public var persists = true
    /// seconds between database writes (tests shorten it)
    var persistInterval: Double = 5
    public private(set) var cfg = HeavyConfig.load()
    private var cfgMtime: Double = 0
    public var state: String { cfg.state }
    var holdDir: String { state + "/holders" }
    var queueDir: String { state + "/queue" }
    var logPath: String { state + "/heavy.log" }
    public let db: DB?
    public var ncpu: Int { cfg.ncpu }

    private let nsPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom)
    }()
    private var prevCpu: [Int32: (start: UInt64, ns: Double)] = [:]
    private var prevWall: Double = 0
    private var prevHost: [UInt64] = []
    private var busyEMA: Double?
    /// busy share (0…1) of each core over the last second
    private var coresBusy: [Double]?
    private var cwdCache: [Int32: String] = [:]
    private var argsCache: [Int32: String] = [:]
    private var argsBuffer: [UInt8] = []
    private var kindCache: [Int32: (start: UInt64, name: UInt64, kind: (kind: JobKind, strong: Bool)?)] = [:]
    /// CPU seconds per job and kind, not yet written
    private var kindSeconds: [String: [JobKind: Double]] = [:]

    // per-second data, in memory
    private var machineRing: [[Double]] = []          // ts, busy, free, queue; last 30 minutes
    private var taskRing: [String: [[Double]]] = [:]  // ts, cpu, rss; last hour
    // 5-second aggregates
    private var acc: [String: (entry: Entry, sumCpu: Double, n: Int, maxRss: Double)] = [:]
    private var machineAcc: (sum: Double, n: Int) = (0, 0)
    private var pressureMax = 0
    private var lastPersist: Double = 0
    private var lastRefresh: Double = 0
    private var schemaReady = false
    private var schemaRetryAt: Double = 0
    private var lastRollup: Double = 0
    private let disk = DiskSpace()
    // derived from the database, refreshed every 5 s
    private var cachedStats = Stats(starts: 0, fails: 0, wait_median: nil, wait_max: nil)
    private var cachedUsage: [Usage] = []
    private var machineHistory: [[Double]] = []
    private var taskHistory: [String: [[Double]]] = [:]

    public init() {
        let st = HeavyConfig.load().state
        try? StateDirectory.prepare(st)
        db = DB(st + "/stats.db")
        db?.exec("""
        CREATE TABLE IF NOT EXISTS tasks (
          key TEXT PRIMARY KEY, pid INTEGER, started REAL, ended REAL, cwd TEXT, project TEXT, cmd TEXT,
          samples INTEGER DEFAULT 0, peak_cpu REAL DEFAULT 0, sum_cpu REAL DEFAULT 0, peak_rss INTEGER DEFAULT 0,
          last_ts REAL);
        CREATE INDEX IF NOT EXISTS tasks_ended ON tasks(ended);
        CREATE TABLE IF NOT EXISTS samples (key TEXT, ts REAL, cpu REAL, rss INTEGER);
        CREATE INDEX IF NOT EXISTS samples_key_ts ON samples(key, ts);
        CREATE INDEX IF NOT EXISTS samples_ts ON samples(ts);
        CREATE TABLE IF NOT EXISTS machine (ts REAL PRIMARY KEY, busy REAL, free INTEGER, holders INTEGER, queue INTEGER);
        CREATE TABLE IF NOT EXISTS events (ts REAL, kind TEXT, pid INTEGER, wait INTEGER, run INTEGER, rc INTEGER, cwd TEXT, cmd TEXT);
        CREATE INDEX IF NOT EXISTS events_ts ON events(ts);
        CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT);
        """)
        if db?.meta("schema") == nil { db?.setMeta("schema", "1") }
    }

    // MARK: System reads

    /// The given processes and everything below `trees`, as far as they are the current user's (others are not readable;
    /// machine CPU comes from host ticks instead). Only the gate's jobs are looked at, not every process of the machine.
    static func processes(trees: [Int32], alone: [Int32], nsPerTick: Double) -> [Int32: ProcRow] {
        var out: [Int32: ProcRow] = [:]
        let size = Int32(MemoryLayout<proc_taskallinfo>.size)
        var info = proc_taskallinfo()
        func read(_ pid: Int32) -> Bool {
            guard pid > 0, proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &info, size) == size else { return false }
            out[pid] = ProcRow(ppid: Int32(info.pbsd.pbi_ppid), start: info.pbsd.pbi_start_tvsec,
                               cpuNs: Double(info.ptinfo.pti_total_user + info.ptinfo.pti_total_system) * nsPerTick,
                               rss: Double(info.ptinfo.pti_resident_size) / 1024,
                               // tells an `exec` apart, which keeps pid and start time
                               name: withUnsafeBytes(of: &info.pbsd.pbi_comm) { $0.load(as: UInt64.self) })
            return true
        }
        var stack = trees, walked = Set<Int32>()
        let children = stack.isEmpty ? [:] : childrenByParent()
        while let pid = stack.popLast() {
            // an unreadable process ends its branch
            guard walked.insert(pid).inserted, read(pid) else { continue }
            stack += children[pid] ?? []
        }
        for pid in alone where out[pid] == nil { _ = read(pid) }
        return out
    }

    /// Parent and child of every process from one call: asking the kernel for the children of one process at a time
    /// costs a scan of the whole process table each time.
    private static func childrenByParent() -> [Int32: [Int32]] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        let stride = MemoryLayout<kinfo_proc>.stride
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [:] }
        // room for the processes started between the two calls
        var table = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = table.count * stride
        guard sysctl(&mib, 3, &table, &size, nil, 0) == 0 else { return [:] }
        var children: [Int32: [Int32]] = [:]
        for entry in table.prefix(size / stride) where entry.kp_proc.p_pid > 0 {
            children[entry.kp_eproc.e_ppid, default: []].append(entry.kp_proc.p_pid)
        }
        return children
    }

    /// Busy cores across the machine (sum of non-idle tick ratios per core)
    private func hostBusy() -> Double? {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return nil }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride)) }
        let ticks = (0..<Int(infoCount)).map { UInt64(UInt32(bitPattern: info[$0])) }
        defer { prevHost = ticks }
        guard prevHost.count == ticks.count else { return nil }
        let states = Int(CPU_STATE_MAX)
        var busy = 0.0
        var cores = [Double](repeating: 0, count: Int(count))
        for c in 0..<Int(count) {
            let base = c * states
            let d: [UInt64] = (0..<states).map { (i: Int) -> UInt64 in ticks[base + i] &- prevHost[base + i] }
            let total: UInt64 = d.reduce(0, +)
            if total > 0 { cores[c] = Double(total - d[Int(CPU_STATE_IDLE)]) / Double(total) }
            busy += cores[c]
        }
        coresBusy = cores
        return busy
    }

    private func cwd(_ pid: Int32) -> String {
        if let c = cwdCache[pid] { return c }
        var vpi = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vpi, size) == size else { return "" }
        let path = withUnsafeBytes(of: &vpi.pvi_cdir.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        cwdCache[pid] = path
        return path
    }

    /// What a heavy process was asked to run, from its argv: "bash <path>/heavy [--] command...".
    static func command(of argv: [String]) -> String {
        guard let gate = argv.firstIndex(where: { $0.hasSuffix("/heavy") || $0.hasSuffix("heavy.sh") }) else {
            return Redactor.redact(argv.joined(separator: " ")).text
        }
        var rest = argv[(gate + 1)...]
        if rest.first == "--" { rest = rest.dropFirst() }
        return Redactor.redact(arguments: Array(rest))
    }

    /// the arguments of a process of the current user
    private func arguments(_ pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        if argsBuffer.isEmpty { argsBuffer = [UInt8](repeating: 0, count: 256 * 1024) }
        var size = argsBuffer.count
        guard sysctl(&mib, 3, &argsBuffer, &size, nil, 0) == 0, size > 4 else { return nil }
        let buf = argsBuffer
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = 4
        while i < size && buf[i] != 0 { i += 1 }
        while i < size && buf[i] == 0 { i += 1 }
        var parts: [String] = []
        while parts.count < argc && i < size {
            let s = i
            while i < size && buf[i] != 0 { i += 1 }
            parts.append(String(decoding: buf[s..<i], as: UTF8.self))
            i += 1
        }
        return parts
    }

    /// the command of a queued heavy, redacted while its arguments are still apart
    private func queuedCommand(_ pid: Int32) -> String {
        if let a = argsCache[pid] { return a }
        guard let parts = arguments(pid) else { return "" }
        let shown = Self.command(of: parts)
        argsCache[pid] = shown
        return shown
    }

    // MARK: What the jobs run

    /// The CPU seconds since the last sample, added to each job under the kind of the program that used them. A test
    /// runner or a type checker speaks for everything it starts; a compiler only while nothing above it says more.
    private func addKinds(_ holders: [(key: String, pid: Int32)], _ procs: [Int32: ProcRow], _ children: [Int32: [Int32]],
                          _ cpuSeconds: [Int32: Double]) {
        for (key, root) in holders {
            var stack: [(pid: Int32, strong: JobKind?, weak: JobKind?)] = [(root, nil, nil)]
            var seen = Set<Int32>()
            while let (pid, above, weakAbove) = stack.popLast() {
                guard seen.insert(pid).inserted, let p = procs[pid] else { continue }
                var strong = above, weak = weakAbove
                if strong == nil && pid != root, let own = kind(pid, p) {
                    if own.strong { strong = own.kind } else { weak = own.kind }
                }
                if let kind = strong ?? weak, let seconds = cpuSeconds[pid], seconds > 0 {
                    kindSeconds[key, default: [:]][kind, default: 0] += seconds
                }
                for child in children[pid] ?? [] { stack.append((child, strong, weak)) }
            }
        }
    }

    /// Read once per program: arguments are only looked at here and nothing of them is kept but the kind.
    private func kind(_ pid: Int32, _ p: ProcRow) -> (kind: JobKind, strong: Bool)? {
        if let known = kindCache[pid], known.start == p.start, known.name == p.name { return known.kind }
        let kind = arguments(pid).flatMap(JobKind.process)
        kindCache[pid] = (p.start, p.name, kind)
        return kind
    }

    /// Add what was seen to the jobs that have a row by now; a short job gets its row from the log in the same write.
    private func storeKinds(_ db: DB, live: Set<String>) {
        for (key, seconds) in kindSeconds {
            guard let row = db.rows("SELECT kind_cpu FROM tasks WHERE key=?", [key]).first else {
                if !live.contains(key) { kindSeconds[key] = nil }
                continue
            }
            var total = JobKind.decode(row[0] as? String)
            for (kind, more) in seconds { total[kind, default: 0] += more }
            db.run("UPDATE tasks SET kind_cpu=? WHERE key=?", [JobKind.encode(total), key])
            kindSeconds[key] = nil
        }
    }

    /// Reload the config file when it changes.
    public func reloadConfig() {
        let mtime = fileInfo(HeavyConfig.path)?.mtime ?? 0
        if mtime != cfgMtime { cfgMtime = mtime; cfg = HeavyConfig.load() }
    }

    private var projectCache: [String: String] = [:]

    /// Project label for a working directory: the git repository name (plus worktree), a Claude Code job name,
    /// or the folder name.
    public func projectOf(_ cwd: String) -> String {
        if let cached = projectCache[cwd] { return cached }
        let name = ProjectLabel.resolve(cwd)
        projectCache[cwd] = name
        return name
    }

    /// Forget the previous sample, for when sampling resumes after another process took over.
    public func resetBaseline() {
        prevCpu = [:]; prevWall = 0; prevHost = []; busyEMA = nil; coresBusy = nil
        kindSeconds = [:]
        acc = [:]; machineAcc = (0, 0); pressureMax = 0
    }

    // MARK: Writer lock

    /// stats.db has one writer at a time, across processes: whoever holds <state>/sampler.lock (flock).
    /// The lock is kept until released, so a stuck but living heavyd keeps its place and the app never writes
    /// alongside it (taking over by heartbeat alone would double-write `samples` once heavyd recovered).
    private var writerFd: Int32?
    var persistCount = 0

    public var isWriter: Bool { writerFd != nil }

    @discardableResult
    public func acquireWriterLock() -> Bool {
        if writerFd != nil { return true }
        try? StateDirectory.prepare(state)
        let fd = open(DaemonLink.samplerLockPath(state), O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return false }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return false }
        writerFd = fd
        return true
    }

    /// Give the writer role up (the app does this while heavyd samples, so heavyd can take it).
    public func releaseWriterLock() {
        guard let fd = writerFd else { return }
        close(fd)
        writerFd = nil
        schemaReady = false   // whoever writes next may be an older version: derive its jobs on return
        schemaRetryAt = 0
        lastRollup = 0
    }

    // MARK: One sample

    public func tick() -> Snapshot {
        let now = Date().timeIntervalSince1970
        reloadConfig()
        let fm = FileManager.default
        let holders: [(dir: String, pid: Int32)] = ((try? fm.contentsOfDirectory(atPath: holdDir)) ?? []).sorted().compactMap { name in
            let dir = holdDir + "/" + name
            guard let pidText = try? String(contentsOfFile: dir + "/pid", encoding: .utf8),
                  let pid = Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            return (dir, pid)
        }
        let tickets: [(ts: Double, pid: Int32)] = ((try? fm.contentsOfDirectory(atPath: queueDir)) ?? []).sorted().compactMap { name in
            let p = name.split(separator: "-")
            guard p.count == 2, let ts = Double(p[0]), let pid = Int32(p[1]) else { return nil }
            return (ts, pid)
        }
        let procs = Self.processes(trees: holders.map(\.pid), alone: tickets.map(\.pid), nsPerTick: nsPerTick)
        let dt = prevWall > 0 ? now - prevWall : 0
        var cpuPct: [Int32: Double] = [:]
        // what each process used since the last sample; a new one brings all it has used
        var cpuSeconds: [Int32: Double] = [:]
        for (pid, p) in procs {
            guard dt > 0 else { continue }
            if let prev = prevCpu[pid], prev.start == p.start {
                cpuPct[pid] = max(0, (p.cpuNs - prev.ns) / 1e9 / dt * 100)
                cpuSeconds[pid] = max(0, (p.cpuNs - prev.ns) / 1e9)
            } else {
                cpuSeconds[pid] = p.cpuNs / 1e9
                // process new since the last sample: estimate from its lifetime average
                cpuPct[pid] = p.cpuNs / 1e9 / max(now - Double(p.start), 1) * 100
            }
        }
        prevCpu = procs.mapValues { ($0.start, $0.cpuNs) }
        prevWall = now
        if let b = hostBusy() { busyEMA = busyEMA.map { $0 * 0.6 + b * 0.4 } ?? b }
        let busy = busyEMA ?? 0
        let free = Double(sysctlInt("kern.memorystatus_level") ?? 100)
        let pressure = Int(ProcessInfo.processInfo.environment["HEAVY_TEST_PRESSURE"] ?? "") ?? sysctlInt("kern.memorystatus_vm_pressure_level") ?? 1

        var children: [Int32: [Int32]] = [:]
        for (pid, p) in procs { children[p.ppid, default: []].append(pid) }
        func subtree(_ root: Int32) -> (Double, Double) {
            var stack = [root], cpu = 0.0, rss = 0.0
            while let pid = stack.popLast() {
                if let p = procs[pid] { cpu += cpuPct[pid] ?? 0; rss += p.rss }
                stack += children[pid] ?? []
            }
            return (cpu, rss)
        }

        let wip: [Entry] = holders.compactMap { dir, pid in
            guard procs[pid] != nil else { return nil }
            let line = (try? String(contentsOfFile: dir + "/cmd", encoding: .utf8)) ?? ""
            let parts = line.components(separatedBy: " :: ")
            let since = fileInfo(dir)?.mtime ?? now
            let (cpu, rss) = subtree(pid)
            return Entry(pid: Int(pid), since: since, cwd: parts.first ?? "",
                         // older versions of heavy wrote it as typed
                         cmd: Redactor.redact(parts.dropFirst().joined(separator: " :: ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)).text,
                         cpu: cpu, rss: rss)
        }.sorted { $0.since < $1.since }

        let queue: [Entry] = tickets.compactMap { ts, pid in
            guard procs[pid] != nil else { return nil }
            let cmd = queuedCommand(pid)
            return Entry(pid: Int(pid), since: ts, cwd: cwd(pid), cmd: cmd.replacingOccurrences(of: "\n", with: " "), cpu: 0, rss: 0)
        }
        let alive = Set(procs.keys)
        cwdCache = cwdCache.filter { alive.contains($0.key) }
        argsCache = argsCache.filter { alive.contains($0.key) }
        kindCache = kindCache.filter { alive.contains($0.key) }
        if persists && dt > 0 {
            addKinds(wip.map { ($0.key, Int32($0.pid)) }, procs, children, cpuSeconds)
        }
        if projectCache.count > 500 { projectCache = [:] }

        // per-second data (the first sample has no CPU delta yet, so it is skipped)
        guard dt > 0 else {
            if let db { lastPersist = now; refreshCache(db, now, liveKeys: wip.map(\.key)) }
            return snapshot(now, busy: busy, free: free, pressure: pressure, wip: wip, queue: queue)
        }
        machineRing.append([now, busy, free, Double(queue.count)])
        machineRing.removeAll { $0[0] < now - 1800 }
        let liveKeys = Set(wip.map(\.key))
        for e in wip { taskRing[e.key, default: []].append([now, e.cpu, e.rss]) }
        taskRing = taskRing.filter { liveKeys.contains($0.key) }.mapValues { r in r.filter { $0[0] >= now - 3600 } }
        for e in wip {
            let a = acc[e.key]
            acc[e.key] = (e, (a?.sumCpu ?? 0) + e.cpu, (a?.n ?? 0) + 1, max(a?.maxRss ?? 0, e.rss))
        }
        machineAcc = (machineAcc.sum + busy, machineAcc.n + 1)
        pressureMax = max(pressureMax, pressure)
        if Self.isDue(now, since: lastPersist, interval: persistInterval) {
            if persists && acquireWriterLock() {
                persist(now, wip: wip, free: free, queueCount: queue.count)
            } else if let db {
                lastPersist = now
                acc = [:]
                kindSeconds = [:]
                machineAcc = (0, 0)
                pressureMax = 0
                refreshIfDue(db, now, liveKeys: wip.map(\.key))
            }
        }

        return snapshot(now, busy: busy, free: free, pressure: pressure, wip: wip, queue: queue)
    }

    // MARK: 5-second persistence

    /// Whether `interval` has passed, give or take the jitter of the 1 s timer. Every row counts for 5 s of CPU time, so
    /// the rows have to be 5 s apart: waiting for the full interval would let a tick that comes a few milliseconds early
    /// push the row to the 6th second.
    static func isDue(_ now: Double, since last: Double, interval: Double) -> Bool {
        now - last >= interval - min(interval / 10, 0.5)
    }

    /// The values derived from the database serve the menu bar only, and the in-memory samples cover what happened since
    /// they were read, so every other write is often enough.
    private func refreshIfDue(_ db: DB, _ now: Double, liveKeys: [String]) {
        guard Self.isDue(now, since: lastRefresh, interval: persistInterval * 2) else { return }
        refreshCache(db, now, liveKeys: liveKeys)
    }

    private func persist(_ now: Double, wip: [Entry], free: Double, queueCount: Int) {
        lastPersist = now
        persistCount += 1
        guard let db else { return }
        let jobs = wip.map { (pid: $0.pid, since: $0.since) }
        if !schemaReady && now >= schemaRetryAt {
            // until it succeeds, this process writes what version 1 did
            schemaReady = JobStore.upgrade(db, live: jobs, project: projectOf)
            if !schemaReady { schemaRetryAt = now + 60 }
            restrictPermissions()
        }
        // before cleanup prunes the raw rows, and in a statement of its own
        if schemaReady && abs(now - lastRollup) >= HourlyRollup.interval {
            lastRollup = now
            HourlyRollup.run(db, now: now)
        }
        db.exec("BEGIN")
        let live = Set(wip.map(\.key))
        for (key, a) in acc where live.contains(key) {
            let e = a.entry, cpu = a.sumCpu / Double(max(a.n, 1))
            // the log keeps only the first 200 characters of a command: the running process has all of it
            db.run("INSERT INTO tasks(key, pid, started, cwd, project, cmd) VALUES(?,?,?,?,?,?) ON CONFLICT(key) DO UPDATE SET cmd=excluded.cmd WHERE length(excluded.cmd) > length(COALESCE(tasks.cmd, ''))",
                   [key, e.pid, e.since, e.cwd, projectOf(e.cwd), e.cmd])
            db.run("INSERT INTO samples VALUES (?,?,?,?)", [key, now, cpu, Int(a.maxRss)])
            db.run("UPDATE tasks SET samples=samples+1, sum_cpu=sum_cpu+?, peak_cpu=MAX(peak_cpu, ?), peak_rss=MAX(peak_rss, ?), last_ts=? WHERE key=?",
                   [cpu, cpu, Int(a.maxRss), now, key])
        }
        acc = [:]
        let marks = Array(repeating: "?", count: live.count).joined(separator: ",")
        db.run("UPDATE tasks SET ended=COALESCE(last_ts, started) WHERE ended IS NULL" + (live.isEmpty ? "" : " AND key NOT IN (\(marks))"),
               Array(live))
        db.run("INSERT OR REPLACE INTO machine VALUES (?,?,?,?,?)",
               [now, machineAcc.sum / Double(max(machineAcc.n, 1)), Int(free), wip.count, queueCount])
        if schemaReady {
            let swap = SystemRead.swap()
            db.run("INSERT OR REPLACE INTO machine_ext(ts, pressure, swap_used, swap_total, disk_free, thermal) VALUES (?,?,?,?,?,?)",
                   [now, pressureMax, swap?.used, swap?.total, disk.free(state, now: now), SystemRead.thermal()])
        }
        machineAcc = (0, 0)
        pressureMax = 0
        importLog(db, live: jobs)
        if schemaReady { storeKinds(db, live: live) }
        cleanup(db, now)
        db.exec("COMMIT")
        refreshIfDue(db, now, liveKeys: Array(live))
    }

    /// The history holds command lines: readable by the owner only, whatever created the files.
    private func restrictPermissions() {
        for file in ["/stats.db", "/stats.db-wal", "/stats.db-shm", "/heavy.log", "/heavy.log.1"] { chmod(state + file, 0o600) }
    }

    private lazy var logDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    /// Incremental heavy.log import; restarts from the top when the file was rotated (new inode or shorter), after
    /// reading what was left of the rotated file.
    private func importLog(_ db: DB, live: [(pid: Int, since: Double)]) {
        let path = logPath
        func identity(_ file: String) -> (size: Int, inode: String)? {
            fileInfo(file).map { ($0.size, String($0.inode)) }
        }
        guard let current = identity(path) else { return }
        var offset = Int(db.meta("log_offset") ?? "0") ?? 0
        let known = db.meta("log_inode")
        var records: [JobRecord] = []
        if known != current.inode || current.size < offset {
            if let known, identity(path + ".1")?.inode == known { records += importLines(db, path + ".1", from: offset).records }
            offset = 0
        }
        let read = current.size > offset ? importLines(db, path, from: offset) : (records: [], bytes: 0)
        records += read.records
        // a failure leaves the mark where it was: the next upgrade looks at these events again
        if schemaReady { schemaReady = JobStore.apply(db, records, live: live, project: projectOf) && JobStore.markSynced(db) }
        if read.bytes > 0 || known != current.inode {
            db.setMeta("log_offset", String(offset + read.bytes))
            db.setMeta("log_inode", current.inode)
        }
    }

    /// Adds the complete lines of `file` after `offset` to `events`; returns the job records among them.
    private func importLines(_ db: DB, _ file: String, from offset: Int) -> (records: [JobRecord], bytes: Int) {
        guard let fh = FileHandle(forReadingAtPath: file) else { return ([], 0) }
        defer { try? fh.close() }
        try? fh.seek(toOffset: UInt64(max(offset, 0)))
        guard let chunk = try? fh.readToEnd(), let lastNL = chunk.lastIndex(of: 0x0A) else { return ([], 0) }
        let complete = chunk[chunk.startIndex...lastNL]
        var records: [JobRecord] = []
        let now = Date().timeIntervalSince1970
        for line in String(decoding: complete, as: UTF8.self).split(separator: "\n") {
            let l = String(line)
            guard let g = regexGroups(#"^(\S+ \S+)\t(start|end|hook)\s+(.*)$"#, l),
                  let tsText = g[1], let local = logDate.date(from: tsText)?.timeIntervalSince1970,
                  var kind = g[2], let rest = g[3] else { continue }
            var record = JobRecord.parse(kind: kind, ts: local, rest: rest)
            // hook lines have no record: `at=` is read before cwd=, where a command cannot forge it
            let at = regexGroups(#"^(?:(?! cwd=| cmd=).)*?(?<![^ ])at=(\d{1,12})(?![^ ])"#, rest)?[1].flatMap { $0 }.flatMap { Double($0) }
            // nothing that is read now happened later than now
            let ts = min(record?.ts ?? at ?? local, now)
            record?.ts = ts
            let cwd: String?, cmd: String?, pid: Int?
            if kind == "hook" {
                if let action = regexGroups(#"\baction=(\w+)"#, rest)?[1] { kind = "hook:" + action }
                pid = nil
                cwd = regexGroups(#"\bcwd=(.*?) cmd="#, rest)?[1] ?? nil
                cmd = (regexGroups(#"\bcmd=(.*)$"#, rest)?[1] ?? nil).map { Redactor.redact($0, cut: $0.utf8.count >= 200).text }
            } else {
                pid = record?.pid
                cwd = record?.cwd
                cmd = record?.cmd
            }
            db.run("INSERT INTO events VALUES (?,?,?,?,?,?,?,?)", [ts, kind, pid, record?.wait, record?.run, record?.rc, cwd, cmd])
            if let record { records.append(record) }
        }
        return (records, complete.count)
    }

    private func cleanup(_ db: DB, _ now: Double) {
        guard now - (Double(db.meta("last_cleanup") ?? "0") ?? 0) >= 3600 else { return }
        db.run("DELETE FROM samples WHERE ts < ?", [now - 7 * 86400])
        db.run("DELETE FROM machine WHERE ts < ?", [now - 7 * 86400])
        if schemaReady { db.run("DELETE FROM machine_ext WHERE ts < ?", [now - 7 * 86400]) }
        db.run("DELETE FROM tasks WHERE ended IS NOT NULL AND ended < ?", [now - 90 * 86400])
        db.run("DELETE FROM events WHERE ts < ?", [now - 90 * 86400])
        db.setMeta("last_cleanup", String(now))
        if now - (Double(db.meta("last_vacuum") ?? "0") ?? 0) > 86400 {
            db.exec("COMMIT")
            db.exec("PRAGMA incremental_vacuum")
            db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
            db.exec("BEGIN")
            db.setMeta("last_vacuum", String(now))
        }
    }

    public func baseProject(_ name: String) -> String {
        name.replacingOccurrences(of: #" \(.*\)$"#, with: "", options: .regularExpression)
    }

    private func refreshCache(_ db: DB, _ now: Double, liveKeys: [String]) {
        lastRefresh = now
        let hour = now - 3600
        let waits = db.rows("SELECT wait FROM events WHERE kind='start' AND ts>=? AND wait IS NOT NULL", [hour]).compactMap { $0[0] as? Double }
        let fails = db.rows("SELECT rc FROM events WHERE kind='end' AND ts>=?", [hour]).filter { ($0[0] as? Double).map { $0 != 0 } ?? false }.count
        cachedStats = Stats(starts: waits.count, fails: fails, wait_median: median(waits), wait_max: waits.max())

        var usage: [String: Usage] = [:]
        func merged(_ name: String, core: Double = 0, rss: Double = 0, run: Int = 0, wait: Double = 0, waitMax: Double = 0, missed: Int = 0) {
            let u = usage[name]
            usage[name] = Usage(project: name, core_hours: (u?.core_hours ?? 0) + core, peak_rss: max(u?.peak_rss ?? 0, rss),
                                runs: (u?.runs ?? 0) + run, wait_total: (u?.wait_total ?? 0) + wait, wait_max: max(u?.wait_max ?? 0, waitMax),
                                missed: (u?.missed ?? 0) + missed)
        }
        let day = now - 86400
        // these run every 5 s over a day of history: the database adds up per job and per folder, not this process per row
        for r in db.rows("""
        SELECT t.project, SUM(s.cpu) / 100.0 * 5, MAX(s.rss)
        FROM (SELECT key, SUM(cpu) AS cpu, MAX(rss) AS rss FROM samples WHERE ts >= ? GROUP BY key) s
        JOIN tasks t ON t.key = s.key GROUP BY t.project
        """, [day]) {
            merged(baseProject(r[0] as? String ?? ""), core: (r[1] as? Double ?? 0) / 3600, rss: r[2] as? Double ?? 0)
        }
        for r in db.rows("SELECT cwd, COUNT(*), TOTAL(wait), COALESCE(MAX(wait), 0) FROM events WHERE kind='start' AND ts >= ? GROUP BY cwd", [day]) {
            merged(baseProject(projectOf(r[0] as? String ?? "")), run: Int(r[1] as? Double ?? 0), wait: r[2] as? Double ?? 0, waitMax: r[3] as? Double ?? 0)
        }
        // heavy commands an agent ran outside the gate (nudged or refused by the Claude Code hooks)
        for r in db.rows("SELECT cwd, COUNT(*) FROM events WHERE kind IN ('hook:nudge', 'hook:deny') AND ts >= ? GROUP BY cwd", [day]) {
            merged(baseProject(projectOf(r[0] as? String ?? "")), missed: Int(r[1] as? Double ?? 0))
        }
        cachedUsage = Array(usage.values.sorted { ($0.core_hours, $0.runs) > ($1.core_hours, $1.runs) }.prefix(6))

        machineHistory = db.rows("SELECT ts, busy, free, queue FROM machine WHERE ts >= ? ORDER BY ts", [now - 1800]).map { $0.map { $0 as? Double ?? 0 } }
        taskHistory = Dictionary(uniqueKeysWithValues: liveKeys.map { key in
            (key, db.rows("SELECT ts, cpu, rss FROM samples WHERE key=? ORDER BY ts", [key]).map { $0.map { $0 as? Double ?? 0 } })
        })
    }

    /// Database history (5 s) followed by the in-memory per-second data
    private func joined(_ history: [[Double]], _ ring: [[Double]]) -> [[Double]] {
        guard let first = ring.first?[0] else { return history }
        return history.filter { $0[0] < first } + ring
    }

    // MARK: Memory culprit

    private var hogCache: (text: String?, at: Double)?

    /// Largest resident process as "name 11.6 GB". Spawns ps (it sees other users' processes, which proc_pidinfo does not),
    /// so it runs only while memory is a reason to wait and at most every 10 seconds.
    private func memoryHog(_ now: Double) -> String? {
        if let c = hogCache, now - c.at < 10 { return c.text }
        var best: (kb: Double, name: String)?
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "rss=,comm="]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            for line in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
                let t = line.drop { $0 == " " }
                guard let sp = t.firstIndex(of: " "), let kb = Double(t[..<sp]), kb > (best?.kb ?? 0) else { continue }
                best = (kb, (String(t[sp...]).trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent)
            }
        }
        let text = best.map { "\($0.name) \(fmtMem($0.kb))" }
        hogCache = (text, now)
        return text
    }

    // MARK: Snapshot

    private func snapshot(_ now: Double, busy: Double, free: Double, pressure: Int,
                          wip: [Entry], queue: [Entry]) -> Snapshot {
        let limit = cfg.limit, cap = cfg.max, minFree = cfg.minFreePct
        // same rule as the gate: each job admitted less than WARM_SECS ago reserves WARM_CORES
        let warm = Double(wip.filter { now - $0.since < Double(cfg.warmSecs) }.count * cfg.warmCores)
        let reasons = [
            (wip.count >= cap, L("At the concurrency limit")),
            (busy + warm > Double(limit), warm > 0 && busy <= Double(limit) ? L("Waiting for new jobs to ramp up") : L("CPU busy")),
            (free < Double(minFree), L("Low memory")),
            (pressure > 1, L("Memory pressure")),
        ].filter(\.0).map(\.1)
        // only a memory reason makes it worth looking for the culprit
        let memory = free < Double(minFree) || pressure > 1
        let memHog = memory ? memoryHog(now) : nil
        let joinedReasons = reasons.joined(separator: L(", ")) + (memHog.map { LF(" · %@", $0) } ?? "")
        let oldest = queue.map { now - $0.since }.max() ?? 0
        let (level, title, detail): (String, String, String)
        if !queue.isEmpty {
            if !reasons.isEmpty {
                (level, title, detail) = oldest > 600 ? ("late", L("Waiting too long"), joinedReasons) : ("queued", L("Queued"), joinedReasons)
            } else {
                (level, title, detail) = ("pending", L("Starting next"), L("within a second"))
            }
        } else if !reasons.isEmpty {
            (level, title, detail) = ("busy", L("New jobs will queue"), joinedReasons)
        } else {
            (level, title, detail) = ("ok", L("Ready"), LF("%.1f cores free", max(Double(limit) - busy - warm, 0)))
        }
        let tasks = wip.map { e in
            Task(key: e.key, pid: e.pid, project: projectOf(e.cwd), cmd: e.cmd, cwd: e.cwd, since: e.since, cpu: e.cpu, rss: e.rss,
                 samples: downsample(joined(taskHistory[e.key] ?? [], taskRing[e.key] ?? [])))
        }
        let swap = SystemRead.swap()
        return Snapshot(now: now, ncpu: ncpu, busy: busy, free: free, limit: limit, cap: cap, min_free: minFree,
                        level: level, title: title, detail: detail, memHog: memHog, warn: !reasons.isEmpty && !queue.isEmpty, oldest_wait: oldest,
                        warm_cores: warm, warm_secs: Double(cfg.warmSecs), warm_per_job: Double(cfg.warmCores),
                        machine: downsample(joined(machineHistory, machineRing)), stats: cachedStats, wip: tasks,
                        queue: queue.map { Waiting(pid: $0.pid, project: projectOf($0.cwd), cmd: $0.cmd, cwd: $0.cwd, since: $0.since) },
                        usage: cachedUsage, pressure: pressure, swapUsed: swap?.used, swapTotal: swap?.total,
                        diskFree: disk.free(state, now: now), thermal: SystemRead.thermal(), coresBusy: coresBusy)
    }
}
