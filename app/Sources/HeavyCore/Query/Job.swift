// The `Job` object all three commands share, put together from whatever is known about a job.
// SPDX-License-Identifier: MIT
import Foundation

struct Job {
    var row: TaskRow? = nil
    var holder: Holder? = nil
    var ticket: Ticket? = nil
    /// the running job in a fresh snapshot: its CPU and memory right now, and its directory and command
    var sampled: Task? = nil
    var waiting: Waiting? = nil

    static let listCommandLimit = 200
    static let showCommandLimit = 4000
    /// heavy.log keeps this many bytes of a command
    static let logCut = 200
    /// shorter jobs have no usable CPU or memory figures
    private static let minSampled = 5

    static func result(_ exitCode: Int?) -> String {
        switch exitCode {
        case nil: return "unknown"
        case 0: return "ok"
        case 130, 143: return "interrupted"
        default: return "failed"
        }
    }

    var key: String { ticket?.key ?? holder?.key ?? row?.key ?? "" }
    var started: Double? { ticket == nil ? holder?.since ?? row?.started : nil }

    func json(_ context: QueryContext, commandLimit: Int = Job.listCommandLimit, classifier: Classifier? = nil) -> JSON {
        let queued = ticket != nil
        let running = holder != nil
        let pid = ticket?.pid ?? holder?.pid ?? row?.pid ?? 0
        let queuedAt = ticket?.since ?? row?.queuedAt ?? holder?.queuedAt
        let ended = queued || running ? nil : row?.ended
        let exitCode = queued || running ? nil : row?.rc

        let result: String?
        if queued || running {
            result = nil
        } else if context.stoppedKeys.contains(key) {
            result = "stopped"
        } else {
            result = Self.result(exitCode)
        }

        let wait: Int? = queued ? Query.whole(max(context.now - (ticket?.since ?? context.now), 0))
            : queuedAt.flatMap { q in started.map { Query.whole(max($0 - q, 0).rounded()) } }
        let run: Int? = queued ? nil : running ? Query.whole(max(context.now - (started ?? context.now), 0))
            : row?.run ?? ended.flatMap { e in started.map { Query.whole(max(e - $0, 0)) } }

        let measured = !queued && (run ?? Self.minSampled) >= Self.minSampled
        let stored = measured && (row?.samples ?? 0) > 0 ? row : nil
        let current = measured && running ? sampled : nil

        let session = ticket?.session ?? holder?.session ?? row?.session
        let name = ticket?.sessionName ?? holder?.sessionName ?? row?.sessionName
        let status: String
        switch session {
        case nil: status = "unrecorded"
        case "": status = "none"
        default: status = name == nil ? "unnamed" : "known"
        }

        let folders: [String?] = [ticket?.cwd, holder?.cwd, row?.cwd, waiting?.cwd]
        let cwd: String? = folders.compactMap { $0 }.first { !$0.isEmpty }
        let label = row.flatMap { $0.project.isEmpty ? nil : $0.project } ?? cwd.map(context.project)
        let project = label.map(ProjectLabel.split)

        // the longest copy: the log, and so an imported row, may have only the start of the command
        let copies: [String?] = [ticket?.cmd, holder?.cmd, row?.cmd, waiting?.cmd]
        let longest: String? = copies.compactMap { $0 }.max { $0.utf8.count < $1.utf8.count }
        let raw: String? = longest.flatMap { $0.isEmpty ? nil : $0 }
        let cut = holder == nil && ticket == nil && (row?.samples ?? 0) == 0 && (raw?.utf8.count ?? 0) >= Self.logCut
        let safe = raw.map { Redactor.redact($0.replacingOccurrences(of: "\n", with: " "), cut: cut) }

        let kind = (classifier ?? Classifier(context.kindRules)).kind(raw ?? "", observed: row?.kindCpu)

        var stuck = false
        if running, context.config.stuckSecs > 0, let awake = Holder.text(context.state + "/awake/" + key) {
            let parts = awake.split(whereSeparator: \.isWhitespace)
            stuck = parts.count == 2 && (Int(parts[1]) ?? 0) > context.config.stuckSecs
        }

        // Each value has its type here: older compilers give up on one large literal full of closures.
        let state: String = queued ? "queued" : running ? "running" : "ended"
        let id: String? = session.flatMap { $0.isEmpty ? nil : $0 }
        let command: String? = safe.map { String($0.text.prefix(commandLimit)) }
        let commandLabel: String? = safe.map { CommandLabel.make($0.text) }
        let truncated: Bool = cut || (safe?.text.count ?? 0) > commandLimit
        // new records are stored redacted already, so the mark counts too
        let redacted: Bool = safe.map { $0.redacted || $0.text.contains(Redactor.mark) } ?? false
        let cores: Double? = current.map { $0.cpu / 100 }
        let peakCpu: Double? = stored.map { max($0.peakCpu, current?.cpu ?? 0) }
        let coresPeak: Double? = peakCpu.map { $0 / 100 }
        let coresAverage: Double? = stored.map { $0.sumCpu / Double($0.samples) / 100 }
        let coreHours: Double? = stored.map { $0.sumCpu / 100 * 5 / 3600 }
        let memory: Int? = current.map { Query.whole($0.rss * 1024) }
        let peakRss = stored.map { max($0.peakRss, current?.rss ?? 0) }
        let memoryPeak: Int? = peakRss.map { Query.whole($0 * 1024) }
        let sessionJSON: JSON = .object([
            "status": .string(status),
            "id": .of(id),
            "name": .of(Redactor.shown(name)),
        ])
        let fields: [String: JSON] = [
            "key": .string(key),
            "pid": .int(pid),
            "state": .string(state),
            "kind": .string(kind.rawValue),
            "result": .of(result),
            "exit_code": .of(exitCode),
            "stuck": .bool(stuck),
            "session": sessionJSON,
            "project": .of(Redactor.shown(project?.project)),
            "worktree": .of(Redactor.shown(project?.worktree)),
            "cwd": .of(Redactor.shown(cwd)),
            "command": .of(command),
            "command_label": .of(commandLabel),
            "command_truncated": .bool(truncated),
            "command_redacted": .bool(redacted),
            "queued_at": .of(queuedAt),
            "started_at": .of(started),
            "ended_at": .of(ended),
            "wait_seconds": .of(wait),
            "run_seconds": .of(run),
            "cpu_cores": .of(cores, places: 2),
            "cpu_cores_peak": .of(coresPeak, places: 2),
            "cpu_cores_avg": .of(coresAverage, places: 2),
            "core_hours": .of(coreHours, places: 4),
            "memory_bytes": .of(memory),
            "memory_bytes_peak": .of(memoryPeak),
        ]
        return .object(fields)
    }
}
