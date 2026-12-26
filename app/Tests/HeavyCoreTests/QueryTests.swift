// SPDX-License-Identifier: MIT
import XCTest
@testable import HeavyCore

private let fixtureDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path + "/Fixtures/cli"

private typealias Object = [String: Any]

private func objects(_ value: Any?) -> [Object] { value as? [Object] ?? [] }

private func keys(_ answer: Object) -> [String] { objects(answer["jobs"]).compactMap { $0["key"] as? String } }

private func code(_ result: (output: String, status: Int32)) -> String {
    let body = (try? JSONSerialization.jsonObject(with: Data(result.output.utf8))) as? Object
    return "\((body?["error"] as? Object)?["code"] as? String ?? "-") \(result.status)"
}

/// The examples a reader of the output can build against. `HEAVY_WRITE_FIXTURES=1 swift test` rewrites them.
final class ContractTests: XCTestCase {
    func testEveryAnswerMatchesItsExample() throws {
        let s = try QueryScenario()
        defer { s.remove() }
        let running = "4101-\(Int(QueryScenario.now) - 184)"
        let ended = "5009-\(Int(QueryScenario.now) - 1800)"
        let old = "5300-\(Int(QueryScenario.now) - 9 * 86400)"
        let examples: [(String, [String])] = [
            ("stats-now", ["stats", "--json", "--range", "now"]),
            ("stats-1h", ["stats", "--json", "--range", "1h"]),
            ("stats-24h", ["stats", "--json", "--range", "24h"]),
            ("stats-7d", ["stats", "--json", "--range", "7d"]),
            ("stats-30d", ["stats", "--json", "--range", "30d"]),
            ("history", ["history", "--json", "--limit", "12"]),
            ("show-" + running, ["show", "--json", running]),
            ("show-" + ended, ["show", "--json", ended]),
            ("show-" + old, ["show", "--json", old]),
            ("error-not-found", ["show", "--json", "1-2"]),
            ("history-summary-7d", ["history", "--json", "--summary", "--range", "7d"]),
        ]
        let write = ProcessInfo.processInfo.environment["HEAVY_WRITE_FIXTURES"] != nil
        if write { try FileManager.default.createDirectory(atPath: fixtureDir, withIntermediateDirectories: true) }
        for (name, arguments) in examples {
            var context = s.context
            context.calendar = Calendar(identifier: .gregorian)
            context.calendar.timeZone = TimeZone(identifier: "UTC")!
            let output = Query.run(arguments, context).output
            let path = "\(fixtureDir)/\(name).json"
            if write { try (output + "\n").write(toFile: path, atomically: true, encoding: .utf8) }
            let expected = try XCTUnwrap(FileManager.default.contents(atPath: path), "no example \(name)")
            XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? NSDictionary,
                           try JSONSerialization.jsonObject(with: expected) as? NSDictionary, name)
        }
    }
}

final class QueryTests: XCTestCase {
    private var s: QueryScenario!
    private let now = Int(QueryScenario.now)

    override func setUpWithError() throws { s = try QueryScenario() }
    override func tearDown() { s.remove() }

    private func history(_ options: String...) -> Object { s.answer(["history", "--json", "--limit", "200"] + options) }
    private func stats(_ range: String) -> Object { s.answer(["stats", "--json", "--range", range]) }

