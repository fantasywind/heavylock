// config.get / config.set over the keys heavyd lets a client change; values live in the shared heavy config file.
// SPDX-License-Identifier: MIT
import Foundation
import HeavyCore
import LilasIPC
import LilasIPCServer

public struct HeavyConfigProvider: ConfigProvider {
    public static let keys = ["MAX", "RESERVE_CORES", "NOTIFY", "QUEUE_TIMEOUT_SECS", "STUCK_SECS"]

    public init() {}

    static func read(_ config: HeavyConfig) -> [String: IPCScalar] {
        [
            "MAX": .number(Double(config.max)),
            "RESERVE_CORES": .number(Double(config.reserveCores)),
            "NOTIFY": .bool(config.values["NOTIFY"].map { $0 != "0" && $0 != "false" } ?? true),
            "QUEUE_TIMEOUT_SECS": .number(Double(config.int("QUEUE_TIMEOUT_SECS", QueueTimeoutDetector.defaultTimeoutSecs))),
            "STUCK_SECS": .number(Double(config.stuckSecs)),
        ]
    }

    public func get(keys requested: [String]?) throws -> [String: IPCScalar] {
        let all = Self.read(HeavyConfig.load())
        guard let requested else { return all }
        guard requested.allSatisfy({ all[$0] != nil }) else {
            throw IPCServerError(code: IPCErrorCode.invalidParams, message: "Unknown config key; known: \(Self.keys.joined(separator: ", "))")
        }
        return all.filter { requested.contains($0.key) }
    }

    /// Validates every value before writing any, so a bad request changes nothing.
    public func set(values: [String: IPCScalar]) throws -> [String: IPCScalar] {
        func invalid(_ message: String) -> IPCServerError { IPCServerError(code: IPCErrorCode.invalidParams, message: message) }
        var text: [String: String] = [:]
        for (key, value) in values {
            switch (key, value) {
            case ("NOTIFY", .bool(let on)): text[key] = on ? "1" : "0"
            case ("MAX", .number(let n)), ("QUEUE_TIMEOUT_SECS", .number(let n)):
                guard n == n.rounded(), n >= 1, n <= 100_000 else { throw invalid("\(key) must be a whole number from 1 to 100000") }
                text[key] = String(Int(n))
            case ("STUCK_SECS", .number(let n)):
                guard n == n.rounded(), n >= 0, n <= 10_000_000 else { throw invalid("\(key) must be a whole number from 0 (off) to 10000000") }
                text[key] = String(Int(n))
            case ("RESERVE_CORES", .number(let n)):
                guard n == n.rounded(), n >= 0, n <= 1_024 else { throw invalid("\(key) must be a whole number from 0 to 1024") }
                text[key] = String(Int(n))
            case ("MAX", _), ("QUEUE_TIMEOUT_SECS", _), ("STUCK_SECS", _), ("RESERVE_CORES", _), ("NOTIFY", _): throw invalid("Wrong value type for \(key)")
            default: throw invalid("Unknown config key \(key); known: \(Self.keys.joined(separator: ", "))")
            }
        }
        for (key, value) in text.sorted(by: { $0.key < $1.key }) { try HeavyConfig.set(key, value) }
        return Self.read(HeavyConfig.load()).filter { values[$0.key] != nil }
    }
}
