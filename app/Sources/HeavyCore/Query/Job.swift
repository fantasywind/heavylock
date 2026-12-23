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

    var key: String { ticket?.key ?? holder?.key ?? row?.key ?? "" }
    var started: Double? { ticket == nil ? holder?.since ?? row?.started : nil }

    func json(_ context: QueryContext, commandLimit: Int = Job.listCommandLimit) -> JSON {
        let queued = ticket != nil
        let running = holder != nil
        let pid = ticket?.pid ?? holder?.pid ?? row?.pid ?? 0
        let queuedAt = ticket?.since ?? row?.queuedAt ?? holder?.queuedAt
        let ended = queued || running ? nil : row?.ended
        let exitCode = queued || running ? nil : row?.rc

        let result: String?
        if queued || running {
            result = nil
        } else {
            switch exitCode {
            case nil: result = "unknown"
            case 0: result = "ok"
            case 130, 143: result = "interrupted"
            default: result = "failed"
            }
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

        let cwd = [ticket?.cwd, holder?.cwd, row?.cwd, waiting?.cwd].compactMap { $0 }.first { !$0.isEmpty }
        let label = row.flatMap { $0.project.isEmpty ? nil : $0.project } ?? cwd.map(context.project)
        let project = label.map(ProjectLabel.split)

        // the longest copy: the log, and so an imported row, may have only the start of the command
        let raw = [ticket?.cmd, holder?.cmd, row?.cmd, waiting?.cmd].compactMap { $0 }
            .max { $0.utf8.count < $1.utf8.count }.flatMap { $0.isEmpty ? nil : $0 }
        let cut = holder == nil && ticket == nil && (row?.samples ?? 0) == 0 && (raw?.utf8.count ?? 0) >= Self.logCut
        let safe = raw.map { Redactor.redact($0.replacingOccurrences(of: "\n", with: " "), cut: cut) }

        var stuck = false
        if running, context.config.stuckSecs > 0, let awake = Holder.text(context.state + "/awake/" + key) {
            let parts = awake.split(whereSeparator: \.isWhitespace)
            stuck = parts.count == 2 && (Int(parts[1]) ?? 0) > context.config.stuckSecs
        }

        return .object([
            "key": .string(key),
            "pid": .int(pid),
            "state": .string(queued ? "queued" : running ? "running" : "ended"),
            "result": .of(result),
            "exit_code": .of(exitCode),
            "stuck": .bool(stuck),
            "session": .object([
                "status": .string(status),
                "id": .of(session.flatMap { $0.isEmpty ? nil : $0 }),
                "name": .of(Redactor.shown(name)),
            ]),
            "project": .of(Redactor.shown(project?.project)),
            "worktree": .of(Redactor.shown(project?.worktree)),
            "cwd": .of(Redactor.shown(cwd)),
            "command": .of(safe.map { String($0.text.prefix(commandLimit)) }),
            "command_label": .of(safe.map { CommandLabel.make($0.text) }),
            "command_truncated": .bool(cut || (safe?.text.count ?? 0) > commandLimit),
            // new records are stored redacted already, so the mark counts too
            "command_redacted": .bool(safe.map { $0.redacted || $0.text.contains(Redactor.mark) } ?? false),
            "queued_at": .of(queuedAt),
            "started_at": .of(started),
            "ended_at": .of(ended),
            "wait_seconds": .of(wait),
            "run_seconds": .of(run),
            "cpu_cores": .of(current.map { $0.cpu / 100 }, places: 2),
            "cpu_cores_peak": .of(stored.map { max($0.peakCpu, current?.cpu ?? 0) / 100 }, places: 2),
            "cpu_cores_avg": .of(stored.map { $0.sumCpu / Double($0.samples) / 100 }, places: 2),
            "core_hours": .of(stored.map { $0.sumCpu / 100 * 5 / 3600 }, places: 4),
            "memory_bytes": .of(current.map { Query.whole($0.rss * 1024) }),
            "memory_bytes_peak": .of(stored.map { Query.whole(max($0.peakRss, current?.rss ?? 0) * 1024) }),
        ])
    }
}
