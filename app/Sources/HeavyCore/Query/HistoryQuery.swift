// `heavy history`: jobs newest first, filtered and paged by key, so jobs that start while pages are loaded are
// neither repeated nor skipped.
// SPDX-License-Identifier: MIT
import Foundation

struct HistoryQuery {
    static let defaultLimit = 50
    static let maxLimit = 200
    static let maxSearch = 200
    static let retentionDays = 90

    let context: QueryContext
    init(_ context: QueryContext) { self.context = context }

    static func escapeLike(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    func run(_ options: [String: String]) throws -> JSON {
        func number(_ name: String) throws -> Double? {
            guard let text = options[name] else { return nil }
            guard let value = Double(text), value.isFinite else { throw QueryError.usage("\(name) needs a number") }
            return value
        }
        var limit = Self.defaultLimit
        if let text = options["--limit"] {
            guard let value = Int(text), (1...Self.maxLimit).contains(value) else { throw QueryError.usage("--limit takes 1-\(Self.maxLimit)") }
            limit = value
        }

        let holders = Holder.all(context.state, isAlive: context.isAlive)
        let live = holders.map(\.key)
        let isLive = live.isEmpty ? "0" : "key IN (\(live.map { _ in "?" }.joined(separator: ",")))"
        var clauses: [String] = []
        var args: [Any?] = []
        func add(_ clause: String, _ values: [Any?] = []) { clauses.append(clause); args += values }

        if let to = try number("--to") { add("started <= ?", [to]) }
        if let from = try number("--from") { add("(ended >= ? OR ended IS NULL)", [from]) }
        if let text = options["--search"], !text.isEmpty {
            guard text.count <= Self.maxSearch else { throw QueryError.usage("--search takes at most \(Self.maxSearch) characters") }
            let pattern = "%" + Self.escapeLike(text) + "%"
            // Only the text as shown counts. The raw column is tried first because it is cheap, and a shown text can
            // only contain something the raw one does not where the mark is involved.
            let marked = text.contains("•")
            let columns = [("session_name", "0"), ("project", "0"), ("cwd", "0"),
                           ("cmd", "samples = 0 AND length(CAST(cmd AS BLOB)) >= \(Job.logCut)")]
            let each = columns.map { column, cut in
                (marked ? "" : "REPLACE(\(column), char(10), ' ') LIKE ? ESCAPE '\\' AND ") + "redacted(\(column), \(cut)) LIKE ? ESCAPE '\\'"
            }
            add("(" + each.map { "(\($0))" }.joined(separator: " OR ") + ")",
                Array(repeating: pattern, count: columns.count * (marked ? 1 : 2)))
        }
        if let project = options["--project"] {
            // worktrees belong to their repository
            let shown = "(redacted(project, 0) = ? OR redacted(project, 0) LIKE ? ESCAPE '\\')"
            let values = [project, Self.escapeLike(project) + " (%)"]
            if project.contains("•") { add(shown, values) }
            else { add("(project = ? OR project LIKE ? ESCAPE '\\') AND " + shown, values + values) }
        }
        switch options["--session"] {
        case nil: break
        case "none": add("session_id = ''")
        case "unrecorded": add("session_id IS NULL")
        case .some(let id): add("session_id = ?", [id])
        }
        let stopped = context.stoppedKeys.sorted()
        let isStopped = stopped.isEmpty ? "0" : "key IN (\(stopped.map { _ in "?" }.joined(separator: ",")))"
        // the exit code counts only for a job that has ended and was not stopped by `heavy stop`
        let ended = "NOT (\(isLive)) AND NOT (\(isStopped))", endedKeys = live + stopped
        switch options["--result"] {
        case nil: break
        case "running": add(isLive, live)
        case "stopped": add("\(isStopped) AND NOT (\(isLive))", stopped + live)
        case "ok": add("rc = 0 AND \(ended)", endedKeys)
        case "interrupted": add("rc IN (130, 143) AND \(ended)", endedKeys)
        case "failed": add("rc NOT IN (0, 130, 143) AND \(ended)", endedKeys)
        case "unknown": add("rc IS NULL AND \(ended)", endedKeys)
        default: throw QueryError.usage("--result takes ok, failed, interrupted, stopped, unknown or running")
        }
        if let minimum = try number("--min-run"), minimum > 0 {
            add("COALESCE(run, COALESCE(ended, CASE WHEN \(isLive) THEN ? ELSE COALESCE(last_ts, started) END) - started) >= ?",
                live + [context.now, minimum])
        }

        var page = clauses
        var pageArgs = args
        if let cursor = options["--cursor"] {
            let parts = cursor.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, let started = Double(parts[0]) else { throw QueryError.usage("--cursor is not one this command returned") }
            page.append("(started < ? OR (started = ? AND key < ?))")
            pageArgs += [started, started, parts[1]]
        }
        func whereClause(_ list: [String]) -> String { (["started IS NOT NULL"] + list).joined(separator: " AND ") }

        let db = try ReadDB(context.databasePath)
        let rows = try db.rows("SELECT \(TaskRow.columns) FROM tasks WHERE \(whereClause(page)) ORDER BY started DESC, key DESC LIMIT ?",
                               pageArgs + [limit + 1]).compactMap(TaskRow.init)
        let matched = try db.rows("SELECT COUNT(*) FROM tasks WHERE \(whereClause(clauses))", args).first?.first as? Double ?? 0
        let shown = rows.prefix(limit)
        let next: String? = rows.count > limit ? shown.last.map { "\($0.started)|\($0.key)" } : nil

        let byKey = Dictionary(holders.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let sampled = Dictionary((Query.snapshot(context)?.wip ?? []).map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        return .object([
            "schema": .int(Query.schema),
            "jobs": .array(shown.map { Job(row: $0, holder: byKey[$0.key], sampled: sampled[$0.key]).json(context) }),
            "next_cursor": .of(next),
            "matched": .int(Int(matched)),
            "retention_days": .int(Self.retentionDays),
        ])
    }
}
