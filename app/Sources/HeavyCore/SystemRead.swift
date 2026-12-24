// Machine values beyond CPU and memory: swap, thermal state and free disk space.
// SPDX-License-Identifier: MIT
import Darwin
import Foundation
import IOKit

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

    /// The performance level name ("Performance", "Efficiency", …) of each logical core, in the order of the per-core
    /// CPU counters. Empty when the system does not tell, as on Intel.
    public static let coreGroups: [String] = {
        let levels = (0..<(sysctlInt("hw.nperflevels") ?? 0)).compactMap { level -> (name: String, cores: Int)? in
            guard let cores = sysctlInt("hw.perflevel\(level).logicalcpu") else { return nil }
            var size = 0
            guard sysctlbyname("hw.perflevel\(level).name", nil, &size, nil, 0) == 0, size > 1 else { return nil }
            var name = [CChar](repeating: 0, count: size)
            guard sysctlbyname("hw.perflevel\(level).name", &name, &size, nil, 0) == 0 else { return nil }
            return (String(cString: name), cores)
        }
        return coreGroups(levels: levels, clusters: clusterTypes())
    }()

    /// `levels` are ordered fastest first, `clusters` is the cluster type letter of each core. The letters rank P over M
    /// over E; anything that does not add up gives no names rather than wrong ones.
    static func coreGroups(levels: [(name: String, cores: Int)], clusters: [String]) -> [String] {
        let types = ["P", "M", "E"].filter(clusters.contains)
        guard types.count == levels.count, clusters.allSatisfy(types.contains),
              zip(types, levels).allSatisfy({ type, level in clusters.filter { $0 == type }.count == level.cores })
        else { return [] }
        let names = Dictionary(uniqueKeysWithValues: zip(types, levels.map(\.name)))
        return clusters.compactMap { names[$0] }
    }

    /// `cluster-type` of each core from the device tree, by logical core number.
    private static func clusterTypes() -> [String] {
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpus != 0 else { return [] }
        defer { IOObjectRelease(cpus) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpus, "IODeviceTree", &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var types: [Int: String] = [:]
        while case let cpu = IOIteratorNext(iterator), cpu != 0 {
            defer { IOObjectRelease(cpu) }
            func property(_ key: String) -> Any? { IORegistryEntryCreateCFProperty(cpu, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
            guard let type = property("cluster-type") as? Data, let letter = type.first else { continue }
            let number = property("logical-cpu-id")
            guard let id = (number as? Int) ?? (number as? Data)?.first.map(Int.init) else { continue }
            types[id] = String(UnicodeScalar(letter))
        }
        let ordered = (0..<types.count).compactMap { types[$0] }
        return ordered.count == types.count ? ordered : []
    }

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
