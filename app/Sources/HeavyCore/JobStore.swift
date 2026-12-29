// stats.db schema version 2: `tasks` has one row for every job (also those shorter than one sample), with the queue
// time, run time, exit code and Claude Code session taken from the start and end lines of heavy.log.
// `samples`, `machine` and `events` keep their columns: older versions insert into them by position, so new machine
// values live in their own table. Only the process holding sampler.lock may call anything that writes here.
// SPDX-License-Identifier: MIT
import Foundation

/// A start or end line of heavy.log, or the row of `events` made from one.
///
/// The first column of the log is local time of whoever wrote it, so it is the least trusted source of `ts`: `at=`
/// (epoch seconds) is taken first, then what the key says (the holder's start, plus `run=` for an end line).
struct JobRecord: Equatable {
    var isStart: Bool
    var ts: Double
    var pid: Int
    var wait: Int? = nil
    var run: Int? = nil
    var rc: Int? = nil
    var cwd: String? = nil
    var cmd: String? = nil
    /// "<pid>-<start of the holder>", nil on lines written by heavy 0.3
    var key: String? = nil
    /// nil: not recorded, "": not started by Claude Code
    var session: String? = nil
    var sessionName: String? = nil

    /// Fields are read from the part of the line before cwd= / cmd=, so a command cannot forge them.
    static func parse(kind: String, ts: Double, rest: String) -> JobRecord? {
        guard kind == "start" || kind == "end" else { return nil }
        let cwdAt = rest.range(of: " cwd=")
        let cmdAt = rest.range(of: " cmd=")
        let head = String(rest[..<([cwdAt?.lowerBound, cmdAt?.lowerBound].compactMap { $0 }.min() ?? rest.endIndex)])
        var fields: [String: String] = [:]
        for token in head.split(separator: " ") {
            guard let eq = token.firstIndex(of: "=") else { continue }
            fields[String(token[..<eq])] = String(token[token.index(after: eq)...])
        }
        func number(_ name: String) -> Int? { fields[name].flatMap { Int($0.prefix { $0.isNumber }) } }
        guard let pid = number("pid") else { return nil }
        var record = JobRecord(isStart: kind == "start", ts: ts, pid: pid, wait: number("wait"), run: number("run"), rc: number("rc"))
        record.key = fields["key"].flatMap { startOfKey($0) == nil ? nil : $0 }
        let since = record.key.flatMap(startOfKey)
        if let at = number("at") {
            record.ts = Double(at)
        } else if let since, let after = record.isStart ? 0 : record.run {
            record.ts = since + Double(after)
        }
        // a job does not end before it starts
        if let since, !record.isStart { record.ts = max(record.ts, since) }
        if let cwdAt, let cmdAt, cwdAt.upperBound <= cmdAt.lowerBound { record.cwd = String(rest[cwdAt.upperBound..<cmdAt.lowerBound]) }
        // heavy redacts before it logs; lines of older versions are redacted here
        record.cmd = cmdAt.map { String(rest[$0.upperBound...]) }.map { Redactor.redact($0, cut: $0.utf8.count >= 200).text }
        record.session = fields["session"]
        record.sessionName = fields["session_name"].flatMap { $0.isEmpty ? nil : ($0.removingPercentEncoding ?? $0) }
        return record
    }

    static func startOfKey(_ key: String) -> Double? {
        let parts = key.split(separator: "-")
        return parts.count == 2 && Int(parts[0]) != nil ? Double(parts[1]) : nil
    }
}

enum JobStore {
    static let schema = 2
    /// a task and its start line belong together when their times differ by at most this
    private static let tolerance = 10.0

    /// Bring the database to version 2 and derive the jobs of any `events` rows not yet synced (after an upgrade, or
    /// after a time with an older version). One transaction: on any failure nothing changes and false is returned.
    static func upgrade(_ db: DB, live: [(pid: Int, since: Double)], project: (String) -> String,
                        now: Double = Date().timeIntervalSince1970) -> Bool {
        guard db.exec("BEGIN IMMEDIATE") else { return false }
        if migrate(db) && backfill(db, live: live, project: project, now: now) && repairTimes(db, now: now) && markSynced(db)
            && db.exec("COMMIT") { return true }
        db.exec("ROLLBACK")
        return false
    }

