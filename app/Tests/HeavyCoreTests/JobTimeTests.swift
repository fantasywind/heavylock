// The gate writes heavy.log in the time zone of whoever called it; heavyd reads it in its own.
// SPDX-License-Identifier: MIT
import XCTest
@testable import HeavyCore

private let zones = ["UTC", "Pacific/Honolulu", "Pacific/Kiritimati", "Asia/Taipei"]

private func stamp(_ ts: Double, _ zone: String) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: zone)
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f.string(from: Date(timeIntervalSince1970: ts))
}

final class JobTimeTests: XCTestCase {
    private var dir = ""
    private var state: String { dir + "/state" }
    private var zone: TimeZone!
    /// one per test: a sampler keeps the writer lock until released
    private var sampler: Sampler?

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "heavycore-time-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
        setenv("HEAVY_HOME", state, 1)
        setenv("HEAVY_CONFIG", dir + "/none", 1)
        zone = NSTimeZone.default
    }

    override func tearDownWithError() throws {
        NSTimeZone.default = zone
        sampler?.releaseWriterLock()
        sampler = nil
        unsetenv("HEAVY_HOME")
        unsetenv("HEAVY_CONFIG")
        try FileManager.default.removeItem(atPath: dir)
    }

    /// Import `log` as a heavyd in the reader's time zone would.
    private func sample(_ log: String, reader: String = "Asia/Taipei") throws -> Sampler {
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: reader))
        // a new file each time, as after a rotation
        try log.write(toFile: state + "/heavy.log", atomically: true, encoding: .utf8)
        let sampler = sampler ?? Sampler()
        self.sampler = sampler
        sampler.persistInterval = 0.2
        // the spring change is more than the 90 days jobs are kept
        sampler.db?.setMeta("last_cleanup", String(Date().timeIntervalSince1970))
        _ = sampler.tick()
        Thread.sleep(forTimeInterval: 0.3)
        _ = sampler.tick()
        return sampler
    }

    private func times(_ db: DB) -> [String] {
        db.rows("SELECT started, ended, queued_at FROM tasks ORDER BY started, key").map { row in
            row.map { ($0 as? Double).map { String(Int($0)) } ?? "-" }.joined(separator: "|")
        }
    }

    /// Every range of stats, history and show answers, and no job ends before it starts.
    private func assertQueriesAnswer(now: Double = Date().timeIntervalSince1970, _ note: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let context = QueryContext(config: HeavyConfig(values: ["HOME": state], ncpu: 8), now: now, version: "0.4.0",
                                   memoryTotal: 1, isAlive: { _ in false })
        for range in ["now", "1h", "24h", "7d"] {
            XCTAssertEqual(Query.run(["stats", "--json", "--range", range], context).status, 0, "\(note) \(range)", file: file, line: line)
        }
        let history = Query.run(["history", "--json", "--limit", "200"], context)
        XCTAssertEqual(history.status, 0, note, file: file, line: line)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(history.output.utf8)) as? [String: Any])
        for job in body["jobs"] as? [[String: Any]] ?? [] {
            let key = job["key"] as? String ?? ""
            XCTAssertEqual(Query.run(["show", "--json", key], context).status, 0, "\(note) show \(key)", file: file, line: line)
            if let start = job["started_at"] as? Double, let end = job["ended_at"] as? Double {
                XCTAssertGreaterThanOrEqual(end, start, "\(note) \(key)", file: file, line: line)
            }
        }
    }

    private func now() -> Double { Double(Int(Date().timeIntervalSince1970)) }

    func testLinesWithEpochAreExactInEveryZone() throws {
        let t = now() - 600
        var log = ""
        for (i, zone) in zones.enumerated() {
            let s = Int(t) + i * 10, pid = 100 + i
            log += "\(stamp(Double(s), zone))\tstart pid=\(pid) at=\(s) wait=4s key=\(pid)-\(s) session= session_name= cwd=/w cmd=at=1 true\n"
            log += "\(stamp(Double(s + 5), zone))\tend   pid=\(pid) at=\(s + 5) run=5s rc=0 key=\(pid)-\(s) cmd=true\n"
            // interrupted: no run time
            log += "\(stamp(Double(s + 6), zone))\tstart pid=\(pid) at=\(s + 6) wait=0s key=\(pid)-\(s + 6) session= session_name= cwd=/w cmd=sleep\n"
            log += "\(stamp(Double(s + 9), zone))\tend   pid=\(pid) at=\(s + 9) rc=130(INT) key=\(pid)-\(s + 6) cmd=sleep\n"
            log += "\(stamp(Double(s), zone))\thook  at=\(s) action=deny mode=enforce cwd=/w cmd=make at=5\n"
        }
        let sampler = try sample(log)
        let db = try XCTUnwrap(sampler.db)
        let expected = zones.indices.flatMap { i -> [String] in
            let s = Int(t) + i * 10
            return ["\(s)|\(s + 5)|\(s - 4)", "\(s + 6)|\(s + 9)|\(s + 6)"]
        }
        XCTAssertEqual(times(db), expected)
        XCTAssertEqual(db.rows("SELECT ts FROM events WHERE kind='hook:deny' ORDER BY ts").compactMap { ($0[0] as? Double).map { Int($0) } },
                       zones.indices.map { Int(t) + $0 * 10 })
        try assertQueriesAnswer("epoch")
    }

    func testLinesWithoutEpochButWithAKeyNeedNoLocalTime() throws {
        for zone in zones {
            let s = Int(now()) - 600, pid = 200 + zones.firstIndex(of: zone)!
            let sampler = try sample("""
            \(stamp(Double(s), zone))\tstart pid=\(pid) wait=4s key=\(pid)-\(s) session= session_name= cwd=/w cmd=true
            \(stamp(Double(s + 5), zone))\tend   pid=\(pid) run=5s rc=0 key=\(pid)-\(s) cmd=true

            """)
            let db = try XCTUnwrap(sampler.db)
            XCTAssertEqual(db.rows("SELECT ended - started, started - queued_at, started FROM tasks WHERE pid=?", [pid]).map { $0.map { Int($0 as? Double ?? -1) } },
                           [[5, 4, s]], zone)
            try assertQueriesAnswer(zone)
        }
    }

    /// Interrupted jobs without `at=` or `run=`, and lines of heavy 0.3: only the local time is left.
    func testLinesWithOnlyLocalTimeNeverEndEarlyOrLieInTheFuture() throws {
        for (i, zone) in zones.enumerated() {
            let s = now() - 600, pid = 300 + i
            let sampler = try sample("""
            \(stamp(s, zone))\tstart pid=\(pid) wait=0s key=\(pid)-\(Int(s)) session= session_name= cwd=/w cmd=a
            \(stamp(s + 5, zone))\tend   pid=\(pid) rc=130(INT) key=\(pid)-\(Int(s)) cmd=a
            \(stamp(s + 10, zone))\tstart pid=\(pid + 50) wait=2s holders=1 cwd=/w cmd=b
            \(stamp(s + 20, zone))\tend   pid=\(pid + 50) run=10s rc=0 cmd=b

            """)
            let db = try XCTUnwrap(sampler.db)
            let rows = db.rows("SELECT started, ended FROM tasks WHERE pid IN (?, ?)", [pid, pid + 50])
            XCTAssertFalse(rows.isEmpty, zone)
            for r in rows {
                let started = try XCTUnwrap(r[0] as? Double), ended = try XCTUnwrap(r[1] as? Double)
                XCTAssertGreaterThanOrEqual(ended, started, zone)
                XCTAssertLessThanOrEqual(ended, Date().timeIntervalSince1970, zone)
            }
            try assertQueriesAnswer(zone)
        }
    }

    func testDaylightSavingChanges() throws {
        // America/New_York 2026: forward on 8 March 07:00 UTC, back on 1 November 06:00 UTC
        for change in [1_772_953_200.0, 1_793_512_800.0] {
            let s = Int(change) - 30, pid = Int(change) % 1000 + 1
            let sampler = try sample("""
            \(stamp(Double(s), "America/New_York"))\tstart pid=\(pid) at=\(s) wait=0s key=\(pid)-\(s) session= session_name= cwd=/w cmd=a
            \(stamp(Double(s + 60), "America/New_York"))\tend   pid=\(pid) at=\(s + 60) run=60s rc=0 key=\(pid)-\(s) cmd=a
            \(stamp(Double(s), "America/New_York"))\tstart pid=\(pid + 1) wait=0s holders=1 cwd=/w cmd=old
            \(stamp(Double(s + 60), "America/New_York"))\tend   pid=\(pid + 1) rc=130(INT) cmd=old

            """, reader: "America/New_York")
            let db = try XCTUnwrap(sampler.db)
            XCTAssertEqual(db.rows("SELECT ended - started FROM tasks WHERE pid=?", [pid]).first?.first as? Double, 60)
            XCTAssertEqual(db.rows("SELECT 1 FROM tasks WHERE ended < started").count, 0)
            for at in [change - 60, change + 120] { try assertQueriesAnswer(now: at, "dst \(Int(change))") }
        }
    }

    /// What a build before `at=` left behind: UTC, Honolulu and Kiritimati callers read by a heavyd in Taipei.
    func testBadRowsAreRestoredOnUpgradeAndNotDuplicated() throws {
        let db = try XCTUnwrap(DB(state + "/stats.db"))
        XCTAssertTrue(db.exec(versionOneSchema))
        let s = now() - 3000
        XCTAssertTrue(JobStore.upgrade(db, live: [], project: { $0 }, now: s))
        XCTAssertTrue(db.run("DELETE FROM meta WHERE k='times_checked'"))
        var expected: [String] = []
        for (i, shift) in [-28800.0, -64800.0, 21600.0].enumerated() {
            let pid = 400 + i, t = s + Double(i * 100)
            func event(_ ts: Double, _ kind: String, _ who: Int, wait: Int? = nil, run: Int? = nil) {
                db.run("INSERT INTO events VALUES (?,?,?,?,?,?,?,?)", [ts, kind, who, wait, run, run.map { _ in 0 }, "/w", "true"])
            }
            // a job with its run time
            event(t + shift, "start", pid, wait: 4)
            event(t + 30 + shift, "end", pid, run: 30)
            db.run("INSERT INTO tasks(key, pid, started, ended, run, rc, queued_at) VALUES(?,?,?,?,30,0,?)", ["\(pid)-\(Int(t))", pid, t, t + 30 + shift, t + shift - 4])
            // interrupted: the run time was worked out from the wrong end; it was sampled until t + 50
            let other = pid + 50
            event(t + 40 + shift, "start", other, wait: 0)
            event(t + 55 + shift, "end", other)
            db.run("INSERT INTO tasks(key, pid, started, ended, run, rc, last_ts, samples, queued_at) VALUES(?,?,?,?,?,130,?,2,?)",
                   ["\(other)-\(Int(t) + 40)", other, t + 40, t + 55 + shift, max(Int(15 + shift), 0), t + 50, t + 40 + shift])
            let cut = shift < 0 || shift > 3000
            expected.append("\(Int(t))|\(Int(t) + 30)|\(Int(t) - 4)")
            expected.append("\(Int(t) + 40)|\(cut ? Int(t) + 50 : Int(t) + 55)|\(Int(t) + 40)")
        }
        db.setMeta("jobs_synced_ts", String(s + 21600 + 300))

        XCTAssertTrue(JobStore.upgrade(db, live: [], project: { $0 }))
        XCTAssertEqual(times(db).sorted(), expected.sorted(), "restored, and no row added")
        XCTAssertNil(db.meta("jobs_synced_ts"))
        try assertQueriesAnswer("repaired")
        XCTAssertTrue(db.run("DELETE FROM meta WHERE k='jobs_synced'"))
        XCTAssertTrue(JobStore.upgrade(db, live: [], project: { $0 }))
        XCTAssertEqual(times(db).count, expected.count)
    }

    /// An older version imports lines into `events` only; their times may lie before what was synced already.
    func testJobsOfAnOlderVersionAreDerivedWhateverTheirTime() throws {
        let db = try XCTUnwrap(DB(state + "/stats.db"))
        XCTAssertTrue(db.exec(versionOneSchema))
        func event(_ ts: Double, _ kind: String, _ pid: Int, run: Int? = nil) {
            db.run("INSERT INTO events VALUES (?,?,?,?,?,?,?,?)", [ts, kind, pid, 0, run, run.map { _ in 0 }, "/w", "p\(pid)"])
        }
        event(50_000, "start", 1)
        event(50_010, "end", 1, run: 10)
        XCTAssertTrue(JobStore.upgrade(db, live: [], project: { $0 }))
        // downgraded: a caller west of the reader
        event(20_000, "start", 2)
        event(20_005, "end", 2, run: 5)
        XCTAssertTrue(JobStore.upgrade(db, live: [], project: { $0 }))
        XCTAssertEqual(db.rows("SELECT pid, ended - started FROM tasks ORDER BY pid").map { $0.map { Int($0 as? Double ?? -1) } }, [[1, 10], [2, 5]])
        // every row gone: numbers start again, and the mark must not hide the new ones
        db.run("DELETE FROM events")
        event(60_000, "start", 3)
        event(60_002, "end", 3, run: 2)
        event(60_003, "start", 4)
        event(60_004, "end", 4, run: 1)
        event(60_005, "start", 5)
        XCTAssertTrue(JobStore.upgrade(db, live: [], project: { $0 }))
        XCTAssertEqual(db.rows("SELECT COUNT(*) FROM tasks").first?.first as? Double, 5)
    }

    /// Rows no version should write must not take heavyd down.
    func testQueriesSurviveReversedFutureAndHugeRows() throws {
        let db = try XCTUnwrap(DB(state + "/stats.db"))
        XCTAssertTrue(db.exec(versionOneSchema))
        XCTAssertTrue(JobStore.upgrade(db, live: [], project: { $0 }))
        let t = now()
        let rows: [(Double, Double?)] = [(t - 100, t - 30_000), (t + 90_000, t + 90_010), (t + 20, t - 20), (0, 1e300),
                                         (-1e300, t - 10), (t - 50, nil), (1e300, 1e300)]
        for (i, (started, ended)) in rows.enumerated() {
            db.run("INSERT INTO tasks(key, pid, started, ended, queued_at, last_ts, samples, peak_rss, peak_cpu, sum_cpu, run) VALUES(?,?,?,?,?,?,1,1e300,1,1,?)",
                   ["\(i + 1)-\(i)", i + 1, started, ended, 1e300, started - 500, ended == nil ? nil : 1e300])
            db.run("INSERT INTO samples VALUES (?,?,1,1e300)", ["\(i + 1)-\(i)", t - 5])
            db.run("INSERT INTO samples VALUES (?,?,1,1)", ["\(i + 1)-\(i)", 1e300])
        }
        db.run("INSERT INTO machine VALUES (?,1,1,1,1)", [t - 10])
        try assertQueriesAnswer("damaged")
    }
}
