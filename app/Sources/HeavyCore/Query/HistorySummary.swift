// `heavy history --summary`: how many jobs started in each hour or day of a range and how they ended, without
// listing them. It takes the filters of the list; only the columns it counts are read.
// SPDX-License-Identifier: MIT
import Foundation

struct HistorySummary {
    static let ranges: [String: (unit: Calendar.Component, count: Int)] = ["24h": (.hour, 24), "7d": (.day, 7), "30d": (.day, 30)]
    static let maxProjects = 50
    static let outcomes = ["ok", "failed", "interrupted", "stopped", "unknown", "running"]

    let context: QueryContext
    init(_ context: QueryContext) { self.context = context }

    /// The start of every bucket, oldest first, and the end of the last one, which holds the present moment. Hours and
    /// days are those of the calendar, so a day that changes the clock is 23 or 25 hours long.
    static func bounds(_ unit: Calendar.Component, count: Int, now: Double, calendar: Calendar) -> [Double] {
        guard let current = calendar.dateInterval(of: unit, for: Date(timeIntervalSince1970: now)) else { return [] }
        let earlier = (1..<count).reversed().compactMap { calendar.date(byAdding: unit, value: -$0, to: current.start) }
        return (earlier + [current.start, current.end]).map(\.timeIntervalSince1970)
    }

    static func sql(_ clauses: [String]) -> String {
        "SELECT key, started, rc, queued_at, sum_cpu, samples FROM tasks WHERE \(HistoryQuery.Filter.whereClause(clauses))"
    }

    private static func outcome(_ rc: Double?) -> String {
        switch rc.map(Query.whole) {
        case nil: return "unknown"
        case 0: return "ok"
        case 130, 143: return "interrupted"
        default: return "failed"
        }
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    /// The index of the bucket that holds `time`: the last one that starts at or before it.
    private static func bucket(_ time: Double, starts: [Double]) -> Int {
        var low = 0, high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= time { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// The projects with jobs in the range, the busiest first, whatever the filter says: what there is to filter by.
    private func projects(_ db: ReadDB, from: Double, to: Double) throws -> [String] {
        let rows = try db.rows("""
        SELECT project FROM tasks WHERE started >= ? AND started < ? AND project <> '' GROUP BY project
        ORDER BY SUM(sum_cpu) DESC, project
        """, [from, to])
        var seen = Set<String>()
        let names = rows.compactMap { $0.first as? String }
            .compactMap { Redactor.shown(ProjectLabel.split($0).project) }
            .filter { seen.insert($0).inserted }
        return Array(names.prefix(Self.maxProjects))
    }

    func run(_ options: [String: String]) throws -> JSON {
        guard let name = options["--range"], let range = Self.ranges[name] else {
            throw QueryError.usage("--summary takes --range 24h, 7d or 30d")
        }
        guard options["--limit"] == nil, options["--cursor"] == nil else {
            throw QueryError.usage("--summary has no --limit or --cursor")
        }
        let bounds = Self.bounds(range.unit, count: range.count, now: context.now, calendar: context.calendar)
        guard let from = bounds.first, let to = bounds.last, bounds.count == range.count + 1 else { throw QueryError.unreadable }
        let starts = Array(bounds.dropLast())
        let filter = try HistoryQuery.Filter(options, context)
        let db = try ReadDB(context.databasePath, rules: context.kindRules)
        let rows = try db.rows(Self.sql(filter.clauses + ["started >= ?", "started < ?"]), filter.args + [from, to])

        let live = Set(filter.live), stopped = context.stoppedKeys
        var counts = Dictionary(uniqueKeysWithValues: Self.outcomes.map { ($0, Array(repeating: 0, count: starts.count)) })
        var waits: [Double] = []
        var cpuSum = 0.0
        for row in rows {
            guard let key = row[0] as? String, let started = row[1] as? Double else { continue }
            // as in the list: a running job has no result yet, and one `heavy stop` ended says so whatever its exit code
            let outcome = live.contains(key) ? "running" : stopped.contains(key) ? "stopped" : Self.outcome(row[2] as? Double)
            counts[outcome]?[Self.bucket(started, starts: starts)] += 1
            if let queued = row[3] as? Double { waits.append(max(started - queued, 0).rounded()) }
            if (row[5] as? Double ?? 0) > 0 { cpuSum += row[4] as? Double ?? 0 }
        }
        let totals = counts.mapValues { $0.reduce(0, +) }

        return .object([
            "schema": .int(Query.schema),
            "range": .object(["name": .string(name), "from": .int(Query.whole(from)), "to": .int(Query.whole(to))]),
            "bucket_starts": .array(starts.map { .int(Query.whole($0)) }),
            "buckets": .object(counts.mapValues { .array($0.map(JSON.int)) }),
            "totals": .object(totals.mapValues(JSON.int)),
            "jobs": .int(totals.values.reduce(0, +)),
            "wait_median_seconds": .of(Self.median(waits)),
            // the sum of the sampled CPU percentages, each standing for 5 seconds
            "core_hours": .of(cpuSum / 100 * 5 / 3600, places: 4),
            "projects": .array(try projects(db, from: from, to: to).map(JSON.string)),
            "retention_days": .int(HistoryQuery.retentionDays),
        ])
    }
}
