// Shared configuration, read from the same file as bin/heavy (~/.config/heavylock/config).
// SPDX-License-Identifier: MIT
import Foundation

public func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }
public func LF(_ key: String, _ args: CVarArg...) -> String { String(format: L(key), arguments: args) }

public let home = FileManager.default.homeDirectoryForCurrentUser.path

public func expandTilde(_ p: String) -> String { p.hasPrefix("~") ? home + p.dropFirst() : p }

public struct HeavyConfig {
    public static var path: String {
        ProcessInfo.processInfo.environment["HEAVY_CONFIG"] ?? home + "/.config/heavylock/config"
    }

    public let values: [String: String]
    public let ncpu: Int

    public init(values: [String: String], ncpu: Int) { self.values = values; self.ncpu = ncpu }

    /// File first, then HEAVY_<KEY> environment variables, which win (same order as bin/heavy).
    public static func load() -> HeavyConfig {
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        var values: [String: String] = [:]
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
            guard !key.isEmpty, key.allSatisfy({ $0.isUppercase || $0 == "_" }) else { continue }
            values[key] = expandTilde(value)
        }
        for (name, value) in ProcessInfo.processInfo.environment where name.hasPrefix("HEAVY_") && !value.isEmpty {
            let key = String(name.dropFirst("HEAVY_".count))
            if !key.isEmpty, key.allSatisfy({ $0.isUppercase || $0 == "_" }) { values[key] = value }
        }
        return HeavyConfig(values: values, ncpu: sysctlInt("hw.ncpu") ?? 8)
    }

    public func int(_ key: String, _ fallback: Int) -> Int { values[key].flatMap { Int($0) } ?? fallback }

    // defaults mirror bin/heavy
    public var state: String { values["HOME"] ?? home + "/.local/state/heavylock" }
    public var min: Int { int("MIN", 1) }
    public var max: Int { int("MAX", Swift.max(2, Swift.min(8, ncpu / 2))) }
    public var reserveCores: Int { int("RESERVE_CORES", (ncpu + 4) / 5) }
    public var minFreePct: Int { int("MIN_FREE_PCT", 25) }
    public var warmSecs: Int { int("WARM_SECS", 10) }
    public var warmCores: Int { int("WARM_CORES", 2) }
    /// a running job older than this is "stuck": reported once and no longer holds a MIN slot (0 = off)
    public var stuckSecs: Int { int("STUCK_SECS", Self.defaultStuckSecs) }
    public static let defaultStuckSecs = 7200
    public var agentMode: AgentMode { AgentMode(rawValue: values["AGENT_MODE"] ?? "") ?? .guide }
    public var limit: Int { ncpu - reserveCores }

    /// Set one key in the config file, keeping every other line (and comments) as it is.
    public static func set(_ key: String, _ value: String) throws {
        let existing = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        var lines = existing.isEmpty ? [] : existing.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let pattern = try NSRegularExpression(pattern: "^\\s*\(key)\\s*=")
        if let i = lines.firstIndex(where: { pattern.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }) {
            lines[i] = "\(key)=\(value)"
        } else {
            lines.append("\(key)=\(value)")
        }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
}

public enum AgentMode: String, CaseIterable, Identifiable {
    case off, guide, nudge, wrap, enforce
    public var id: String { rawValue }
    public var level: String {
        switch self { case .off: return "L0"; case .guide: return "L1"; case .nudge: return "L2"; case .wrap: return "L3"; case .enforce: return "L4" }
    }
    public var title: String {
        switch self {
        case .off: return L("Off")
        case .guide: return L("Guide")
        case .nudge: return L("Nudge")
        case .wrap: return L("Auto-wrap")
        case .enforce: return L("Enforce")
        }
    }
    public var summary: String {
        switch self {
        case .off: return L("mode.off")
        case .guide: return L("mode.guide")
        case .nudge: return L("mode.nudge")
        case .wrap: return L("mode.wrap")
        case .enforce: return L("mode.enforce")
        }
    }
    public var tagline: String {
        switch self {
        case .off: return L("tagline.off")
        case .guide: return L("tagline.guide")
        case .nudge: return L("tagline.nudge")
        case .wrap: return L("tagline.wrap")
        case .enforce: return L("tagline.enforce")
        }
    }
    public var needsHooks: Bool { self == .nudge || self == .wrap || self == .enforce }
}