    func testJobs() throws {
        let answer = stats("now")
        let running = objects(answer["running"]), queued = objects(answer["queued"])
        XCTAssertEqual(running.compactMap { $0["pid"] as? Int }, [4102, 4101, 4103], "by start")
        XCTAssertEqual(queued.compactMap { $0["pid"] as? Int }, [4201, 4202, 4203], "by queue order")
        XCTAssertNil(answer["series"])
        XCTAssertNil(answer["top"])
        XCTAssertEqual(running[1]["wait_seconds"] as? Int, 12)
        XCTAssertEqual(running[1]["cpu_cores"] as? Double, 5.2)
        XCTAssertTrue(running[1]["cpu_cores_peak"] is NSNull, "`now` does not open the database")
        XCTAssertTrue(running[2]["cpu_cores"] is NSNull, "3 s old: not measured")
        XCTAssertEqual((running[2]["session"] as? Object)?["status"] as? String, "unrecorded")
        XCTAssertEqual((queued[0]["session"] as? Object)?["name"] as? String, "Report export fix")
        XCTAssertEqual((queued[1]["session"] as? Object)?["status"] as? String, "none")
        XCTAssertEqual(queued[1]["command"] as? String, "curl https://•••@example.com/x")
        XCTAssertEqual(queued[1]["command_redacted"] as? Bool, true)
        XCTAssertEqual((queued[2]["session"] as? Object)?["status"] as? String, "unrecorded")
        XCTAssertEqual(queued[2]["cwd"] as? String, "/Users/demo/code/sample-app", "an old ticket: from the sampler")
        XCTAssertEqual(queued[2]["state"] as? String, "queued")
        XCTAssertTrue(queued[2]["started_at"] is NSNull)
        XCTAssertEqual((answer["sampler"] as? Object)?["state"] as? String, "heavyd")
        XCTAssertEqual((answer["blocked_by"] as? [String]), [], "nothing blocks: the head starts")
        s.values["MAX"] = "3"
        XCTAssertEqual(stats("now")["blocked_by"] as? [String], ["max-jobs"])
    }

    func testBumpedJobsComeFirstAndStuckIsReported() throws {
        try FileManager.default.createDirectory(atPath: s.dir + "/prio", withIntermediateDirectories: true)
        try "".write(toFile: s.dir + "/prio/\(now)-0004203", atomically: true, encoding: .utf8)
        s.values["STUCK_SECS"] = "60"
        try "\(now) 61\n".write(toFile: s.dir + "/awake/4101-\(now - 184)", atomically: true, encoding: .utf8)
        let answer = stats("now")
        XCTAssertEqual(objects(answer["queued"]).compactMap { $0["pid"] as? Int }, [4203, 4201, 4202])
        XCTAssertEqual(objects(answer["running"]).compactMap { $0["stuck"] as? Bool }, [false, true, false])
    }

    func testResultsSessionsAndNames() {
        func first(_ pid: Int) -> Object { objects(history()["jobs"]).first { $0["pid"] as? Int == pid } ?? [:] }
        XCTAssertEqual(first(5001)["result"] as? String, "ok")
        XCTAssertEqual(first(5003)["result"] as? String, "failed")
        XCTAssertEqual(first(5003)["exit_code"] as? Int, 1)
        XCTAssertEqual(first(5004)["result"] as? String, "interrupted")
        XCTAssertEqual(first(5008)["result"] as? String, "unknown")
        XCTAssertTrue(first(4101)["result"] is NSNull)
        XCTAssertEqual((first(5005)["session"] as? Object)?["status"] as? String, "unnamed")
        XCTAssertEqual((first(5006)["session"] as? Object)?["status"] as? String, "none")
        XCTAssertEqual((first(5102)["session"] as? Object)?["status"] as? String, "known")
        XCTAssertEqual(first(5007)["project"] as? String, "sample-admin")
        XCTAssertEqual(first(5007)["worktree"] as? String, "export")
        XCTAssertEqual(first(5007)["command"] as? String, "GITHUB_TOKEN=••• pnpm install")
        XCTAssertEqual(first(5007)["command_label"] as? String, "pnpm install")
        XCTAssertTrue(first(5006)["core_hours"] is NSNull)
        // the name of the time of the run; today's name is separate
        let renamed = s.answer(["show", "--json", "5004-\(now - 30000)"])
        XCTAssertEqual(((renamed["job"] as? Object)?["session"] as? Object)?["name"] as? String, "Payment flow")
        XCTAssertEqual(renamed["session_current_name"] as? String, "Payment flow refactor")
    }

    func testStoppedJobsAreNeitherFailedNorInterrupted() throws {
        let now = Int(QueryScenario.now)
        let stopped = ["5003-\(now - 40000)", "5004-\(now - 30000)"]
        try FileManager.default.createDirectory(atPath: s.dir + "/stopped", withIntermediateDirectories: true)
        for key in stopped { try "".write(toFile: s.dir + "/stopped/" + key, atomically: true, encoding: .utf8) }
        let jobs = objects(history("--result", "stopped")["jobs"])
        XCTAssertEqual(jobs.map { $0["result"] as? String }, ["stopped", "stopped"])
        XCTAssertEqual(keys(history("--result", "stopped")), stopped.reversed())
        XCTAssertEqual(history("--result", "interrupted")["matched"] as? Int, 0)
        XCTAssertEqual(history("--result", "failed")["matched"] as? Int, 0)
    }

