// The values of the machine-readable output. Written by hand, because JSONEncoder took longer than the queries did: keys are sorted,
// numbers are in their shortest form and nulls are kept (an unknown value is null, never 0 and never left out).
// SPDX-License-Identifier: MIT
import Foundation

public indirect enum JSON: Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    static func of(_ v: Int?) -> JSON { v.map(JSON.int) ?? .null }
    static func of(_ v: String?) -> JSON { v.map(JSON.string) ?? .null }
    static func of(_ v: Double?, places: Int = 3) -> JSON {
        guard let v, v.isFinite else { return .null }
        let scale = pow(10, Double(places))
        let rounded = (v * scale).rounded() / scale
        return rounded == rounded.rounded() && abs(rounded) < 1e15 ? .int(Int(rounded)) : .double(rounded)
    }

    public var text: String {
        var out: [UInt8] = []
        out.reserveCapacity(64 * 1024)
        write(&out)
        return String(decoding: out, as: UTF8.self)
    }

    private func write(_ out: inout [UInt8]) {
        switch self {
        case .null: out += Array("null".utf8)
        case .bool(let v): out += Array((v ? "true" : "false").utf8)
        case .int(let v): out += Array(String(v).utf8)
        case .double(let v): out += Array((v.isFinite ? String(v) : "null").utf8)
        case .string(let v): Self.quote(v, &out)
        case .array(let v):
            out.append(UInt8(ascii: "["))
            for (i, value) in v.enumerated() {
                if i > 0 { out.append(UInt8(ascii: ",")) }
                value.write(&out)
            }
            out.append(UInt8(ascii: "]"))
        case .object(let v):
            out.append(UInt8(ascii: "{"))
            for (i, key) in v.keys.sorted().enumerated() {
                if i > 0 { out.append(UInt8(ascii: ",")) }
                Self.quote(key, &out)
                out.append(UInt8(ascii: ":"))
                v[key]?.write(&out)
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    private static func quote(_ text: String, _ out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"): out += [UInt8(ascii: "\\"), byte]
            case 0x0A: out += Array("\\n".utf8)
            case 0x0D: out += Array("\\r".utf8)
            case 0x09: out += Array("\\t".utf8)
            case 0..<0x20: out += Array("\\u00\(byte < 16 ? "0" : "1")\(String(byte % 16, radix: 16))".utf8)
            default: out.append(byte)
            }
        }
        out.append(UInt8(ascii: "\""))
    }
}
