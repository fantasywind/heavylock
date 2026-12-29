// `history --summary` against the list: what it counts is what the list shows under the same filters.
// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import HeavyCore

private typealias Object = [String: Any]

private func calendar(_ zone: String) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: zone)!
    return calendar
}

final class HistorySummaryTests: XCTestCase {
    private var s: QueryScenario!

    override func setUpWithError() throws { s = try QueryScenario() }
    override func tearDown() { s.remove() }

    private func ask(_ arguments: [String], zone: String = "UTC") throws -> (object: Object, status: Int32) {
        var context = s.context
        context.calendar = calendar(zone)
        let result = Query.run(arguments, context)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? Object)
        return (object, result.status)
    }

    private func summary(_ range: String, _ options: [String] = []) throws -> Object {
        let answer = try ask(["history", "--json", "--summary", "--range", range] + options)
        XCTAssertEqual(answer.status, 0, "\(answer.object)")
        return answer.object
    }

    private func matched(_ options: [String]) throws -> Int {
        try XCTUnwrap(try ask(["history", "--json"] + options).object["matched"] as? Int)
    }

    private func list(_ options: [String]) throws -> [Object] {
        try XCTUnwrap(try ask(["history", "--json", "--limit", "200"] + options).object["jobs"] as? [Object])
    }

    func testTheCountsAreThoseOfTheList() throws {
        let filters: [[String]] = [
            [], ["--project", "sample-shop"], ["--session", QueryScenario.shop.id], ["--min-run", "300"], ["--min-wait", "1"],
            ["--search", "pnpm"],
        ]
        for range in ["24h", "7d", "30d"] {
            for filter in filters {
                let answer = try summary(range, filter)
                let span = try XCTUnwrap(answer["range"] as? Object)
                let from = "\(try XCTUnwrap(span["from"] as? Int))"
                let to = "\(try XCTUnwrap(span["to"] as? Int))"
                let within = filter + ["--started-from", from, "--started-to", to]
                let totals = try XCTUnwrap(answer["totals"] as? [String: Int])
                for outcome in HistorySummary.outcomes {
                    XCTAssertEqual(totals[outcome], try matched(within + ["--result", outcome]), "\(range) \(filter) \(outcome)")
                }
                XCTAssertEqual(answer["jobs"] as? Int, try matched(within), "\(range) \(filter)")
            }
        }
    }

    func testAStoppedJobIsCountedAsStoppedAndNothingElse() throws {
        let before = try XCTUnwrap(try summary("30d")["totals"] as? [String: Int])
        let keys = try list(["--result", "interrupted"]).compactMap { $0["key"] as? String }
        try FileManager.default.createDirectory(atPath: s.dir + "/stopped", withIntermediateDirectories: true)
        for key in keys { try "".write(toFile: s.dir + "/stopped/" + key, atomically: true, encoding: .utf8) }
        let after = try XCTUnwrap(try summary("30d")["totals"] as? [String: Int])
        XCTAssertFalse(keys.isEmpty)
        XCTAssertEqual(before["stopped"], 0)
        XCTAssertEqual(after["interrupted"], 0)
        XCTAssertEqual(after["stopped"], before["interrupted"])
        XCTAssertEqual(after["stopped"], try matched(["--result", "stopped"]))
    }

    func testEveryBucketHoldsTheJobsThatStartedInIt() throws {
        let answer = try summary("24h")
        let starts = try XCTUnwrap(answer["bucket_starts"] as? [Int])
        let buckets = try XCTUnwrap(answer["buckets"] as? [String: [Int]])
        XCTAssertEqual(starts.count, 24)
        XCTAssertEqual(Set(zip(starts.dropFirst(), starts).map { $0 - $1 }), [3600])
        XCTAssertTrue(starts[23] <= Int(QueryScenario.now) && Int(QueryScenario.now) < starts[23] + 3600)
        for (index, start) in starts.enumerated() {
            let count = buckets.values.reduce(0) { $0 + $1[index] }
            XCTAssertEqual(count, try matched(["--started-from", "\(start)", "--started-to", "\(start + 3600)"]), "hour \(index)")
        }
    }

    func testWaitsCoreHoursAndProjects() throws {
        let answer = try summary("30d")
        let span = try XCTUnwrap(answer["range"] as? Object)
        let jobs = try list(["--started-from", "\(try XCTUnwrap(span["from"] as? Int))"])
        let waits = jobs.compactMap { $0["wait_seconds"] as? Int }.sorted()
        let median = Double(waits[(waits.count - 1) / 2] + waits[waits.count / 2]) / 2
        XCTAssertEqual(try XCTUnwrap(answer["wait_median_seconds"] as? Double), median, accuracy: 0.001)
        let hours = jobs.compactMap { $0["core_hours"] as? Double }.reduce(0, +)
        XCTAssertEqual(try XCTUnwrap(answer["core_hours"] as? Double), hours, accuracy: 0.01)
        let projects = try XCTUnwrap(answer["projects"] as? [String])
        XCTAssertEqual(Set(projects), Set(jobs.compactMap { $0["project"] as? String }))
        XCTAssertEqual(try summary("30d", ["--project", "sample-shop"])["projects"] as? [String], projects,
                       "the choices do not narrow with the choice")
    }

    func testAnEmptyRangeHasNoMedian() throws {
        let answer = try summary("7d", ["--search", "no such job"])
        XCTAssertEqual(answer["jobs"] as? Int, 0)
        XCTAssertTrue(answer["wait_median_seconds"] is NSNull)
        XCTAssertEqual(answer["core_hours"] as? Int, 0)
    }

    func testMinWaitKeepsJobsThatWaitedAtLeastThatLong() throws {
        let all = try list([])
        for minimum in [1, 12, 40, 41] {
            let expected = all.filter { ($0["wait_seconds"] as? Int ?? -1) >= minimum }.compactMap { $0["key"] as? String }
            XCTAssertEqual(try list(["--min-wait", "\(minimum)"]).compactMap { $0["key"] as? String }, expected, "\(minimum)")
        }
    }

    func testDaysFollowTheCalendarAcrossAClockChange() {
        let zone = calendar("America/New_York")
        // noon of 2026-11-03, two days after the clocks went back
        let now = zone.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 12))!.timeIntervalSince1970
        let bounds = HistorySummary.bounds(.day, count: 7, now: now, calendar: zone)
        XCTAssertEqual(bounds.count, 8)
        XCTAssertEqual(zip(bounds.dropFirst(), bounds).map { ($0 - $1) / 3600 }, [24, 24, 24, 24, 25, 24, 24])
    }

    func testUsage() throws {
        let wrong: [[String]] = [
            ["--summary"], ["--summary", "--range", "1h"], ["--summary", "--range", "7d", "--limit", "5"],
            ["--summary", "--range", "7d", "--cursor", "1|a"], ["--range", "7d"], ["--min-wait", "soon"],
            ["--started-from", "x"],
        ]
        for options in wrong {
            let answer = try ask(["history", "--json"] + options)
            XCTAssertEqual(answer.status, 2, "\(options)")
            XCTAssertEqual((answer.object["error"] as? Object)?["code"] as? String, "USAGE", "\(options)")
        }
        XCTAssertEqual(try ask(["stats", "--json", "--summary", "--range", "7d"]).status, 2)
    }

    func testTheRangeIsReadThroughTheIndexOfStartTimes() throws {
        let filter = try HistoryQuery.Filter([:], s.context)
        let plan = try ReadDB(s.context.databasePath, rules: KindRules(""))
            .rows("EXPLAIN QUERY PLAN " + HistorySummary.sql(filter.clauses + ["started >= ?", "started < ?"]), [0.0, 1.0])
        XCTAssertTrue(plan.contains { ($0.last as? String)?.contains("tasks_started") == true }, "\(plan)")
    }
}