    func testFilters() {
        XCTAssertEqual(history()["matched"] as? Int, 27)
        XCTAssertEqual(keys(history("--result", "running")).map { String($0.prefix(4)) }, ["4101", "4102"])
        XCTAssertEqual(keys(history("--result", "failed")), ["5003-\(now - 40000)"])
        XCTAssertEqual(keys(history("--result", "interrupted")), ["5004-\(now - 30000)"])
        XCTAssertEqual(keys(history("--result", "unknown")), ["5008-\(now - 3500)"])
        XCTAssertFalse(keys(history("--result", "ok")).contains("4101-\(now - 184)"))
        XCTAssertEqual(history("--session", QueryScenario.reports.id)["matched"] as? Int, 2)
        XCTAssertEqual(history("--session", "none")["matched"] as? Int, 6)
        XCTAssertEqual(history("--session", "unrecorded")["matched"] as? Int, 6)
        XCTAssertEqual(history("--project", "sample-admin")["matched"] as? Int, 4, "its worktrees too")
        XCTAssertEqual(history("--project", "sample")["matched"] as? Int, 0)
        XCTAssertFalse(keys(history("--min-run", "10")).contains("5006-\(now - 9000)"))
        XCTAssertEqual(history("--min-run", "3600")["matched"] as? Int, 1)
        // overlap: started before the window and still inside it
        XCTAssertEqual(keys(history("--from", "\(now - 59000)", "--to", "\(now - 58000)")),
                       ["5002-\(now - 61000)"])
        XCTAssertEqual(history("--search", "PLAYWRIGHT")["matched"] as? Int, 1)
        XCTAssertEqual(history("--search", "Member area")["matched"] as? Int, 3)
    }