    private static func migrate(_ db: DB) -> Bool {
        let have = Set(db.rows("PRAGMA table_info(tasks)").compactMap { $0[1] as? String })
        // added without a new schema number: whoever reads or writes version 2 names its columns
        if !have.contains("kind_cpu") && !db.exec("ALTER TABLE tasks ADD COLUMN kind_cpu TEXT") { return false }
        if (db.meta("schema").flatMap { Int($0) } ?? 1) >= schema { return true }
        let added = [("queued_at", "REAL"), ("run", "INTEGER"), ("rc", "INTEGER"), ("session_id", "TEXT"), ("session_name", "TEXT")]
        for (name, type) in added where !have.contains(name) {
            guard db.exec("ALTER TABLE tasks ADD COLUMN \(name) \(type)") else { return false }
        }
        return db.exec("""
        CREATE INDEX IF NOT EXISTS tasks_started ON tasks(started);
        CREATE INDEX IF NOT EXISTS tasks_session ON tasks(session_id, started);
        CREATE TABLE IF NOT EXISTS machine_ext (
          ts REAL PRIMARY KEY, pressure INTEGER, swap_used INTEGER, swap_total INTEGER, disk_free INTEGER, thermal INTEGER);
        """) && db.run("INSERT INTO meta(k, v) VALUES('schema', ?) ON CONFLICT(k) DO UPDATE SET v=excluded.v", [String(schema)])
    }

    private static func backfill(_ db: DB, live: [(pid: Int, since: Double)], project: (String) -> String, now: Double) -> Bool {
        let rows = db.rows("SELECT ts, kind, pid, wait, run, rc, cwd, cmd FROM events WHERE kind IN ('start','end') AND rowid > ? ORDER BY ts, rowid",
                           [syncedRow(db)])
        // events the rows of `tasks` already came from: an earlier time zone mix-up would keep them from matching
        var queued = Set<String>(), ended = Set<String>()
        if !rows.isEmpty {
            // an end line is what gives a row its exit code: without one, `ended` is only the sampler's last sighting
            for r in db.rows("SELECT pid, queued_at, CASE WHEN rc IS NOT NULL THEN ended END FROM tasks") {
                guard let pid = r[0] as? Double else { continue }
                if let at = r[1] as? Double { queued.insert("\(pid)|\(at)") }
                if let at = r[2] as? Double { ended.insert("\(pid)|\(at)") }
            }
        }
        let records = rows.compactMap { r -> JobRecord? in
            guard let ts = r[0] as? Double, let pid = r[2] as? Double else { return nil }
            func int(_ i: Int) -> Int? { (r[i] as? Double).map { Query.whole($0) } }
            let isStart = r[1] as? String == "start"
            if isStart ? int(3).map({ queued.contains("\(pid)|\(ts - Double($0))") }) ?? false : ended.contains("\(pid)|\(ts)") { return nil }
            // a line written in a time zone ahead of the reader's cannot be later than now
            return JobRecord(isStart: isStart, ts: min(ts, now), pid: Query.whole(pid), wait: int(3), run: int(4), rc: int(5),
                             cwd: r[6] as? String, cmd: r[7] as? String)
        }
        return apply(db, records, live: live, project: project)
    }

    /// Remember how far `events` has been turned into jobs: the last row, by its number and contents. Numbers are
    /// used again once rows are gone, so a row that no longer matches means: look at everything.
    static func markSynced(_ db: DB) -> Bool {
        db.run("DELETE FROM meta WHERE k IN ('jobs_synced', 'jobs_synced_ts')")
            && db.run("INSERT INTO meta(k, v) SELECT 'jobs_synced', rowid || '|' || ts || '|' || kind || '|' || COALESCE(pid, '') FROM events ORDER BY rowid DESC LIMIT 1")
    }

    private static func syncedRow(_ db: DB) -> Int {
        guard let mark = db.meta("jobs_synced"), let row = mark.split(separator: "|").first.flatMap({ Int($0) }),
              db.rows("SELECT 1 FROM events WHERE rowid = ? AND rowid || '|' || ts || '|' || kind || '|' || COALESCE(pid, '') = ?", [row, mark]).count == 1
        else { return 0 }
        return row
    }

