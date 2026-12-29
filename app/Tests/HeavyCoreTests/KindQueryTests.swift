import XCTest
@testable import HeavyCore

final class KindQueryTests: XCTestCase {
    func testHistoryFiltersByKindAndStatsReportsKinds() throws {
        let s = try QueryScenario()
        defer { s.remove() }
        // recorded from what ran, not from the command
        s.db.run("UPDATE tasks SET cmd='bash nightly.sh', kind_cpu='e2e:50' WHERE pid=5001")
        s.db.run("UPDATE tasks SET cmd='bash -c GITHUB_TOKEN=abc123def pnpm deploy-thing' WHERE pid=5002")

        let e2e = try XCTUnwrap(s.answer(["history", "--json", "--kind", "e2e", "--limit", "50"])["jobs"] as? [[String: Any]])
        XCTAssertEqual(Set(e2e.compactMap { $0["kind"] as? String }), ["e2e"])
        XCTAssertTrue(e2e.contains { $0["pid"] as? Int == 5001 })
        let both = s.answer(["history", "--json", "--kind", "e2e,lint"])["matched"] as? Int
        XCTAssertGreaterThan(try XCTUnwrap(both), e2e.count)
        XCTAssertEqual(s.run("history", "--json", "--kind", "unit").status, 2)

        let stats = s.answer(["stats", "--json", "--range", "24h"])
        let kinds = try XCTUnwrap(stats["kinds"] as? [[String: Any]])
        let jobs = kinds.compactMap { $0["jobs"] as? Int }.reduce(0, +)
        let projects = try XCTUnwrap(stats["projects_kinds"] as? [[String: Any]])
        XCTAssertEqual(projects.compactMap { $0["jobs"] as? Int }.reduce(0, +), jobs)
        XCTAssertEqual(kinds.first { $0["kind"] as? String == "lint" }?["failed"] as? Int, 1)

        let lanes = try XCTUnwrap(stats["lanes"] as? [[String: Any]]) + [try XCTUnwrap(stats["lanes_other"] as? [String: Any])]
        let cards = try XCTUnwrap(stats["segment_jobs"] as? [String: [String: Any]])
        var referenced = Set<String>()
        for lane in lanes {
            var end = 0.0
            for segment in try XCTUnwrap(lane["segments"] as? [[String: Any]]) {
                let from = try XCTUnwrap(segment["from"] as? Double), to = try XCTUnwrap(segment["to"] as? Double)
                XCTAssertGreaterThanOrEqual(from, end, "segments of a lane do not overlap")
                XCTAssertGreaterThanOrEqual(to, from)
                end = to
                let keys = try XCTUnwrap(segment["keys"] as? [String])
                XCTAssertEqual(keys.count, min(segment["jobs"] as? Int ?? 0, 3))
                referenced.formUnion(keys)
            }
        }
        XCTAssertEqual(referenced, Set(cards.keys))
        XCTAssertFalse(s.run("stats", "--json", "--range", "24h").output.contains("abc123def"))
        XCTAssertNil(s.answer(["stats", "--json", "--range", "now"])["kinds"])
    }

    func testAnOverlapIsOneSegmentWithItsComposition() throws {
        let s = try QueryScenario(history: false)
        defer { s.remove() }
        let session = QueryScenario.shop
        s.job(1, ago: 3_000, run: 100, project: "sample-shop", cmd: "pnpm test", session: session.id, cores: 4)
        s.job(2, ago: 2_980, run: 60, rc: 1, project: "sample-shop", cmd: "pnpm lint", session: session.id, cores: 1)
        let stats = s.answer(["stats", "--json", "--range", "24h"])
        let lane = try XCTUnwrap((stats["lanes"] as? [[String: Any]])?.first)
        let segments = try XCTUnwrap(lane["segments"] as? [[String: Any]])
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0]["jobs"] as? Int, 2)
        XCTAssertEqual(segments[0]["failed"] as? Int, 1)
        XCTAssertEqual(segments[0]["kind"] as? String, "test")
        XCTAssertEqual((segments[0]["kinds"] as? [[String: Any]])?.compactMap { $0["kind"] as? String }, ["test", "lint"])
        XCTAssertEqual(segments[0]["from"] as? Double, Double(Int(QueryScenario.now - 3_000)))
    }

    func testACardHidesATokenLongerThanItReads() throws {
        let s = try QueryScenario(history: false)
        defer { s.remove() }
        let token = "abc123def" + String(repeating: "0", count: 300)
        s.job(1, ago: 3_000, run: 100, project: "sample-shop", cmd: "git clone https://\(token)@example.com/a/b")
        let answer = s.run("stats", "--json", "--range", "24h")
        XCTAssertEqual(answer.status, 0)
        XCTAssertFalse(answer.output.contains("abc123def"))
    }

    func testADatabaseWithoutTheNewColumnIsRead() throws {
        let s = try QueryScenario()
        defer { s.remove() }
        XCTAssertTrue(s.db.exec("ALTER TABLE tasks DROP COLUMN kind_cpu"))
        XCTAssertEqual(s.run("stats", "--json", "--range", "7d").status, 0)
        XCTAssertEqual(s.run("history", "--json", "--kind", "test").status, 0)
    }
}