    func testSearchTreatsWildcardsAndQuotesAsText() {
        s.job(6001, ago: 100, run: 1, project: "odd", cmd: #"echo 100% a_b c\d it's"#, sampled: false)
        for text in ["100%", "a_b", #"c\d"#, "it's", "%", "_b", "\\"] {
            XCTAssertEqual(keys(history("--search", text)).filter { $0.hasPrefix("6001") }.count, 1, text)
        }
        XCTAssertEqual(history("--search", "%")["matched"] as? Int, 1)
        XCTAssertEqual(history("--search", "' OR 1=1 --")["matched"] as? Int, 0)
        XCTAssertEqual(code(s.run("history", "--json", "--search", String(repeating: "a", count: 201))), "USAGE 2")
    }

    /// Whether something matches must not tell what is hidden: filters see the text as it is shown.
    func testFiltersCannotFindHiddenText() {
        s.job(6001, ago: 500, run: 60, project: "vault", cmd: "deploy --token hunter2secret --verbose", session: QueryScenario.shop.id,
              name: "rotate API_KEY=zzsecretzz")
        s.job(6002, ago: 400, run: 60, project: "vault", cmd: "psql postgres://admin:pa55word@db/x")
        s.db.run("UPDATE tasks SET cwd='/srv/API_KEY=dirsecret', project='proj PASSWORD=projsecret' WHERE pid=6002")
        for hidden in ["hunter2", "secretzz", "pa55", "admin:", "dirsecret", "projsecret"] {
            let answer = history("--search", hidden)
            XCTAssertEqual(answer["matched"] as? Int, 0, hidden)
            XCTAssertEqual(keys(answer).count, 0, hidden)
        }
        XCTAssertEqual(history("--project", "proj PASSWORD=projsecret")["matched"] as? Int, 0)
        XCTAssertEqual(history("--project", "proj PASSWORD=•••")["matched"] as? Int, 1)
        XCTAssertEqual(history("--search", "--token •••")["matched"] as? Int, 1)
        XCTAssertEqual(history("--search", "API_KEY=•••")["matched"] as? Int, 2)
        XCTAssertEqual(history("--search", "deploy")["matched"] as? Int, 1)
        for range in ["1h", "24h", "7d", "30d", "now"] {
            let out = s.run("stats", "--json", "--range", range).output
            for hidden in ["secretzz", "projsecret", "dirsecret", "pa55"] { XCTAssertFalse(out.contains(hidden), "\(range) \(hidden)") }
        }
        let all = s.run("history", "--json", "--limit", "200").output
        for hidden in ["hunter2", "secretzz", "pa55", "dirsecret", "projsecret"] { XCTAssertFalse(all.contains(hidden), hidden) }
        let shown = s.run("show", "--json", "6001-\(Int(QueryScenario.now - 500))").output
        XCTAssertFalse(shown.contains("secretzz") || shown.contains("hunter2"))
        XCTAssertTrue(shown.contains("\"command_redacted\":true"))
    }

    func testQueuedCommandOfTheGate() {
        XCTAssertEqual(Sampler.command(of: ["bash", "/usr/local/bin/heavy", "--", "tool", "--password", "two words", "x"]),
                       "tool --password ••• x")
        XCTAssertEqual(Sampler.command(of: ["bash", "/a b/heavy", "env", "TOKEN=a b"]), "env TOKEN=•••")
    }

    func testPagingNeitherRepeatsNorSkips() {
        // several jobs of the same second
        for pid in 7001...7005 { s.job(pid, ago: 40000, run: 1, project: "same", cmd: "true", sampled: false) }
        var seen: [String] = []
        var cursor: String? = nil
        repeat {
            let page = s.answer(["history", "--json", "--limit", "4"] + (cursor.map { ["--cursor", $0] } ?? []))
            XCTAssertEqual(page["matched"] as? Int, 32 + (seen.isEmpty ? 0 : 1))
            seen += keys(page)
            cursor = page["next_cursor"] as? String
            // a job that starts while pages are loaded must not move the later pages
            if seen.count == 4 { s.job(7999, ago: 1, run: nil, rc: nil, project: "new", cmd: "make", sampled: false) }
        } while cursor != nil
        XCTAssertEqual(seen.count, 32)
        XCTAssertEqual(Set(seen).count, 32)
    }

    func testSeries() throws {
        for (range, bucket, count) in [("1h", 15, 240), ("24h", 300, 288), ("7d", 1800, 336), ("30d", 3600, 720)] {
            let answer = stats(range)
            let spec = try XCTUnwrap(answer["range"] as? Object)
            XCTAssertEqual(spec["bucket_seconds"] as? Int, bucket)
            XCTAssertEqual(spec["count"] as? Int, count)
            XCTAssertEqual((spec["from"] as? Int).map { $0 % bucket }, 0)
            XCTAssertEqual((spec["to"] as! Int) - (spec["from"] as! Int), bucket * count)
            XCTAssertGreaterThan(spec["to"] as! Int, now)
            let series = try XCTUnwrap(answer["series"] as? [String: [Any]])
            XCTAssertEqual(series.count, 11)
            XCTAssertEqual(answer["from"] as? Int, spec["from"] as? Int)
            XCTAssertTrue(series.values.allSatisfy { $0.count == count })
            let lanes = objects(answer["lanes"])
            XCTAssertTrue(lanes.allSatisfy { ($0["active"] as? [Int])?.count == count })
            XCTAssertEqual(((answer["lanes_other"] as? Object)?["active"] as? [Int])?.count, count)
        }
        // asleep: no machine rows, so null and not zero
        let day = stats("24h")
        let series = try XCTUnwrap(day["series"] as? [String: [Any]])
        let from = try XCTUnwrap((day["range"] as? Object)?["from"] as? Int)
        let asleep = (now - 46000 - from) / 300, awake = (now - 100_00 - from) / 300
        for name in ["cpu_avg", "cpu_max", "cpu_jobs", "memory_free_avg", "pressure_max"] { XCTAssertTrue(series[name]![asleep] is NSNull, name) }
        XCTAssertEqual(series["cpu_jobs"]![awake] as? Int, 0, "sampled, nothing running: zero")
        XCTAssertEqual(series["cpu_max"]![(now - 59500 - from) / 300] as? Int, 18)
        XCTAssertEqual(series["pressure_max"]![(now - 21000 - from) / 300] as? Int, 2)
        // a bucket keeps its value when read a moment later
        let later = try JSONSerialization.jsonObject(with: Data(Query.run(["stats", "--json", "--range", "24h"], s.context(at: QueryScenario.now + 300)).output.utf8)) as! Object
        let shifted = (later["series"] as! [String: [Any]])["cpu_avg"]!
        XCTAssertEqual(shifted[99] as? NSNumber, series["cpu_avg"]![100] as? NSNumber)
    }

    func testNarrowerBuckets() throws {
        for (range, bucket, count) in [("1h", 5, 720), ("24h", 60, 1440), ("7d", 600, 1008)] {
            let coarse = stats(range)
            let answer = s.answer(["stats", "--json", "--range", range, "--bucket", String(bucket)])
            let spec = try XCTUnwrap(answer["range"] as? Object)
            XCTAssertEqual(spec["bucket_seconds"] as? Int, bucket)
            XCTAssertEqual(answer["bucket_seconds"] as? Int, bucket)
            XCTAssertEqual(spec["count"] as? Int, count)
            XCTAssertEqual((spec["to"] as! Int) - (spec["from"] as! Int), bucket * count)
            XCTAssertGreaterThan(spec["to"] as! Int, now)
            let series = try XCTUnwrap(answer["series"] as? [String: [Any]])
            XCTAssertEqual(series.count, 11)
            XCTAssertTrue(series.values.allSatisfy { $0.count == count })
            let lanes = objects(answer["lanes"])
            XCTAssertFalse(lanes.isEmpty)
            XCTAssertTrue(lanes.allSatisfy { ($0["active"] as? [Int])?.count == count })
            XCTAssertEqual(((answer["lanes_other"] as? Object)?["active"] as? [Int])?.count, count)
            // the ranking does not depend on the bucket
            XCTAssertEqual(answer["top"] as? NSDictionary, coarse["top"] as? NSDictionary)
        }
    }

    func testBeforeTheOldestSampleJobCpuIsUnknown() {
        s.db.run("DELETE FROM samples WHERE ts < ?", [QueryScenario.now - 3 * 86400])
        let series = stats("7d")["series"] as! [String: [Any]]
        XCTAssertTrue(series["cpu_jobs"]![10] is NSNull)
        XCTAssertFalse(series["cpu_avg"]![10] is NSNull)
    }

    func testRankingAndCaps() throws {
        let answer = stats("24h")
        let lanes = objects(answer["lanes"])
        XCTAssertEqual(lanes.count, 6)
        XCTAssertEqual(lanes[0]["name"] as? String, "Member area redesign", "8 cores for an hour")
        XCTAssertEqual(lanes.map { $0["core_hours"] as? Double ?? Double($0["core_hours"] as? Int ?? -1) }.sorted(by: >),
                       lanes.map { $0["core_hours"] as? Double ?? Double($0["core_hours"] as? Int ?? -1) })
        XCTAssertGreaterThan((answer["lanes_other"] as? Object)?["count"] as? Int ?? 0, 0)
        let top = try XCTUnwrap(answer["top"] as? Object)
        XCTAssertEqual((top["sessions"] as? [Any])?.count, 4)
        XCTAssertLessThanOrEqual((top["projects"] as? [Any])?.count ?? 99, 8)
        XCTAssertEqual((top["none"] as? Object)?["jobs"] as? Int, 6)
        for pid in 8001...8060 {
            try s.holder(pid, ago: 100, project: "p\(pid)", cmd: "make", session: ("s\(pid)", "n"), wait: 0)
            try s.ticket(pid + 100, ago: 10, lines: "")
            s.job(pid + 200, ago: 100, run: 1, project: "p\(pid)", cmd: "true", session: "s\(pid)", name: "n", sampled: false)
        }
        let full = stats("24h")
        XCTAssertEqual(objects(full["running"]).count, 50)
        XCTAssertEqual(objects(full["queued"]).count, 50)
        XCTAssertEqual((full["top"] as? Object).flatMap { $0["sessions"] as? [Any] }?.count, 8)
        XCTAssertEqual((full["top"] as? Object).flatMap { $0["projects"] as? [Any] }?.count, 8)
    }

    func testNewSeriesAndCores() throws {
        let day = stats("24h")
        let series = try XCTUnwrap(day["series"] as? [String: [Any]])
        XCTAssertEqual(series["swap_used"]?.compactMap { $0 as? Int }.max(), 3_435_973_837)
        XCTAssertEqual(series["disk_free"]?.compactMap { $0 as? Int }.min(), 307_000_000_000)
        XCTAssertEqual(series["thermal_max"]?.compactMap { $0 as? Int }.max(), 0)
        let cores = objects((day["machine"] as? Object)?["cores_busy"])
        XCTAssertEqual(cores.count, 18)
        XCTAssertEqual(cores[0]["group"] as? String, "Performance")
        XCTAssertEqual(cores[17]["group"] as? String, "Super")
        XCTAssertEqual(cores[1]["busy"] as? Double, 0.2)
    }

    func testCoreGroups() {
        let levels = [(name: "Super", cores: 2), (name: "Performance", cores: 4)]
        XCTAssertEqual(SystemRead.coreGroups(levels: levels, clusters: ["M", "M", "M", "M", "P", "P"]),
                       ["Performance", "Performance", "Performance", "Performance", "Super", "Super"])
        XCTAssertEqual(SystemRead.coreGroups(levels: levels, clusters: ["M", "P"]), [], "counts do not add up")
        XCTAssertEqual(SystemRead.coreGroups(levels: [], clusters: []), [])
    }

    func testCurve() throws {
        let whole = s.answer(["show", "--json", "5002-\(now - 61000)"])
        let samples = try XCTUnwrap(whole["samples"] as? Object)
        XCTAssertEqual(whole["samples_status"] as? String, "ok")
        let cpu = try XCTUnwrap(samples["cpu"] as? [Any])
        XCTAssertLessThanOrEqual(cpu.count, 300)
        XCTAssertGreaterThan(cpu.count, 250)
        XCTAssertEqual((samples["memory_bytes"] as? [Any])?.count, cpu.count)
        XCTAssertEqual(cpu.compactMap { $0 as? Int }.count, cpu.count, "no holes, 8 cores throughout")
        // uneven spacing leaves no hole, a sleep does; merged memory keeps the peak
        s.job(6100, ago: 1000, run: 100, project: "p", cmd: "make", sampled: false)
        for (offset, rss) in [(5, 10), (16, 90), (22, 10), (80, 10)] {
            s.db.run("INSERT INTO samples VALUES (?,?,?,?)", ["6100-\(now - 1000)", Double(now - 1000 + offset), 100.0, rss])
        }
        let curve = try XCTUnwrap(s.answer(["show", "--json", "6100-\(now - 1000)"])["samples"] as? Object)
        let values = try XCTUnwrap(curve["cpu"] as? [Any]).map { $0 is NSNull ? "-" : "x" }.joined()
        XCTAssertEqual(values, "xxxx-----------x")
        XCTAssertEqual(curve["bucket_seconds"] as? Int, 5)
        XCTAssertEqual((curve["memory_bytes"] as? [Any])?[2] as? Int, 90 * 1024)
    }

    func testSampleStatus() {
        func status(_ key: String) -> String? { s.answer(["show", "--json", key])["samples_status"] as? String }
        XCTAssertEqual(status("5006-\(now - 9000)"), "too_short")
        XCTAssertEqual(status("5300-\(now - 9 * 86400)"), "expired")
        XCTAssertEqual(status("4103-\(now - 3)"), "too_short")
        XCTAssertEqual(status("queue-4201-\(now - 700)"), "none")
        s.job(6200, ago: 500, run: 60, project: "p", cmd: "x", sampled: false)
        XCTAssertEqual(status("6200-\(now - 500)"), "none")
    }

    func testCommandLengths() {
        s.job(6300, ago: 100, run: 10, project: "p", cmd: "make " + String(repeating: "a", count: 5000))
        let listed = objects(history()["jobs"]).first { $0["pid"] as? Int == 6300 }!
        XCTAssertEqual((listed["command"] as? String)?.count, 200)
        XCTAssertEqual(listed["command_truncated"] as? Bool, true)
        let shown = s.answer(["show", "--json", "6300-\(now - 100)"])["job"] as! Object
        XCTAssertEqual((shown["command"] as? String)?.count, 4000)
        // redacted first, cut after: no half of a secret remains
        s.job(6301, ago: 90, run: 10, project: "p", cmd: "x " + String(repeating: "a", count: 190) + " ghp_" + String(repeating: "b", count: 40))
        let cut = objects(history()["jobs"]).first { $0["pid"] as? Int == 6301 }!
        XCTAssertFalse((cut["command"] as! String).contains("ghp_"))
        // only the log saw this one: it was cut there, inside a secret
        s.job(6302, ago: 80, run: 1, project: "p", cmd: String(repeating: "a", count: 180) + " postgres://admin:hunt", sampled: false)
        let logged = objects(history()["jobs"]).first { $0["pid"] as? Int == 6302 }!
        XCTAssertFalse((logged["command"] as! String).contains("hunt"))
        XCTAssertEqual(logged["command_truncated"] as? Bool, true)
    }

    func testUsage() {
        for arguments in [["nonsense"], [], ["stats", "--json"], ["stats", "--range", "1h"], ["stats", "--json", "--range", "2h"],
                          ["history", "--json", "--limit", "0"], ["history", "--json", "--limit", "201"], ["history", "--json", "--bogus", "1"],
                          ["history", "--json", "--cursor", "x"], ["history", "--json", "--result", "good"], ["history", "--json", "--from", "soon"],
                          ["show", "--json"], ["show", "--json", "a;b"],
                          ["stats", "--json", "--range", "24h", "--bucket", "5"], ["stats", "--json", "--range", "24h", "--bucket", "300"],
                          ["stats", "--json", "--range", "1h", "--bucket", "60"], ["stats", "--json", "--range", "7d", "--bucket", "0600"],
                          ["stats", "--json", "--range", "30d", "--bucket", "3600"], ["stats", "--json", "--range", "now", "--bucket", "5"],
                          ["stats", "--json", "--range", "24h", "--bucket", "x"], ["stats", "--json", "--range", "24h", "--bucket"]] {
            XCTAssertEqual(code(Query.run(arguments, s.context)), "USAGE 2", "\(arguments)")
        }
        XCTAssertEqual(code(s.run("show", "--json", "queue-1-2")), "NOT_FOUND 3")
    }

    func testSamplerStates() throws {
        try FileManager.default.removeItem(atPath: DaemonLink.heartbeatPath(s.dir))
        func sampler() -> String { (stats("now")["sampler"] as! Object)["state"] as! String }
        XCTAssertEqual(sampler(), "none")
        XCTAssertTrue(stats("now")["machine"] is NSNull)
        XCTAssertTrue(objects(stats("24h")["running"]).allSatisfy { $0["cpu_cores"] is NSNull })
        let fd = open(DaemonLink.samplerLockPath(s.dir), O_CREAT | O_RDWR, 0o600)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(sampler(), "app")
        let machine = try XCTUnwrap(stats("now")["machine"] as? Object, "the app publishes no snapshot: the last row")
        XCTAssertEqual(machine["memory_free_pct"] as? Int, 70)
    }
}

final class QueryDatabaseTests: XCTestCase {
    private func files(_ dir: String) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir).sorted() }

    func testNoDatabaseCreatesNothing() throws {
        let s = try QueryScenario(history: false)
        defer { s.remove() }
        for name in try files(s.dir) { try FileManager.default.removeItem(atPath: s.dir + "/" + name) }
        XCTAssertEqual(code(s.run("history", "--json")), "NO_DATA 69")
        XCTAssertEqual(code(s.run("stats", "--json", "--range", "24h")), "NO_DATA 69")
        XCTAssertEqual(code(s.run("show", "--json", "1-2")), "NO_DATA 69")
        XCTAssertEqual(s.run("stats", "--json", "--range", "now").status, 0)
        XCTAssertEqual(try files(s.dir), [])
    }

    func testADatabaseWithoutItsWalFilesIsReadAndNotChanged() throws {
        let s = try QueryScenario(history: false)
        defer { s.remove() }
        XCTAssertTrue(s.db.exec("PRAGMA wal_checkpoint(TRUNCATE)"))
        // a copy of the database file alone, as a backup or a restore leaves it
        let copy = s.dir + "/copy"
        try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: s.dir + "/stats.db", toPath: copy + "/stats.db")
        s.values["HOME"] = copy
        let before = try Data(contentsOf: URL(fileURLWithPath: copy + "/stats.db"))
        XCTAssertEqual(s.run("history", "--json").status, 0)
        XCTAssertEqual(s.run("stats", "--json", "--range", "24h").status, 0)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy + "/stats.db")), before)
    }

    func testOldUnreadableAndBusyDatabases() throws {
        let s = try QueryScenario(history: false)
        defer { s.remove() }
        s.db.setMeta("schema", "1")
        XCTAssertEqual(code(s.run("history", "--json")), "DB_OUTDATED 69")
        XCTAssertEqual(s.db.meta("schema"), "1", "a query never upgrades")
        s.db.setMeta("schema", "2")
        // without a write-ahead log a writer's lock keeps readers out
        XCTAssertTrue(s.db.exec("PRAGMA journal_mode=DELETE"))
        XCTAssertTrue(s.db.exec("BEGIN EXCLUSIVE"))
        XCTAssertEqual(code(s.run("history", "--json")), "DB_BUSY 75")
        XCTAssertTrue(s.db.exec("ROLLBACK"))
        XCTAssertTrue(s.db.exec("DROP TABLE samples"))
        XCTAssertEqual(code(s.run("stats", "--json", "--range", "24h")), "DB_UNREADABLE 69", "a failed statement is not an empty result")
        try "not a database at all, just text".write(toFile: s.dir + "/stats.db", atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(atPath: s.dir + "/stats.db-wal")
        try? FileManager.default.removeItem(atPath: s.dir + "/stats.db-shm")
        XCTAssertEqual(code(s.run("history", "--json")), "DB_UNREADABLE 69")
    }
}

