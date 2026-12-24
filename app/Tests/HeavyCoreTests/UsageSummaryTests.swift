// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import HeavyCore

final class UsageSummaryTests: XCTestCase {
    func testDayTotalsPerProjectAreAddedUpFromEveryRow() throws {
        let dir = NSTemporaryDirectory() + "heavy-usage-" + UUID().uuidString
        setenv("HEAVY_HOME", dir, 1)
        defer { unsetenv("HEAVY_HOME"); try? FileManager.default.removeItem(atPath: dir) }
        let sampler = Sampler()
        let db = try XCTUnwrap(sampler.db)
        let now = Date().timeIntervalSince1970
        db.run("INSERT INTO tasks(key, project) VALUES('1-1', 'one'), ('2-2', 'one (wt)'), ('3-3', 'two')")
        for (key, ago, cpu, rss) in [("1-1", 10.0, 100.0, 5), ("1-1", 20, 300, 9), ("2-2", 30, 200, 7), ("3-3", 40, 50, 3),
                                     ("1-1", 90_000, 900, 99)] {
            db.run("INSERT INTO samples VALUES (?,?,?,?)", [key, now - ago, cpu, rss])
        }
        for (kind, ago, wait, cwd) in [("start", 10.0, 4, "/x/one"), ("start", 20, 9, "/x/one"), ("start", 30, 2, "/x/two"),
                                       ("start", 90_000, 70, "/x/one"), ("hook:nudge", 10, 0, "/x/two"), ("hook:deny", 20, 0, "/x/two")] {
            db.run("INSERT INTO events(ts, kind, wait, cwd) VALUES (?,?,?,?)", [now - ago, kind, wait, cwd])
        }
        let usage = Dictionary(uniqueKeysWithValues: sampler.tick().usage.map { ($0.project, $0) })
        let one = try XCTUnwrap(usage["one"]), two = try XCTUnwrap(usage["two"])
        XCTAssertEqual(one.core_hours, 600.0 / 100 * 5 / 3600, accuracy: 1e-9)
        XCTAssertEqual([one.peak_rss, Double(one.runs), one.wait_total, one.wait_max, Double(one.missed)], [9, 2, 13, 9, 0])
        XCTAssertEqual(two.core_hours, 50.0 / 100 * 5 / 3600, accuracy: 1e-9)
        XCTAssertEqual([two.peak_rss, Double(two.runs), two.wait_total, two.wait_max, Double(two.missed)], [3, 1, 2, 2, 2])
    }
}
