// `heavy stats`: the machine now, the jobs running and queued, and for a range the load series and who used it.
// SPDX-License-Identifier: MIT
import Darwin
import Foundation

struct StatsQuery {
    static let ranges: [String: (bucket: Int, count: Int)] = ["1h": (15, 240), "24h": (300, 288), "7d": (1800, 336), "30d": (3600, 720)]
    /// The narrower bucket `--bucket` may ask for, one per range. The samples are about 5 seconds apart, so a
    /// 5-second bucket can be empty while the sampler runs; a reader decides whether to join across it.
    static let fineBuckets: [String: Int] = ["1h": 5, "24h": 60, "7d": 600]
    static let maxJobs = 50
    static let maxLanes = 6
    static let maxTop = 8

    let context: QueryContext
    init(_ context: QueryContext) { self.context = context }

    func run(_ range: String, bucket: Int? = nil) throws -> JSON {
        guard range == "now" || Self.ranges[range] != nil else { throw QueryError.usage("--range takes now, 1h, 24h, 7d or 30d") }
        let state = context.state
        let config = context.config
        let snapshot = Query.snapshot(context)
        let heartbeat = DaemonLink.liveHeartbeat(state: state, now: context.now)
        let sampler = heartbeat != nil ? "heavyd" : lockHeld(DaemonLink.samplerLockPath(state)) ? "app" : "none"
        // `now` leaves the database alone unless the app samples, which publishes no snapshot
        let db: ReadDB?
        if range == "now" { db = sampler == "app" ? try? ReadDB(context.databasePath, rules: context.kindRules) : nil } else { db = try ReadDB(context.databasePath, rules: context.kindRules) }

        let holders = Holder.all(state, isAlive: context.isAlive)
        let tickets = Ticket.all(state, isAlive: context.isAlive)
        let sampled = Dictionary((snapshot?.wip ?? []).map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let waiting = Dictionary((snapshot?.queue ?? []).map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let running = try holders.prefix(Self.maxJobs).map { holder -> JSON in
            let row = range == "now" ? nil : try db?.rows("SELECT \(TaskRow.columns) FROM tasks WHERE key=?", [holder.key]).first.flatMap(TaskRow.init)
            return Job(row: row, holder: holder, sampled: sampled[holder.key]).json(context, classifier: db?.classifier)
        }
        let queued = tickets.prefix(Self.maxJobs).map { Job(ticket: $0, waiting: waiting[$0.pid]).json(context, classifier: db?.classifier) }

        let lastRow = try db?.rows("SELECT m.ts, m.busy, m.free, e.pressure, e.swap_used, e.swap_total, e.disk_free, e.thermal FROM machine m LEFT JOIN machine_ext e ON e.ts = m.ts ORDER BY m.ts DESC LIMIT 1").first
        let lastRowTs = lastRow?[0] as? Double
        let lastSample: Double? = sampler == "heavyd" ? heartbeat?.ts : lastRowTs ?? DaemonLink.heartbeat(state: state)?.ts

        var busy: Double?, free: Int?, pressure: Int?, swapUsed: Int?, swapTotal: Int?, diskFree: Int?, thermal: Int?
        if let s = snapshot {
            (busy, free, pressure) = (s.busy, Int(s.free), s.pressure)
            (swapUsed, swapTotal, diskFree, thermal) = (s.swap_used, s.swap_total, s.disk_free, s.thermal)
        } else if sampler == "app", let r = lastRow, let ts = lastRowTs, context.now - ts <= 15 {
            func int(_ i: Int) -> Int? { (r[i] as? Double).map { Int($0) } }
            (busy, free, pressure) = (r[1] as? Double, int(2), int(3))
            (swapUsed, swapTotal, diskFree, thermal) = (int(4), int(5), int(6), int(7))
        }
        let machine: JSON = busy == nil ? .null : .object([
            "cores": .int(config.ncpu),
            "memory_total_bytes": .int(context.memoryTotal),
            "cpu_cores_busy": .of(busy, places: 2),
            "memory_free_pct": .of(free),
            "memory_pressure": .of(pressure),
            "swap_used_bytes": .of(swapUsed),
            "swap_total_bytes": .of(swapTotal),
            "disk_free_bytes": .of(diskFree),
            "thermal": .of(thermal.flatMap { SystemRead.thermalNames.indices.contains($0) ? SystemRead.thermalNames[$0] : nil }),
            "cores_busy": coresBusy(snapshot?.cores_busy),
        ])

        var out: [String: JSON] = [
            "schema": .int(Query.schema),
            "version": .string(context.version),
            "generated_at": .of(context.now),
            "sampler": .object(["state": .string(sampler), "last_sample_at": .of(lastSample)]),
            "machine": machine,
            "limits": .object([
                "max_jobs": .int(config.max),
                "min_free_pct": .int(config.minFreePct),
                "usable_cores": .int(config.limit),
                "queue_timeout_seconds": .int(config.int("QUEUE_TIMEOUT_SECS", 600)),
            ]),
            "blocked_by": .array(tickets.isEmpty ? [] : blockedBy(holders, busy: busy, free: free, pressure: pressure).map(JSON.string)),
            "running": .array(running),
            "queued": .array(queued),
        ]
        if let db, let spec = Self.ranges[range] {
            let width = bucket ?? spec.bucket
            out.merge(try history(db, range, bucket: width, count: spec.bucket * spec.count / width, holders: holders,
                                  sampled: sampled)) { a, _ in a }
        }
        return .object(out)
    }

    /// One entry per logical core with the name of its performance level; only heavyd's snapshot has them.
    private func coresBusy(_ cores: [Double]?) -> JSON {
        guard let cores, !cores.isEmpty else { return .null }
        let groups = context.coreGroups.count == cores.count ? context.coreGroups : []
        return .array(cores.enumerated().map { i, busy in
            .object(["group": .of(groups.isEmpty ? nil : groups[i]), "busy": .of(busy, places: 2)])
        })
    }

    /// The gate's rule (gate_state in bin/heavy): why the head of the queue waits.
    private func blockedBy(_ holders: [Holder], busy: Double?, free: Int?, pressure: Int?) -> [String] {
        let config = context.config
        let stuck = config.stuckSecs <= 0 ? 0 : holders.filter { holder in
            let parts = Holder.text(context.state + "/awake/" + holder.key)?.split(whereSeparator: \.isWhitespace) ?? []
            return parts.count == 2 && (Int(parts[1]) ?? 0) > config.stuckSecs
        }.count
        let warming = holders.filter { context.now - $0.since < Double(config.warmSecs) }.count
        var codes: [String] = []
        if holders.count >= config.max { codes.append("max-jobs") }
        if let busy, busy + Double(warming * config.warmCores) > Double(config.limit) { codes.append("cpu") }
        if let free, free < config.minFreePct { codes.append("low-memory") }
        if let pressure, pressure > 1 { codes.append("memory-pressure") }
        let admits = holders.count < config.max && (holders.count - stuck < config.min || codes.isEmpty)
        return admits ? [] : codes
    }

    private func lockHeld(_ path: String) -> Bool {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) != 0 { return true }
        flock(fd, LOCK_UN)
        return false
    }

    // MARK: Range

    private struct Group {
        var jobs = 0
        var coreSeconds = 0.0
        var active: [Int]
        var latest = 0.0
        var name: String?
        var named = 0.0
        var project = ""

        var coreHours: Double { coreSeconds / 3600 }
    }

    struct GroupKey: Hashable {
        let kind: String
        let id: String
    }

    private func history(_ db: ReadDB, _ name: String, bucket: Int, count: Int, holders: [Holder],
                         sampled: [String: Task]) throws -> [String: JSON] {
        let live = Set(holders.map(\.key))
        let b = Double(bucket)
        let to = (floor(context.now / b) + 1) * b
        let from = to - Double(count) * b
        func index(_ ts: Double) -> Int { min(max(Query.whole(floor((ts - from) / b)), 0), count - 1) }
        let slot = "CAST((ts - ?) / ? AS INTEGER)"
        let window: [Any?] = [from, bucket, from, to]

        var series: [String: [JSON]] = [:]
        for key in ["cpu_avg", "cpu_max", "cpu_jobs", "memory_free_avg", "memory_free_min", "pressure_max", "running_max", "queued_max",
                    "swap_used", "disk_free", "thermal_max"] {
            series[key] = Array(repeating: .null, count: count)
        }
        // the raw tables are pruned after 7 days: 30 days come from the hourly ones
        if name == "30d" {
            try hourlySeries(db, &series, from: from, to: to, count: count)
        } else {
            try rawSeries(db, &series, from: from, to: to, bucket: bucket, count: count)
        }

        // CPU seconds per job: from the samples inside the range, or for 7 and 30 days (samples are pruned) from its total
        var used: [String: Double] = [:]
        let long = name == "7d" || name == "30d"
        if !long {
            for r in try db.rows("SELECT key, SUM(cpu) FROM samples WHERE ts >= ? GROUP BY key", [from]) {
                if let key = r[0] as? String { used[key] = (r[1] as? Double ?? 0) / 100 * 5 }
            }
        }

        var groups: [GroupKey: Group] = [:]
        var projects: [String: Group] = [:]
        var none = Group(active: [])
        var unrecorded = Group(active: [])
        let empty = Array(repeating: 0, count: count)
        var kinds = KindReport(from: from, to: to,
                               slot: KindReport.slots[name] ?? bucket, stopped: context.stoppedKeys, live: live)
        // the same names come back row after row
        var labels: [String: String] = [:], names: [String: String] = [:]
        // +started keeps the planner on the index over `ended`, which is the selective one
        for r in try db.rows("SELECT \(TaskRow.columns) FROM tasks WHERE (ended >= ? OR ended IS NULL) AND +started <= ?", [from, to]) {
            guard let row = TaskRow(r) else { continue }
            // a clock set back can leave a running job, or its last sample, before its start
            let end = max(row.ended ?? (live.contains(row.key) ? context.now : row.lastSample ?? row.started), row.started)
            guard end >= from else { continue }
            let seconds = long ? row.sumCpu / 100 * 5 : used[row.key] ?? 0
            let project = labels[row.project] ?? Redactor.redact(ProjectLabel.split(row.project).project).text
            labels[row.project] = project
            let session = row.session ?? ""
            let key = session.isEmpty ? GroupKey(kind: "project", id: project) : GroupKey(kind: "session", id: session)
            var group = groups[key] ?? Group(active: empty)
            group.jobs += 1
            group.coreSeconds += seconds
            for i in index(row.started)...index(end) { group.active[i] += 1 }
            if row.started >= group.latest { group.latest = row.started; group.project = project }
            if row.started >= group.named, let raw = row.sessionName {
                let sessionName = names[raw] ?? Redactor.redact(raw).text
                names[raw] = sessionName
                group.named = row.started
                group.name = sessionName
            }
            kinds.add(row, lane: key, project: project, end: end, coreSeconds: seconds,
                      kind: db.classifier.kind(row.cmd, observed: row.kindCpu))
            groups[key] = group
            func add(_ g: inout Group) { g.jobs += 1; g.coreSeconds += seconds }
            if !project.isEmpty {
                var p = projects[project] ?? Group(active: [])
                add(&p)
                projects[project] = p
            }
            if row.session == nil { add(&unrecorded) } else if session.isEmpty { add(&none) }
        }

        func ranked<K>(_ items: [(K, Group)], _ id: (K) -> String) -> [(K, Group)] {
            items.sorted { a, b in
                if a.1.coreSeconds != b.1.coreSeconds { return a.1.coreSeconds > b.1.coreSeconds }
                if a.1.jobs != b.1.jobs { return a.1.jobs > b.1.jobs }
                return id(a.0) < id(b.0)
            }
        }
        let lanes = ranked(groups.filter { !$0.key.id.isEmpty }.map { ($0.key, $0.value) }) { $0.kind + $0.id }
        let shown = lanes.prefix(Self.maxLanes)
        let shownKeys = Set(shown.map { $0.0 })
        let others = groups.filter { !shownKeys.contains($0.key) }
        var otherActive = empty
        for g in others.values { for i in 0..<count { otherActive[i] += g.active[i] } }
        func total(_ g: Group) -> [String: JSON] { ["core_hours": .of(g.coreHours, places: 4), "jobs": .int(g.jobs)] }

        let segments = kinds.segments(shown: shown.map { $0.0 })
        let stoppedKeys = context.stoppedKeys
        let cards = Dictionary(uniqueKeysWithValues: segments.referenced.map { row in
            (row.key, KindReport.card(row, running: live.contains(row.key), stopped: stoppedKeys.contains(row.key),
                                      kind: db.classifier.kind(row.cmd, observed: row.kindCpu), sample: sampled[row.key], now: context.now))
        })
        let sessions = ranked(groups.filter { $0.key.kind == "session" }.map { ($0.key.id, $0.value) }) { $0 }
        return [
            "kinds": kinds.totals(),
            "projects_kinds": kinds.projectTotals(),
            "segment_seconds": JSON.int(kinds.slot),
            "segment_jobs": JSON.object(cards),
            "from": JSON.of(from), "to": JSON.of(to), "bucket_seconds": JSON.int(bucket),
            "range": .object(["name": .string(name), "from": .of(from), "to": .of(to), "bucket_seconds": .int(bucket), "count": .int(count)]),
            "series": .object(series.mapValues(JSON.array)),
            "lanes": .array(shown.enumerated().map { lane, entry in
                let (key, g) = entry
                return .object(total(g).merging([
                    "segments": segments.lanes[lane],
                    "kind": .string(key.kind),
                    "id": .string(key.id),
                    "name": .of(key.kind == "session" ? g.name : key.id),
                    "project": .of(g.project.isEmpty ? nil : g.project),
                    "active": .array(g.active.map(JSON.int)),
                ]) { a, _ in a })
            }),
            "lanes_other": .object(["count": .int(others.count), "active": .array(otherActive.map(JSON.int)),
                                    "segments": segments.other]),
            "top": .object([
                "sessions": .array(sessions.prefix(Self.maxTop).map { id, g in
                    .object(total(g).merging(["id": .string(id), "name": .of(g.name), "project": .of(g.project.isEmpty ? nil : g.project)]) { a, _ in a })
                }),
                "projects": .array(ranked(projects.map { ($0.key, $0.value) }) { $0 }.prefix(Self.maxTop).map { name, g in
                    .object(total(g).merging(["name": .string(name)]) { a, _ in a })
                }),
                "none": .object(total(none)),
                "unrecorded": .object(total(unrecorded)),
            ]),
        ]
    }

    private func rawSeries(_ db: ReadDB, _ series: inout [String: [JSON]], from: Double, to: Double, bucket: Int, count: Int) throws {
        let b = Double(bucket)
        let slot = "CAST((ts - ?) / ? AS INTEGER)"
        let window: [Any?] = [from, bucket, from, to]
        var sampledBuckets = Set<Int>()
        for r in try db.rows("SELECT \(slot), AVG(busy), MAX(busy), AVG(free), MIN(free), MAX(holders), MAX(queue) FROM machine WHERE ts >= ? AND ts < ? GROUP BY 1", window) {
            guard let i = (r[0] as? Double).map({ Int($0) }), (0..<count).contains(i) else { continue }
            sampledBuckets.insert(i)
            series["cpu_avg"]?[i] = .of(r[1] as? Double, places: 2)
            series["cpu_max"]?[i] = .of(r[2] as? Double, places: 2)
            series["memory_free_avg"]?[i] = .of(r[3] as? Double, places: 0)
            series["memory_free_min"]?[i] = .of(r[4] as? Double, places: 0)
            series["running_max"]?[i] = .of(r[5] as? Double, places: 0)
            series["queued_max"]?[i] = .of(r[6] as? Double, places: 0)
        }
        for r in try db.rows("SELECT \(slot), MAX(pressure), MAX(swap_used), MIN(disk_free), MAX(thermal) FROM machine_ext WHERE ts >= ? AND ts < ? GROUP BY 1", window) {
            guard let i = (r[0] as? Double).map({ Int($0) }), (0..<count).contains(i) else { continue }
            series["pressure_max"]?[i] = .of(r[1] as? Double, places: 0)
            series["swap_used"]?[i] = .of(r[2] as? Double, places: 0)
            series["disk_free"]?[i] = .of(r[3] as? Double, places: 0)
            series["thermal_max"]?[i] = .of(r[4] as? Double, places: 0)
        }
        var jobCpu: [Int: Double] = [:]
        for r in try db.rows("SELECT \(slot), SUM(cpu) FROM samples WHERE ts >= ? AND ts < ? GROUP BY 1", window) {
            guard let i = (r[0] as? Double).map({ Int($0) }) else { continue }
            jobCpu[i] = r[1] as? Double
        }
        let oldestSample = try db.rows("SELECT MIN(ts) FROM samples").first?.first as? Double
        for i in sampledBuckets {
            let start = from + Double(i) * b
            if let oldestSample, start + b <= oldestSample { continue }
            let seconds = max(5, min(b, context.now - start))
            series["cpu_jobs"]?[i] = .of((jobCpu[i] ?? 0) / 100 * 5 / seconds, places: 2)
        }
    }

    /// One bucket per hour from `machine_hour`, the hours it does not have yet (or no table at all, before the sampler
    /// has made it) from the raw tables.
    private func hourlySeries(_ db: ReadDB, _ series: inout [String: [JSON]], from: Double, to: Double, count: Int) throws {
        var hours: [Int: [Any?]] = [:]
        func take(_ rows: [[Any?]]) {
            for r in rows {
                guard let ts = r[0] as? Double else { continue }
                let i = Query.whole((ts - from) / 3600)
                guard (0..<count).contains(i), (r[1] as? Double ?? 0) >= (hours[i]?[1] as? Double ?? 0) else { continue }
                hours[i] = r
            }
        }
        var since = from
        if try !db.rows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'machine_hour'").isEmpty {
            take(try db.rows("SELECT \(HourlyRollup.columns) FROM machine_hour WHERE ts >= ? AND ts < ?", [from, to]))
            // the last stored hour may have grown since
            if let last = hours.keys.max() { since = from + Double(last) * 3600 }
        }
        take(try db.rows(HourlyRollup.fromRaw, [since, to]))
        let named = [("cpu_avg", 2, 2), ("cpu_max", 3, 2), ("memory_free_avg", 4, 0), ("memory_free_min", 5, 0), ("running_max", 6, 0),
                     ("queued_max", 7, 0), ("pressure_max", 8, 0), ("swap_used", 9, 0), ("disk_free", 10, 0), ("thermal_max", 11, 0)]
        for (i, r) in hours {
            for (name, column, places) in named { series[name]?[i] = .of(r[column] as? Double, places: places) }
            let seconds = max(5, min(3600, context.now - (from + Double(i) * 3600)))
            series["cpu_jobs"]?[i] = .of((r[12] as? Double).map { $0 / 100 * 5 / seconds }, places: 2)
        }
    }
}