    /// Once: rows that builds before `at=` filled from the local time of a caller in another time zone. What the
    /// run time or the holder's start still tells is restored; otherwise the job ends where it was last seen.
    private static func repairTimes(_ db: DB, now: Double) -> Bool {
        if db.meta("times_checked") != nil { return true }
        let keyed = "key NOT LIKE 'log-%'"
        // what a row holds is also what its events say, see `backfill`
        func held() -> [String: (pid: Double, queued: Double?, ended: Double?)] {
            var out: [String: (pid: Double, queued: Double?, ended: Double?)] = [:]
            for r in db.rows("SELECT key, pid, queued_at, CASE WHEN rc IS NOT NULL THEN ended END FROM tasks WHERE \(keyed)") {
                if let key = r[0] as? String, let pid = r[1] as? Double { out[key] = (pid, r[2] as? Double, r[3] as? Double) }
            }
            return out
        }
        let before = held()
        guard db.run("UPDATE tasks SET ended = started + run WHERE \(keyed) AND run > 0 AND ABS(ended - started - run) > 60"),
              db.run("UPDATE tasks SET ended = MAX(COALESCE(last_ts, started), started), run = NULL WHERE \(keyed) AND ended > ?", [now + 60]),
              db.run("""
              UPDATE tasks SET ended = CASE WHEN run > 0 THEN started + run ELSE MAX(COALESCE(last_ts, started), started) END,
                run = NULLIF(run, 0) WHERE ended < started
              """) else { return false }
        // queued_at came from the same wrong time: its start event still has the wait
        var waits: [String: Double] = [:]
        for r in db.rows("SELECT pid, ts, wait FROM events WHERE kind = 'start' AND wait IS NOT NULL") {
            if let pid = r[0] as? Double, let ts = r[1] as? Double, let wait = r[2] as? Double { waits["\(pid)|\(ts - wait)"] = wait }
        }
        for r in db.rows("SELECT key, pid, started, queued_at FROM tasks WHERE \(keyed) AND queued_at IS NOT NULL") {
            guard let key = r[0] as? String, let pid = r[1] as? Double, let started = r[2] as? Double, let queued = r[3] as? Double else { continue }
            let wait = waits["\(pid)|\(queued)"]
            if let wait, abs(started - queued - wait) > 60 {
                guard db.run("UPDATE tasks SET queued_at = ? WHERE key = ?", [started - wait, key]) else { return false }
            } else if wait == nil && queued > started + 60 {
                guard db.run("UPDATE tasks SET queued_at = NULL WHERE key = ?", [key]) else { return false }
            }
        }
        for (key, now) in held() {
            guard let was = before[key] else { continue }
            if let old = was.ended, let new = now.ended, old != new,
               !db.run("UPDATE events SET ts = ? WHERE kind = 'end' AND pid = ? AND ts = ?", [new, was.pid, old]) { return false }
            if let old = was.queued, let new = now.queued, old != new,
               !db.run("UPDATE events SET ts = ? + wait WHERE kind = 'start' AND pid = ? AND ts - wait = ?", [new, was.pid, old]) { return false }
        }
        return db.run("INSERT INTO meta(k, v) VALUES('times_checked', '1')")
    }

    /// Put start and end records into `tasks`. Applying a record again changes nothing.
    static func apply(_ db: DB, _ records: [JobRecord], live: [(pid: Int, since: Double)], project: (String) -> String) -> Bool {
        guard !records.isEmpty else { return true }
        var matcher = Matcher(db, pids: Set(records.filter { $0.key == nil }.map(\.pid)))
        var projects: [String: String] = [:]
        for r in db.rows("SELECT cwd, project FROM tasks WHERE cwd <> '' AND project <> '' GROUP BY cwd") {
            if let cwd = r[0] as? String, let name = r[1] as? String { projects[cwd] = name }
        }
        func projectFor(_ cwd: String) -> String {
            if cwd.isEmpty { return "" }
            if let name = projects[cwd] { return name }
            let name = project(cwd)
            projects[cwd] = name
            return name
        }
        var ok = true
        for record in records {
            let cwd = record.cwd ?? ""
            if let key = record.key, let since = JobRecord.startOfKey(key) {
                ok = upsert(db, record, key: key, since: since, project: record.isStart ? projectFor(cwd) : "") && ok
            } else if record.isStart {
                let queued = record.wait.map { record.ts - Double($0) }
                if let key = matcher.startedNear(record.pid, record.ts, tolerance) {
                    ok = db.run("""
                    UPDATE tasks SET queued_at=COALESCE(queued_at, ?),
                      cwd=CASE WHEN COALESCE(cwd,'')='' THEN ? ELSE cwd END,
                      project=CASE WHEN COALESCE(project,'')='' THEN ? ELSE project END,
                      cmd=CASE WHEN COALESCE(cmd,'')='' THEN ? ELSE cmd END
                    WHERE key=?
                    """, [queued, cwd, projectFor(cwd), record.cmd ?? "", key]) && ok
                } else {
                    let holder = live.first { $0.pid == record.pid && abs($0.since - record.ts) <= tolerance }
                    let since = holder.map { Double(Int($0.since)) } ?? record.ts
                    let key = holder == nil ? "log-\(record.pid)-\(Int(record.ts))" : "\(record.pid)-\(Int(since))"
                    ok = db.run("INSERT OR IGNORE INTO tasks(key, pid, started, cwd, project, cmd, queued_at) VALUES(?,?,?,?,?,?,?)",
                                [key, record.pid, since, cwd, projectFor(cwd), record.cmd ?? "", queued]) && ok
                    matcher.add(record.pid, key: key, started: since)
                }
            } else {
                let found = matcher.startOfEnd(record.pid, end: record.ts, run: record.run, tolerance)
                if let found, found.ended { continue }
                let started = found?.started ?? record.ts - Double(record.run ?? 0)
                let key = found?.key ?? "log-\(record.pid)-\(Int(record.ts))"
                if found == nil {
                    ok = db.run("INSERT OR IGNORE INTO tasks(key, pid, started, cwd, project, cmd) VALUES(?,?,?,'','',?)",
                                [key, record.pid, started, record.cmd ?? ""]) && ok
                    matcher.add(record.pid, key: key, started: started)
                }
                ok = db.run("UPDATE tasks SET ended=?, run=?, rc=? WHERE key=?",
                            [max(record.ts, started), record.run ?? Query.whole(max(record.ts - started, 0)), record.rc, key]) && ok
                matcher.end(record.pid, key: key)
            }
        }
        return ok
    }

