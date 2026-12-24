// SPDX-License-Identifier: MIT
import XCTest
@testable import HeavyCore

private typealias Object = [String: Any]

final class HourlyRollupTests: XCTestCase {
    private var s: QueryScenario!
    private let now = QueryScenario.now

    override func setUpWithError() throws { s = try QueryScenario() }
    override func tearDown() { s.remove() }

    private func series(_ range: String = "30d") throws -> [String: [NSObject]] {
        try XCTUnwrap(s.answer(["stats", "--json", "--range", range])["series"] as? [String: [NSObject]])
    }

    private func count(_ sql: String) -> Int { Int(s.db.rows(sql).first?.first as? Double ?? -1) }

    /// The database is the one 0.4.0 leaves: schema 2 and no hourly table. The answer is the same before and after.
    func testBackfillFromTheRawTables() throws {
        XCTAssertEqual(count("SELECT COUNT(*) FROM sqlite_master WHERE name = 'machine_hour'"), 0)
        let before = try series()
        XCTAssertTrue(HourlyRollup.run(s.db, now: now))
        XCTAssertGreaterThan(count("SELECT COUNT(*) FROM machine_hour"), 150)
        XCTAssertEqual(try series(), before)
        XCTAssertEqual(s.db.meta("schema"), "2")
        XCTAssertEqual(before.count, 11)
        XCTAssertEqual(before["cpu_avg"]?.count, 720)
        XCTAssertTrue(before["cpu_avg"]![0] is NSNull, "nothing that old: null, not zero")
        XCTAssertFalse(before["cpu_jobs"]![718] is NSNull)
    }

    func testHoursOutliveTheRawRowsFor90Days() throws {
        XCTAssertTrue(HourlyRollup.run(s.db, now: now))
        let before = try series()
        XCTAssertTrue(s.db.exec("DELETE FROM machine; DELETE FROM machine_ext; DELETE FROM samples"))
        XCTAssertEqual(try series()["cpu_avg"], before["cpu_avg"])
        s.db.run("INSERT INTO machine_hour(ts, samples) VALUES (?, 1)", [Int(now - 91 * 86400)])
        let rows = count("SELECT COUNT(*) FROM machine_hour")
        XCTAssertTrue(HourlyRollup.run(s.db, now: now))
        XCTAssertEqual(count("SELECT COUNT(*) FROM machine_hour"), rows - 1)
    }

    func testAnHourIsNotReplacedByPartOfItself() throws {
        XCTAssertTrue(HourlyRollup.run(s.db, now: now))
        let last = count("SELECT MAX(ts) FROM machine_hour") - 3600
        let samples = count("SELECT samples FROM machine_hour WHERE ts = \(last)")
        s.db.run("DELETE FROM machine WHERE ts >= ? AND ts < ?", [last, last + 1800])
        XCTAssertTrue(HourlyRollup.run(s.db, now: now))
        XCTAssertEqual(count("SELECT samples FROM machine_hour WHERE ts = \(last)"), samples)
    }

    /// Statistics must not take the sampler down: with a table it cannot write, raw sampling goes on.
    func testABrokenHourlyTableLosesNothingElse() throws {
        XCTAssertTrue(s.db.exec("CREATE TABLE machine_hour (nonsense TEXT)"))
        XCTAssertFalse(HourlyRollup.run(s.db, now: now))
        XCTAssertTrue(s.db.run("INSERT OR REPLACE INTO machine VALUES (?,?,?,?,?)", [now, 1.0, 50, 0, 0]))
        XCTAssertEqual(s.run("stats", "--json", "--range", "7d").status, 0)
    }

    func testBackfillOfAFullWeekIsQuick() throws {
        XCTAssertTrue(s.db.exec("BEGIN; DELETE FROM machine; DELETE FROM machine_ext"))
        for i in 0..<120_960 {
            let ts = now - Double(i) * 5
            s.db.run("INSERT INTO machine VALUES (?,?,?,?,?)", [ts, 4.0, 70, 1, 0])
            s.db.run("INSERT INTO machine_ext(ts, pressure, swap_used, swap_total, disk_free, thermal) VALUES (?,1,1,2,3,0)", [ts])
        }
        XCTAssertTrue(s.db.exec("COMMIT"))
        func timed(_ label: String) {
            let start = CFAbsoluteTimeGetCurrent()
            XCTAssertTrue(HourlyRollup.run(s.db, now: now))
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
            print("roll-up \(label): \(Int(ms)) ms")
            XCTAssertLessThan(ms, label == "first" ? 3000 : 100)
        }
        timed("first")
        timed("later")
    }
}