/// Query times on a large history. The bounds are four times the targets, which include starting the process.
final class QueryPerformanceTests: XCTestCase {
    func testLargeHistory() throws {
        let s = try QueryScenario(history: false)
        defer { s.remove() }
        let now = QueryScenario.now
        s.db.exec("BEGIN")
        for i in 0..<60_000 {
            let started = now - Double(i) * 120
            s.db.run("""
            INSERT INTO tasks(key, pid, started, ended, cwd, project, cmd, samples, peak_cpu, sum_cpu, peak_rss, queued_at, run, rc, session_id, session_name)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, ["\(i)-\(Int(started))", i, started, started + 30, "/w/p\(i % 40)", "p\(i % 40)", "pnpm test --shard \(i)", 6, 300.0, 1200.0,
                  1000, started - 1, 30, 0, "s\(i % 150)", "session \(i % 150)"])
        }
        for i in 0..<300_000 {
            let job = i / 5
            let started = now - Double(job) * 120
            s.db.run("INSERT INTO samples VALUES (?,?,?,?)", ["\(job)-\(Int(started))", started + Double(i % 5) * 5, 200.0, 1000])
        }
        for i in 0..<120_000 { s.db.run("INSERT INTO machine VALUES (?,?,?,?,?)", [now - Double(i) * 5, 4.0, 70, 1, 0]) }
        s.db.exec("COMMIT")
        let cases: [([String], Double)] = [
            (["stats", "--json", "--range", "now"], 320), (["stats", "--json", "--range", "1h"], 1000),
            (["stats", "--json", "--range", "24h"], 1000), (["stats", "--json", "--range", "7d"], 1000),
            (["stats", "--json", "--range", "30d"], 1000),
            (["stats", "--json", "--range", "1h", "--bucket", "5"], 1000), (["stats", "--json", "--range", "24h", "--bucket", "60"], 1000),
            (["stats", "--json", "--range", "7d", "--bucket", "600"], 1000),
            (["history", "--json", "--limit", "200"], 600), (["history", "--json", "--search", "shard 599"], 600),
            (["show", "--json", "0-\(Int(now))"], 400),
        ]
        for (arguments, bound) in cases {
            let start = CFAbsoluteTimeGetCurrent()
            let result = Query.run(arguments, s.context)
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
            print("query \(arguments.joined(separator: " ")): \(Int(ms)) ms, \(result.output.utf8.count) bytes")
            XCTAssertEqual(result.status, 0, "\(arguments)")
            XCTAssertLessThan(ms, bound, "\(arguments)")
            XCTAssertLessThan(result.output.utf8.count, 256 * 1024, "\(arguments)")
        }
    }
}
