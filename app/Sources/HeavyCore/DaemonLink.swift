// Files heavyd leaves in the state directory, and how the app tells that a daemon is sampling.
//   heavyd.json    heartbeat: pid, version and the time of the last sample
//   snapshot.json  the latest Snapshot, replaced atomically every sample
//   heavyd.lock    held with flock for as long as a heavyd runs (single instance)
//   sampler.lock   held with flock by the one process allowed to write stats.db (heavyd or the app)
// While the heartbeat is fresh and its pid is alive the app does not sample: it shows the daemon's snapshot.
// SPDX-License-Identifier: MIT
import Darwin
import Foundation

public struct Heartbeat: Codable, Equatable {
    public let pid: Int32
    public let ts: Double
    public let version: String

    public init(pid: Int32, ts: Double, version: String) { self.pid = pid; self.ts = ts; self.version = version }
}

public enum DaemonLink {
    /// A heartbeat older than this means the daemon is gone (it writes one per second).
    public static let staleAfter: Double = 5

    public static func heartbeatPath(_ state: String) -> String { state + "/heavyd.json" }
    public static func snapshotPath(_ state: String) -> String { state + "/snapshot.json" }
    public static func samplerLockPath(_ state: String) -> String { state + "/sampler.lock" }
    public static func lockPath(_ state: String) -> String { state + "/heavyd.lock" }

    public static func processAlive(_ pid: Int32) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }

    public static func publish(state: String, snapshot: Snapshot, pid: Int32 = getpid(), version: String) throws {
        try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        try encoder.encode(snapshot).write(to: URL(fileURLWithPath: snapshotPath(state)), options: .atomic)
        try encoder.encode(Heartbeat(pid: pid, ts: snapshot.now, version: version))
            .write(to: URL(fileURLWithPath: heartbeatPath(state)), options: .atomic)
    }

    public static func heartbeat(state: String) -> Heartbeat? {
        FileManager.default.contents(atPath: heartbeatPath(state)).flatMap { try? JSONDecoder().decode(Heartbeat.self, from: $0) }
    }

    /// The daemon's heartbeat when it is fresh and its process exists, otherwise nil.
    public static func liveHeartbeat(state: String, now: Double = Date().timeIntervalSince1970) -> Heartbeat? {
        guard let beat = heartbeat(state: state), now - beat.ts <= staleAfter, processAlive(beat.pid) else { return nil }
        return beat
    }

    /// The daemon's latest snapshot, or nil when no daemon is sampling (the caller then samples itself).
    public static func snapshot(state: String, now: Double = Date().timeIntervalSince1970) -> Snapshot? {
        guard liveHeartbeat(state: state, now: now) != nil,
              let data = FileManager.default.contents(atPath: snapshotPath(state)) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    /// Remove the heartbeat on a clean exit so the app takes over at once instead of after `staleAfter`.
    public static func retire(state: String, pid: Int32 = getpid()) {
        guard heartbeat(state: state)?.pid == pid else { return }
        try? FileManager.default.removeItem(atPath: heartbeatPath(state))
    }

    /// Take the single-instance lock. The returned descriptor must stay open for the life of the process.
    public static func acquireLock(state: String) -> Int32? {
        try? FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
        let fd = open(lockPath(state), O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 { close(fd); return nil }
        return fd
    }
}
