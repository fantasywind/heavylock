// Queue operations for heavyd, behaving like `heavy bump` and `heavy cancel` in bin/heavy (same ticket and marker files).
// SPDX-License-Identifier: MIT
import Darwin
import Foundation
import HeavyCore

public struct QueueControlError: Error, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

public struct QueueControl: Sendable {
    public let state: String
    /// Start time of a process in the format `ps -o lstart=` prints; replaceable in tests.
    let startTime: @Sendable (Int32) -> String?
    /// Command line of a process; replaceable in tests.
    let commandLine: @Sendable (Int32) -> String?
    let isAlive: @Sendable (Int32) -> Bool
    let signal: @Sendable (Int32) -> Void

    var queueDir: String { state + "/queue" }
    var prioDir: String { state + "/prio" }
    var logPath: String { state + "/heavy.log" }

    public init(state: String) {
        self.init(state: state, startTime: QueueControl.psLine("lstart="), commandLine: QueueControl.psLine("args="),
                  isAlive: { $0 > 1 && kill($0, 0) == 0 }, signal: { _ = kill($0, SIGTERM) })
    }

    init(state: String, startTime: @escaping @Sendable (Int32) -> String?, commandLine: @escaping @Sendable (Int32) -> String?,
         isAlive: @escaping @Sendable (Int32) -> Bool, signal: @escaping @Sendable (Int32) -> Void) {
        self.state = state; self.startTime = startTime; self.commandLine = commandLine
        self.isAlive = isAlive; self.signal = signal
    }

    static func psLine(_ field: String) -> @Sendable (Int32) -> String? {
        { pid in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/ps")
            process.arguments = ["-o", field, "-p", String(pid)]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
    }

    /// Queue ticket name ("<epoch>-<pid7>") of a pid, nil when it is not queued.
    func ticket(of pid: Int32) -> String? {
        ((try? FileManager.default.contentsOfDirectory(atPath: queueDir)) ?? []).sorted().first { name in
            name.split(separator: "-").last.flatMap { Int32($0) } == pid
        }
    }

    private func pid7(_ pid: Int32) -> String { String(format: "%07d", pid) }

    private func removeMarkers(of pid: Int32) {
        let suffix = "-" + pid7(pid)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: prioDir)) ?? [] where name.hasSuffix(suffix) {
            try? FileManager.default.removeItem(atPath: prioDir + "/" + name)
        }
    }

    private func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = Data("\(formatter.string(from: Date()))\t\(message)\n".utf8)
        try? StateDirectory.prepare(state)
        if let handle = FileHandle(forWritingAtPath: logPath) {
            handle.seekToEndOfFile(); handle.write(line); try? handle.close()
        } else {
            FileManager.default.createFile(atPath: logPath, contents: line, attributes: [.posixPermissions: 0o600])
        }
    }

    /// Move a queued job to the head of the queue.
    public func bump(pid: Int32) throws -> String {
        guard ticket(of: pid) != nil, isAlive(pid) else { throw QueueControlError("pid \(pid) is not queued") }
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: queueDir)) ?? []).sorted() {
            let head = FileManager.default.contents(atPath: queueDir + "/" + name).map { String(decoding: $0.prefix(3), as: UTF8.self) }
            if head != "v2 " { throw QueueControlError("an older heavy ticket cannot be bumped; wait for it or cancel it") }
        }
        try StateDirectory.prepare(state)
        try FileManager.default.createDirectory(atPath: prioDir, withIntermediateDirectories: true)
        let marker = "\(Int(Date().timeIntervalSince1970))-\(pid7(pid))"
        FileManager.default.createFile(atPath: prioDir + "/" + marker, contents: Data())
        // the waiter may have been admitted meanwhile: leave no marker behind
        guard ticket(of: pid) != nil else { removeMarkers(of: pid); throw QueueControlError("pid \(pid) is not queued") }
        log("bump  pid=\(pid)")
        return "bumped pid \(pid) to the head of the queue"
    }

    /// Remove a queued job and stop its waiting heavy process. Signals only a live process that runs a `heavy`
    /// script and whose start time matches the one recorded in its ticket.
    public func cancel(pid: Int32) throws -> String {
        guard let name = ticket(of: pid) else { throw QueueControlError("pid \(pid) is not queued; only queued jobs can be cancelled") }
        let path = queueDir + "/" + name
        guard isAlive(pid), isHeavyProcess(pid) else {
            try? FileManager.default.removeItem(atPath: path); removeMarkers(of: pid)
            throw QueueControlError("pid \(pid) is not a heavy process; removed its stale ticket, nothing signalled")
        }
        let first = FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }?
            .split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        // `ps -o lstart` pads some locales (zh) with trailing blanks; the ticket keeps them, the live reading is trimmed
        let want = first.hasPrefix("v2 ") ? String(first.dropFirst(3)).trimmingCharacters(in: .whitespaces) : ""
        guard !want.isEmpty, want == startTime(pid) else {
            throw QueueControlError("pid \(pid) does not match its ticket; not signalled")
        }
        try? FileManager.default.removeItem(atPath: path); removeMarkers(of: pid)
        signal(pid)
        log("cancel pid=\(pid)")
        return "cancelled queued pid \(pid)"
    }

    /// True when one of the first two words of the command line is an existing file named `heavy`.
    func isHeavyProcess(_ pid: Int32) -> Bool {
        guard let line = commandLine(pid) else { return false }
        return line.split(separator: " ").prefix(2).contains { word in
            (word as NSString).lastPathComponent == "heavy" && FileManager.default.fileExists(atPath: String(word))
        }
    }
}
