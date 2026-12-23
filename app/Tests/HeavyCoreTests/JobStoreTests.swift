// SPDX-License-Identifier: MIT
import XCTest
@testable import HeavyCore

/// The tables as heavy 0.3.2 created them.
let versionOneSchema = """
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
INSERT OR IGNORE INTO meta VALUES ('schema', '1');
"""

/// The writes of heavy 0.3.2, by position where it wrote by position.
private func writeAsVersionOne(_ db: DB, ts: Double) -> Bool {
    let task = db.run("INSERT INTO tasks(key, pid, started, cwd, project, cmd) VALUES(?,?,?,?,?,?) ON CONFLICT(key) DO NOTHING",
                      ["70-\(Int(ts))", 70, ts, "/w/old", "old", "make old"])
    let sample = db.run("INSERT INTO samples VALUES (?,?,?,?)", ["70-\(Int(ts))", ts, 50.0, 100])
    let machine = db.run("INSERT OR REPLACE INTO machine VALUES (?,?,?,?,?)", [ts, 1.0, 50, 1, 0])
    let event = db.run("INSERT INTO events VALUES (?,?,?,?,?,?,?,?)", [ts, "start", 70, 0, nil, nil, "/w/old", "make old"])
    return task && sample && machine && event
}

private func scratch() throws -> String {
    let dir = NSTemporaryDirectory() + "heavycore-jobs-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

private func event(_ db: DB, _ ts: Double, _ kind: String, _ pid: Int, wait: Int? = nil, run: Int? = nil, rc: Int? = nil,
                   cwd: String? = nil, cmd: String) {
    db.run("INSERT INTO events VALUES (?,?,?,?,?,?,?,?)", [ts, kind, pid, wait, run, rc, cwd, cmd])
}

private let project: (String) -> String = { ($0 as NSString).lastPathComponent }

final class JobStoreTests: XCTestCase {
    private var dir = ""
    private var db: DB!

    override func setUpWithError() throws {
        dir = try scratch()
        db = try XCTUnwrap(DB(dir + "/stats.db"))
        XCTAssertTrue(db.exec(versionOneSchema))
    }

    override func tearDownWithError() throws {
        db = nil
        try FileManager.default.removeItem(atPath: dir)
    }

    private func upgrade(live: [(pid: Int, since: Double)] = []) -> Bool { JobStore.upgrade(db, live: live, project: project) }

    private func jobs() -> [String] {
        db.rows("SELECT key, started, ended, queued_at, run, rc, project, cmd FROM tasks ORDER BY started, key").map { row in
            row.map { value -> String in
                if let d = value as? Double { return String(Int(d)) }
                return value as? String ?? "-"
            }.joined(separator: "|")
        }
    }

    private func columns(_ table: String) -> [String] { db.rows("PRAGMA table_info(\(table))").compactMap { $0[1] as? String } }

    func testUpgradeDerivesOneRowPerJobAndRepeatsHarmlessly() {
        // a sampled job, a job shorter than a sample, a pid used twice, a start without end and an end without start
        db.run("INSERT INTO tasks(key, pid, started, ended, cwd, project, cmd, samples) VALUES('10-1000',10,1000,1030,'/w/app','app (wt)','make the whole long command',6)")
        event(db, 1000, "start", 10, wait: 4, cwd: "/w/app", cmd: "make the")
        event(db, 1030, "end", 10, run: 30, rc: 0, cmd: "make the")
        event(db, 2000, "start", 11, wait: 0, cwd: "/w/app", cmd: "true")
        event(db, 2001, "end", 11, run: 1, rc: 1, cmd: "true")
        event(db, 3000, "start", 11, wait: 2, cwd: "/w/other", cmd: "make again")
        event(db, 3003, "end", 11, rc: 130, cmd: "make again")
        event(db, 4000, "start", 12, wait: 0, cwd: "/w/other", cmd: "killed")
        event(db, 5009, "end", 13, run: 9, rc: 0, cmd: "start was pruned")

        XCTAssertTrue(upgrade())
        let expected = [
            "10-1000|1000|1030|996|30|0|app (wt)|make the whole long command",
            "log-11-2000|2000|2001|2000|1|1|app (wt)|true",   // the folder was known from an existing row
            "log-11-3000|3000|3003|2998|3|130|other|make again",
            "log-12-4000|4000|-|4000|-|-|other|killed",
            "log-13-5009|5000|5009|-|9|0||start was pruned",
        ]
        XCTAssertEqual(jobs(), expected)
        XCTAssertEqual(db.meta("schema"), "2")
        XCTAssertEqual(db.meta("jobs_synced"), "8|5009.0|end|13")
        XCTAssertEqual(db.rows("SELECT session_id FROM tasks").compactMap { $0[0] }.count, 0, "old jobs have no session")
        XCTAssertFalse(columns("machine_ext").isEmpty)

        XCTAssertTrue(db.run("DELETE FROM meta WHERE k='jobs_synced'"))
        XCTAssertTrue(upgrade())
        XCTAssertEqual(jobs(), expected, "looking at every event again changes nothing")
    }

    func testOldVersionCanStillWriteAndItsJobsAreDerivedLater() {
        XCTAssertTrue(upgrade())
        XCTAssertEqual(columns("samples"), ["key", "ts", "cpu", "rss"])
        XCTAssertEqual(columns("machine"), ["ts", "busy", "free", "holders", "queue"])
        XCTAssertEqual(columns("events"), ["ts", "kind", "pid", "wait", "run", "rc", "cwd", "cmd"])
        XCTAssertTrue(writeAsVersionOne(db, ts: 9000), "a downgrade must keep working")
        event(db, 9100, "start", 71, wait: 1, cwd: "/w/old", cmd: "short")
        event(db, 9101, "end", 71, run: 1, rc: 0, cmd: "short")
        event(db, 9050, "end", 70, run: 50, rc: 0, cmd: "make old")
        XCTAssertTrue(upgrade())
        XCTAssertEqual(jobs(), ["70-9000|9000|9050|9000|50|0|old|make old", "log-71-9100|9100|9101|9099|1|0|old|short"])
    }

    func testAFailedUpgradeLeavesVersionOneAsItWas() {
        // the upgrade reaches its CREATE TABLE after altering tasks, and that fails here
        XCTAssertTrue(db.exec("CREATE INDEX machine_ext ON events(kind)"))
        XCTAssertFalse(upgrade())
        XCTAssertEqual(db.meta("schema"), "1")
        XCTAssertFalse(columns("tasks").contains("queued_at"))
        XCTAssertTrue(writeAsVersionOne(db, ts: 100))
        XCTAssertTrue(db.exec("DROP INDEX machine_ext"))
        XCTAssertTrue(upgrade())
        XCTAssertTrue(columns("tasks").contains("session_name"))
    }

    func testARunningJobGetsTheSamplersKey() {
        event(db, 6000, "start", 20, wait: 3, cwd: "/w/app", cmd: "sleep")
        XCTAssertTrue(upgrade(live: [(pid: 20, since: 6000.7)]))
        XCTAssertEqual(jobs().map { String($0.prefix(8)) }, ["20-6000|"])
    }

    func testLinesWithAKeyFillTheSamplersRow() throws {
        XCTAssertTrue(upgrade())
        db.run("INSERT INTO tasks(key, pid, started, cwd, project, cmd) VALUES('30-7000',30,7000.4,'/w/app','app','the complete command')")
        let start = try XCTUnwrap(JobRecord.parse(kind: "start", ts: 7001, rest:
            "pid=30 wait=5s holders=1 why=min key=30-7000 session=abc session_name=a%20b%3Dc cwd=/w/app cmd=the"))
        let short = try XCTUnwrap(JobRecord.parse(kind: "start", ts: 7100, rest:
            "pid=30 wait=0s key=30-7100 session= session_name= cwd=/w/app cmd=true key=9-9 rc=7"))
        let end = try XCTUnwrap(JobRecord.parse(kind: "end", ts: 7101, rest: "pid=30 run=1s rc=2 key=30-7100 cmd=true key=9-9 rc=7"))
        XCTAssertEqual(start.sessionName, "a b=c")
        XCTAssertTrue(JobStore.apply(db, [start, short, end], live: [], project: project))
        XCTAssertEqual(jobs(), ["30-7000|7000|-|6995|-|-|app|the complete command",
                                "30-7100|7100|7101|7100|1|2|app|true key=9-9 rc=7"])
        let sessions = db.rows("SELECT session_id, session_name FROM tasks ORDER BY started").map { $0.map { $0 as? String ?? "-" } }
        XCTAssertEqual(sessions, [["abc", "a b=c"], ["", "-"]], "no session id is not the same as not recorded")
    }

    func testAnEndWithoutRunTimeClosesTheLatestStartAndOnlyOnce() {
        XCTAssertTrue(upgrade())
        let records = [JobRecord(isStart: true, ts: 100, pid: 5, cwd: "/w/a", cmd: "one"),
                       JobRecord(isStart: true, ts: 500, pid: 5, cwd: "/w/a", cmd: "two"),
                       JobRecord(isStart: false, ts: 600, pid: 5, rc: 143, cmd: "two")]
        XCTAssertTrue(JobStore.apply(db, records, live: [], project: project))
        XCTAssertTrue(JobStore.apply(db, records, live: [], project: project))
        XCTAssertEqual(jobs(), ["log-5-100|100|-|-|-|-|a|one", "log-5-500|500|600|-|100|143|a|two"])
    }
}

/// The sampler, on real files in a scratch state directory.
final class SamplerJobTests: XCTestCase {
    private var dir = ""
    private var state: String { dir + "/state" }

    override func setUpWithError() throws {
        dir = try scratch()
        try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
        setenv("HEAVY_HOME", state, 1)
        setenv("HEAVY_CONFIG", dir + "/none", 1)
    }

    override func tearDownWithError() throws {
        unsetenv("HEAVY_HOME")
        unsetenv("HEAVY_CONFIG")
        try FileManager.default.removeItem(atPath: dir)
    }

    private func line(_ ts: Double, _ text: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return "\(f.string(from: Date(timeIntervalSince1970: ts)))\t\(text)\n"
    }

    private func sample(_ sampler: Sampler) {
        _ = sampler.tick()
        Thread.sleep(forTimeInterval: 0.6)
        _ = sampler.tick()
    }

    private func count(_ sampler: Sampler, _ sql: String) -> Int { Int(sampler.db?.rows(sql).first?.first as? Double ?? -1) }

    func testImportsShortJobsAcrossARotationAndStoresMachineValues() throws {
        let now = Double(Int(Date().timeIntervalSince1970))
        let log = state + "/heavy.log"
        try line(now - 20, "start pid=41 wait=0s key=41-\(Int(now - 20)) session=s session_name=n cwd=/w/app cmd=first")
            .write(toFile: log, atomically: false, encoding: .utf8)
        let sampler = Sampler()
        sampler.persistInterval = 0.5
        sample(sampler)
        XCTAssertEqual(sampler.db?.meta("schema"), "2")
        XCTAssertEqual(count(sampler, "SELECT COUNT(*) FROM tasks"), 1)
        XCTAssertGreaterThanOrEqual(count(sampler, "SELECT COUNT(*) FROM machine_ext"), 1)
        XCTAssertGreaterThanOrEqual(count(sampler, "SELECT COUNT(*) FROM machine_ext WHERE pressure >= 1 AND swap_total >= 0 AND thermal >= 0"), 1)

        // the end of the first job is written just before the file is rotated
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: log))
        handle.seekToEndOfFile()
        handle.write(Data(line(now - 10, "end   pid=41 run=10s rc=0 key=41-\(Int(now - 20)) cmd=first").utf8))
        try handle.close()
        try FileManager.default.moveItem(atPath: log, toPath: log + ".1")
        try line(now - 5, "end   pid=42 run=1s rc=3 key=42-\(Int(now - 6)) cmd=second").write(toFile: log, atomically: false, encoding: .utf8)
        sample(sampler)
        XCTAssertEqual(count(sampler, "SELECT COUNT(*) FROM tasks WHERE rc IS NOT NULL"), 2)
        XCTAssertEqual(count(sampler, "SELECT rc FROM tasks WHERE pid=42"), 3)
        XCTAssertEqual(count(sampler, "SELECT COUNT(*) FROM events"), 3, "each line once")
    }

    func testSamplesAreKeptSevenDays() throws {
        let sampler = Sampler()
        sampler.persistInterval = 0.5
        let now = Date().timeIntervalSince1970
        for age in [2.0, 6.9, 7.1] { sampler.db?.run("INSERT INTO samples VALUES ('k', ?, 1, 1)", [now - age * 86400]) }
        sample(sampler)
        XCTAssertEqual(count(sampler, "SELECT COUNT(*) FROM samples"), 2)
    }
}
