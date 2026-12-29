// What the queries read besides the database: the holder directories and queue tickets of bin/heavy, and the rows
// of `tasks`.
// SPDX-License-Identifier: MIT
import Darwin
import Foundation

/// A running job, from <state>/holders/h-<pid>.
struct Holder {
    let pid: Int
    let since: Double
    let cwd: String
    let cmd: String
    /// nil when an older heavy started the job
    let session: String?
    let sessionName: String?
    let queuedAt: Double?
    var key: String { "\(pid)-\(Int(since))" }

    static func all(_ state: String, isAlive: (Int) -> Bool) -> [Holder] {
        let fm = FileManager.default
        let root = state + "/holders"
        return ((try? fm.contentsOfDirectory(atPath: root)) ?? []).compactMap { name -> Holder? in
            let dir = root + "/" + name
            guard let pid = text(dir + "/pid").flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }), isAlive(pid),
                  let modified = (try? fm.attributesOfItem(atPath: dir)[.modificationDate]) as? Date else { return nil }
            var line = text(dir + "/cmd") ?? ""
            if line.hasSuffix("\n") { line.removeLast() }
            let split = line.range(of: " :: ")
            let session = text(dir + "/session")?.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            return Holder(pid: pid, since: Double(Int(modified.timeIntervalSince1970)),
                          cwd: split.map { String(line[..<$0.lowerBound]) } ?? "",
                          cmd: split.map { String(line[$0.upperBound...]) } ?? line,
                          session: session?.first,
                          sessionName: session.flatMap { $0.count > 1 && !$0[1].isEmpty ? $0[1] : nil },
                          queuedAt: session.flatMap { $0.count > 2 ? Double($0[2]) : nil })
        }.sorted { ($0.since, $0.pid) < ($1.since, $1.pid) }
    }

    static func text(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// A queued job, from <state>/queue/<epoch>-<pid>.
struct Ticket {
    let pid: Int
    let since: Double
    /// nil in a ticket of heavy 0.3
    let session: String?
    let sessionName: String?
    let cwd: String?
    let cmd: String?
    var key: String { "queue-\(pid)-\(Int(since))" }

    /// In the order the gate will take them: bumped jobs first, then by age.
    static func all(_ state: String, isAlive: (Int) -> Bool) -> [Ticket] {
        let fm = FileManager.default
        let queue = state + "/queue"
        let tickets = ((try? fm.contentsOfDirectory(atPath: queue)) ?? []).sorted().compactMap { name -> Ticket? in
            let parts = name.split(separator: "-")
            guard parts.count == 2, let since = Double(parts[0]), let pid = Int(parts[1]), isAlive(pid) else { return nil }
            var fields: [String: String] = [:]
            for line in (Holder.text(queue + "/" + name) ?? "").split(separator: "\n").dropFirst() {
                guard let eq = line.firstIndex(of: "=") else { continue }
                fields[String(line[..<eq])] = String(line[line.index(after: eq)...])
            }
            let sessionName = fields["session_name"].flatMap { $0.isEmpty ? nil : ($0.removingPercentEncoding ?? $0) }
            return Ticket(pid: pid, since: since, session: fields["session"], sessionName: sessionName,
                          cwd: fields["cwd"], cmd: fields["cmd"])
        }
        let bumped = ((try? fm.contentsOfDirectory(atPath: state + "/prio")) ?? []).sorted()
            .compactMap { $0.split(separator: "-").last.flatMap { Int($0) } }
        let first = bumped.compactMap { pid in tickets.first { $0.pid == pid } }
        var seen = Set<Int>()
        return (first + tickets).filter { seen.insert($0.pid).inserted }
    }
}

/// A row of `tasks`.
struct TaskRow {
    static let columns = "key, pid, started, ended, cwd, project, cmd, samples, peak_cpu, sum_cpu, peak_rss, queued_at, run, rc, session_id, session_name, last_ts, kind_cpu"

    let key: String
    let pid: Int
    let started: Double
    let ended: Double?
    let cwd: String
    let project: String
    let cmd: String
    let samples: Int
    let peakCpu: Double
    let sumCpu: Double
    let peakRss: Double
    let queuedAt: Double?
    let run: Int?
    let rc: Int?
    let session: String?
    let sessionName: String?
    let lastSample: Double?
    /// CPU seconds per kind the sampler saw, nil for jobs recorded before it looked
    let kindCpu: String?

    init?(_ r: [Any?]) {
        guard let key = r[0] as? String, let pid = r[1] as? Double, let started = r[2] as? Double else { return nil }
        self.key = key
        self.pid = Query.whole(pid)
        self.started = started
        // whatever wrote the row: no end before the start, no start before the queue
        ended = (r[3] as? Double).map { max($0, started) }
        cwd = r[4] as? String ?? ""
        project = r[5] as? String ?? ""
        cmd = r[6] as? String ?? ""
        samples = Query.whole(r[7] as? Double ?? 0)
        peakCpu = r[8] as? Double ?? 0
        sumCpu = r[9] as? Double ?? 0
        peakRss = r[10] as? Double ?? 0
        queuedAt = (r[11] as? Double).map { min($0, started) }
        run = (r[12] as? Double).map { max(Query.whole($0), 0) }
        rc = (r[13] as? Double).map { Query.whole($0) }
        session = r[14] as? String
        sessionName = r[15] as? String
        lastSample = r[16] as? Double
        kindCpu = r[17] as? String
    }
}
