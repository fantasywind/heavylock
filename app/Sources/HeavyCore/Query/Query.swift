// `heavyd query <stats|history|show>`: the machine-readable commands behind `heavy stats`, `heavy history` and
// `heavy show`. They only read: no sampler, no lock, no socket, and the database is opened read only.
// SPDX-License-Identifier: MIT
import Darwin
import Foundation

enum QueryError: Error, Equatable {
    case usage(String), notFound(String), noData, outdatedDatabase, busy, unreadable

    var code: String {
        switch self {
        case .usage: return "USAGE"
        case .notFound: return "NOT_FOUND"
        case .noData: return "NO_DATA"
        case .outdatedDatabase: return "DB_OUTDATED"
        case .busy: return "DB_BUSY"
        case .unreadable: return "DB_UNREADABLE"
        }
    }

    var exitCode: Int32 {
        switch self {
        case .usage: return 2
        case .notFound: return 3
        case .busy: return 75
        case .noData, .outdatedDatabase, .unreadable: return 69
        }
    }

    var message: String {
        switch self {
        case .usage(let text): return text
        case .notFound(let key): return "no job \(key)"
        case .noData: return "there is no history yet"
        case .outdatedDatabase: return "stats.db has not been upgraded yet; heavyd does that while it samples"
        case .busy: return "stats.db is busy"
        case .unreadable: return "stats.db cannot be read"
        }
    }
}

public struct QueryContext {
    public var config: HeavyConfig
    public var now: Double
    public var version: String
    public var memoryTotal: Int
    public var isAlive: (Int) -> Bool
    public var project: (String) -> String
    public var coreGroups: [String]
    /// whose hours and days `history --summary` counts by
    var calendar = Calendar.current
    var kindRules: KindRules
    var state: String { config.state }
    var databasePath: String { state + "/stats.db" }
    /// jobs `heavy stop` was used on, one marker file per job key
    var stoppedKeys: Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: state + "/stopped")) ?? []) }

    public init(config: HeavyConfig = .load(), now: Double = Date().timeIntervalSince1970, version: String,
                memoryTotal: Int = Int(ProcessInfo.processInfo.physicalMemory),
                isAlive: @escaping (Int) -> Bool = { DaemonLink.processAlive(Int32(truncatingIfNeeded: $0)) },
                project: @escaping (String) -> String = ProjectLabel.resolve, coreGroups: [String] = SystemRead.coreGroups) {
        self.config = config; self.now = now; self.version = version; self.memoryTotal = memoryTotal
        self.isAlive = isAlive
        kindRules = KindRules.load(config)
        self.coreGroups = coreGroups
        var cache: [String: String] = [:]
        self.project = { cwd in
            if let name = cache[cwd] { return name }
            let name = project(cwd)
            cache[cwd] = name
            return name
        }
    }
}

public enum Query {
    static let schema = 1

    /// `Int(_:)` traps on values a damaged or very old row can hold.
    static func whole(_ v: Double) -> Int { v.isFinite ? Int(min(max(v, -1e15), 1e15)) : 0 }

    /// The JSON to print and the exit status of `heavyd query <arguments>`.
    public static func run(_ arguments: [String], _ context: QueryContext) -> (output: String, status: Int32) {
        do {
            return (try answer(arguments, context).text, 0)
        } catch {
            let failure = error as? QueryError ?? .unreadable
            let body = JSON.object(["schema": .int(schema),
                                    "error": .object(["code": .string(failure.code), "message": .string(failure.message)])])
            return (body.text, failure.exitCode)
        }
    }

    private static func answer(_ arguments: [String], _ context: QueryContext) throws -> JSON {
        let usage = QueryError.usage("usage: heavy stats --json --range now|1h|24h|7d|30d | history --json [options] | history --json --summary --range 24h|7d|30d [options] | show --json <key>")
        guard let command = arguments.first else { throw usage }
        var options: [String: String] = [:]
        var words: [String] = []
        var json = false
        var summary = false
        var rest = arguments.dropFirst()
        let allowed: [String: Set<String>] = [
            "stats": ["--range", "--bucket"],
            "history": ["--limit", "--cursor", "--from", "--to", "--search", "--project", "--session", "--result", "--min-run",
                        "--min-wait", "--started-from", "--started-to", "--range", "--kind"],
            "show": [],
        ]
        guard let names = allowed[command] else { throw usage }
        while let word = rest.popFirst() {
            if word == "--json" {
                json = true
            } else if word == "--summary", command == "history" {
                summary = true
            } else if word.hasPrefix("--") {
                guard names.contains(word), let value = rest.popFirst() else { throw usage }
                options[word] = value
            } else {
                words.append(word)
            }
        }
        guard json else { throw QueryError.usage("only --json output is supported") }
        switch command {
        case "stats":
            guard words.isEmpty, let range = options["--range"] else { throw usage }
            var bucket: Int?
            if let value = options["--bucket"] {
                guard let seconds = StatsQuery.fineBuckets[range], value == String(seconds) else { throw usage }
                bucket = seconds
            }
            return try StatsQuery(context).run(range, bucket: bucket)
        case "history":
            guard words.isEmpty else { throw usage }
            if summary { return try HistorySummary(context).run(options) }
            guard options["--range"] == nil else { throw usage }
            return try HistoryQuery(context).run(options)
        default:
            guard words.count == 1 else { throw usage }
            return try ShowQuery(context).run(words[0])
        }
    }

    /// `running` with their CPU and memory, or `queued`, keyed by pid for the builder.
    static func snapshot(_ context: QueryContext) -> Snapshot? {
        DaemonLink.snapshot(state: context.state, now: context.now)
    }
}
