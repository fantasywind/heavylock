// `heavy show`: one job with its CPU and memory curve.
// SPDX-License-Identifier: MIT
import Foundation

struct ShowQuery {
    static let maxPoints = 300
    static let sampleKeep = 7.0 * 86400
    /// samples are written every 5 to 6 seconds: neighbours this close leave no hole in the curve
    static let jitter = 12.0

    let context: QueryContext
    init(_ context: QueryContext) { self.context = context }

    func run(_ key: String) throws -> JSON {
        guard key.count <= 80, key.range(of: #"^[A-Za-z0-9-]+$"#, options: .regularExpression) != nil else {
            throw QueryError.usage("that is not a job key")
        }
        if key.hasPrefix("queue-") {
            guard let ticket = Ticket.all(context.state, isAlive: context.isAlive).first(where: { $0.key == key }) else { throw QueryError.notFound(key) }
            let waiting = Query.snapshot(context)?.queue.first { $0.pid == ticket.pid }
            return result(Job(ticket: ticket, waiting: waiting), currentName: nil, samples: .null, status: "none")
        }
        let holder = Holder.all(context.state, isAlive: context.isAlive).first { $0.key == key }
        let db: ReadDB?
        do { db = try ReadDB(context.databasePath, rules: context.kindRules) } catch where holder != nil { db = nil }
        let row = try db?.rows("SELECT \(TaskRow.columns) FROM tasks WHERE key=?", [key]).first.flatMap(TaskRow.init)
        guard holder != nil || row != nil else { throw QueryError.notFound(key) }
        let sampled = Query.snapshot(context)?.wip.first { $0.key == key }
        let job = Job(row: row, holder: holder, sampled: sampled)

        var currentName: String?
        if let session = holder?.session ?? row?.session, !session.isEmpty {
            let latest = try db?.rows("SELECT session_name FROM tasks WHERE session_id=? AND session_name IS NOT NULL ORDER BY started DESC LIMIT 1", [session])
                .first?.first as? String
            if latest != holder?.sessionName ?? row?.sessionName { currentName = Redactor.shown(latest) }
        }

        let points = try db?.rows("SELECT ts, cpu, rss FROM samples WHERE key=? ORDER BY ts", [key]).compactMap { r -> (ts: Double, cpu: Double, rss: Double)? in
            guard let ts = r[0] as? Double else { return nil }
            return (ts, r[1] as? Double ?? 0, r[2] as? Double ?? 0)
        } ?? []
        let status: String
        if !points.isEmpty {
            status = "ok"
        } else if holder == nil, let row, let run = row.run ?? row.ended.map({ Query.whole($0 - row.started) }), run < 5 {
            status = "too_short"
        } else if holder == nil, let row, context.now - (row.ended ?? row.started) > Self.sampleKeep {
            status = "expired"
        } else if let holder, context.now - holder.since < 5 {
            status = "too_short"
        } else {
            status = "none"
        }
        let samples = points.isEmpty ? JSON.null : curve(points, from: job.started ?? points[0].ts)
        return result(job, currentName: currentName, samples: samples, status: status, classifier: db?.classifier)
    }

    private func result(_ job: Job, currentName: String?, samples: JSON, status: String, classifier: Classifier? = nil) -> JSON {
        .object([
            "schema": .int(Query.schema),
            "job": job.json(context, commandLimit: Job.showCommandLimit, classifier: classifier),
            "session_current_name": .of(currentName),
            "samples": samples,
            "samples_status": .string(status),
        ])
    }

    /// Fixed slots from the start of the job, at most 300: CPU averaged, memory the highest, null where the sampler
    /// was not running.
    private func curve(_ points: [(ts: Double, cpu: Double, rss: Double)], from: Double) -> JSON {
        let span = max(points[points.count - 1].ts - from, 0)
        let bucket = max(5, Query.whole((span / Double(Self.maxPoints - 1)).rounded(.up)))
        // a sample covers the seconds before its time stamp: place it by their middle
        func slot(_ ts: Double) -> Int { min(max(Query.whole((ts - from - 2.5) / Double(bucket)), 0), Self.maxPoints - 1) }
        let count = slot(points[points.count - 1].ts) + 1
        var cpu = [(sum: Double, n: Int)](repeating: (0, 0), count: count)
        var rss = [Double](repeating: 0, count: count)
        for p in points {
            let i = slot(p.ts)
            cpu[i] = (cpu[i].sum + p.cpu, cpu[i].n + 1)
            rss[i] = max(rss[i], p.rss)
        }
        var cores: [Double?] = cpu.map { $0.n > 0 ? $0.sum / Double($0.n) / 100 : nil }
        var memory: [Int?] = (0..<count).map { cpu[$0].n > 0 ? Query.whole(rss[$0] * 1024) : nil }
        for (a, b) in zip(points, points.dropFirst()) where b.ts - a.ts <= Self.jitter {
            let (first, last) = (slot(a.ts), slot(b.ts))
            for i in stride(from: first + 1, to: last, by: 1) { cores[i] = cores[first]; memory[i] = memory[first] }
        }
        return .object([
            "bucket_seconds": .int(bucket),
            "from": .of(from),
            "cpu": .array(cores.map { .of($0, places: 2) }),
            "memory_bytes": .array(memory.map { .of($0) }),
        ])
    }
}
