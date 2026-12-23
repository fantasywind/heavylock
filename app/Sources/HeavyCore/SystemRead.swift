// Machine values beyond CPU and memory: swap, thermal state and free disk space.
// SPDX-License-Identifier: MIT
import Darwin
import Foundation

public enum SystemRead {
    /// Swap in bytes, nil when the system does not say.
    public static func swap() -> (used: Int, total: Int)? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
        return (Int(usage.xsu_used), Int(usage.xsu_total))
    }

    /// 0 nominal, 1 fair, 2 serious, 3 critical (the raw values of ProcessInfo.ThermalState)
    public static func thermal() -> Int { ProcessInfo.processInfo.thermalState.rawValue }

    public static let thermalNames = ["nominal", "fair", "serious", "critical"]

    /// Free space as the system reports it for important files (it counts purgeable space; statfs does not).
    public static func diskFree(_ path: String) -> Int? {
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage.map { Int($0) }
    }
}

/// Free disk space, read at most once a minute and off the sampling queue (the call takes milliseconds).
final class DiskSpace: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int?
    private var readAt: Double = 0

    /// The last value read, nil until the first read has finished.
    func free(_ path: String, now: Double) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        if now - readAt >= 60 {
            readAt = now
            DispatchQueue.global(qos: .utility).async { [self] in
                let read = SystemRead.diskFree(path)
                lock.withLock { value = read }
            }
        }
        return value
    }
}
