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

    /// The `WHERE` of the filter options, shared by the list and its summary. A number that does not parse and a word
    /// no filter knows are usage errors.
    struct Filter {
        let holders: [Holder]
        /// The keys of the running jobs, and the condition that matches them (with `live` as its values).
        let live: [String]
        let isLive: String
        private(set) var clauses: [String] = []
        private(set) var args: [Any?] = []

        private mutating func add(_ clause: String, _ values: [Any?] = []) { clauses.append(clause); args += values }

        init(_ options: [String: String], _ context: QueryContext) throws {
            func number(_ name: String) throws -> Double? {
                guard let text = options[name] else { return nil }
                guard let value = Double(text), value.isFinite else { throw QueryError.usage("\(name) needs a number") }
                return value
            }
            holders = Holder.all(context.state, isAlive: context.isAlive)
            live = holders.map(\.key)
            isLive = live.isEmpty ? "0" : "key IN (\(live.map { _ in "?" }.joined(separator: ",")))"

            if let to = try number("--to") { add("started <= ?", [to]) }
            if let from = try number("--from") { add("(ended >= ? OR ended IS NULL)", [from]) }
            if let text = options["--search"], !text.isEmpty {
                guard text.count <= HistoryQuery.maxSearch else {
                    throw QueryError.usage("--search takes at most \(HistoryQuery.maxSearch) characters")
                }
                let pattern = "%" + HistoryQuery.escapeLike(text) + "%"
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
                let values = [project, HistoryQuery.escapeLike(project) + " (%)"]
                if project.contains("•") { add(shown, values) }
                else { add("(project = ? OR project LIKE ? ESCAPE '\\') AND " + shown, values + values) }
            }
            if let text = options["--kind"] {
                let kinds = text.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                guard kinds.allSatisfy({ JobKind(rawValue: $0) != nil }) else {
                    throw QueryError.usage("--kind takes " + JobKind.allCases.map(\.rawValue).joined(separator: ", "))
                }
                add("job_kind(cmd, kind_cpu) IN (\(kinds.map { _ in "?" }.joined(separator: ",")))", kinds)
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
            // whole seconds, as `wait_seconds` shows them
            if let minimum = try number("--min-wait"), minimum > 0 {
                add("ROUND(started - queued_at) >= ?", [minimum])
            }
            // unlike --from and --to, which keep every job that overlaps them, these two look at the start alone
            if let from = try number("--started-from") { add("started >= ?", [from]) }
            if let to = try number("--started-to") { add("started < ?", [to]) }
        }

        /// Every job that has started and passes `list`.
        static func whereClause(_ list: [String]) -> String { (["started IS NOT NULL"] + list).joined(separator: " AND ") }
    }

    func run(_ options: [String: String]) throws -> JSON {
        var limit = Self.defaultLimit
        if let text = options["--limit"] {
            guard let value = Int(text), (1...Self.maxLimit).contains(value) else { throw QueryError.usage("--limit takes 1-\(Self.maxLimit)") }
            limit = value
        }

        let filter = try Filter(options, context)
        let holders = filter.holders
        let clauses = filter.clauses
        let args = filter.args

        var page = clauses
        var pageArgs = args
        if let cursor = options["--cursor"] {
            let parts = cursor.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, let started = Double(parts[0]) else { throw QueryError.usage("--cursor is not one this command returned") }
            page.append("(started < ? OR (started = ? AND key < ?))")
            pageArgs += [started, started, parts[1]]
        }
        let db = try ReadDB(context.databasePath, rules: context.kindRules)
        let rows = try db.rows("SELECT \(TaskRow.columns) FROM tasks WHERE \(Filter.whereClause(page)) ORDER BY started DESC, key DESC LIMIT ?",
                               pageArgs + [limit + 1]).compactMap(TaskRow.init)
        let matched = try db.rows("SELECT COUNT(*) FROM tasks WHERE \(Filter.whereClause(clauses))", args).first?.first as? Double ?? 0
        let shown = rows.prefix(limit)
        let next: String? = rows.count > limit ? shown.last.map { "\($0.started)|\($0.key)" } : nil

        let byKey = Dictionary(holders.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let sampled = Dictionary((Query.snapshot(context)?.wip ?? []).map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        return .object([
            "schema": .int(Query.schema),
            "jobs": .array(shown.map { Job(row: $0, holder: byKey[$0.key], sampled: sampled[$0.key]).json(context, classifier: db.classifier) }),
            "next_cursor": .of(next),
            "matched": .int(Int(matched)),
            "retention_days": .int(Self.retentionDays),
        ])
    }
}