/// The summary of a month over a history of 90 days. The bounds are four times the targets.
final class HistorySummaryPerformanceTests: XCTestCase {
    func testLargeHistory() throws {
        let s = try QueryScenario(history: false)
        defer { s.remove() }
        let now = QueryScenario.now
        s.db.exec("BEGIN")
        for i in 0..<70_000 {
            let started = now - Double(i) * 111
            s.db.run("""
            INSERT INTO tasks(key, pid, started, ended, cwd, project, cmd, samples, peak_cpu, sum_cpu, peak_rss, queued_at, run, rc, session_id, session_name)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, ["\(i)-\(Int(started))", i, started, started + 30, "/w/p\(i % 40)", "p\(i % 40)", "pnpm test --shard \(i)", 6, 300.0, 1200.0,
                  1000, started - Double(i % 90), 30, i % 11 == 0 ? 1 : 0, "s\(i % 150)", "session \(i % 150)"])
        }
        s.db.exec("COMMIT")
        for options in [["24h"], ["7d"], ["30d"], ["30d", "--project", "p7"], ["30d", "--min-wait", "60"]] {
            let start = CFAbsoluteTimeGetCurrent()
            let result = Query.run(["history", "--json", "--summary", "--range"] + options, s.context)
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
            print("query history --summary --range \(options.joined(separator: " ")): \(Int(ms)) ms")
            XCTAssertEqual(result.status, 0)
            XCTAssertLessThan(ms, 600, "\(options)")
        }
    }
}