    /// A line that carries the job key needs no matching: the row is the sampler's, or becomes it.
    private static func upsert(_ db: DB, _ record: JobRecord, key: String, since: Double, project: String) -> Bool {
        let cmd = record.cmd ?? ""
        if record.isStart {
            return db.run("""
            INSERT INTO tasks(key, pid, started, cwd, project, cmd, queued_at, session_id, session_name) VALUES(?,?,?,?,?,?,?,?,?)
            ON CONFLICT(key) DO UPDATE SET queued_at=excluded.queued_at, session_id=excluded.session_id, session_name=excluded.session_name,
              cwd=CASE WHEN COALESCE(cwd,'')='' THEN excluded.cwd ELSE cwd END,
              project=CASE WHEN COALESCE(project,'')='' THEN excluded.project ELSE project END,
              cmd=CASE WHEN COALESCE(cmd,'')='' THEN excluded.cmd ELSE cmd END
            """, [key, record.pid, since, record.cwd ?? "", project, cmd, record.wait.map { record.ts - Double($0) },
                  record.session, record.sessionName])
        }
        return db.run("""
        INSERT INTO tasks(key, pid, started, ended, run, rc, cwd, project, cmd) VALUES(?,?,?,?,?,?,'','',?)
        ON CONFLICT(key) DO UPDATE SET ended=excluded.ended, run=excluded.run, rc=excluded.rc,
          cmd=CASE WHEN COALESCE(cmd,'')='' THEN excluded.cmd ELSE cmd END
        """, [key, record.pid, since, record.ts, record.run ?? Query.whole(max(record.ts - since, 0)), record.rc, cmd])
    }

    /// Rows of the pids that keyless records name, kept in memory: `tasks` has no index on pid.
    private struct Matcher {
        struct Row { let key: String; let started: Double; var ended: Bool }
        private var byPid: [Int: [Row]] = [:]

        init(_ db: DB, pids: Set<Int>) {
            guard !pids.isEmpty else { return }
            let narrow = pids.count <= 500
            let filter = narrow ? " WHERE pid IN (\(pids.map(String.init).joined(separator: ",")))" : ""
            for r in db.rows("SELECT key, pid, started, rc FROM tasks" + filter) {
                guard let key = r[0] as? String, let pid = r[1] as? Double, let started = r[2] as? Double else { continue }
                byPid[Int(pid), default: []].append(Row(key: key, started: started, ended: r[3] != nil))
            }
        }

        mutating func add(_ pid: Int, key: String, started: Double) {
            byPid[pid, default: []].append(Row(key: key, started: started, ended: false))
        }

        mutating func end(_ pid: Int, key: String) {
            if let i = byPid[pid]?.firstIndex(where: { $0.key == key }) { byPid[pid]?[i].ended = true }
        }

        func startedNear(_ pid: Int, _ ts: Double, _ tolerance: Double) -> String? {
            byPid[pid]?.filter { abs($0.started - ts) <= tolerance }.min { abs($0.started - ts) < abs($1.started - ts) }?.key
        }

        /// The row an end line closes: the start that fits its run time, or else the latest start before it.
        func startOfEnd(_ pid: Int, end: Double, run: Int?, _ tolerance: Double) -> Row? {
            let before = (byPid[pid] ?? []).filter { $0.started <= end + 1 }
            guard let run else { return before.max { $0.started < $1.started } }
            let expected = end - Double(run)
            return before.filter { abs($0.started - expected) <= tolerance }.min { abs($0.started - expected) < abs($1.started - expected) }
        }
    }
}
