// The values of the machine-readable output. Encoded by JSONEncoder, which writes numbers in their shortest form and
// keeps nulls (an unknown value is null, never 0 and never left out).
// SPDX-License-Identifier: MIT
import Foundation

public indirect enum JSON: Encodable, Equatable {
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

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    public func encode(to encoder: Encoder) throws {
        switch self {
        case .null: var c = encoder.singleValueContainer(); try c.encodeNil()
        case .bool(let v): var c = encoder.singleValueContainer(); try c.encode(v)
        case .int(let v): var c = encoder.singleValueContainer(); try c.encode(v)
        case .double(let v): var c = encoder.singleValueContainer(); try c.encode(v)
        case .string(let v): var c = encoder.singleValueContainer(); try c.encode(v)
        case .array(let v): var c = encoder.singleValueContainer(); try c.encode(v)
        case .object(let v):
            var c = encoder.container(keyedBy: Key.self)
            for (k, value) in v { try c.encode(value, forKey: Key(k)) }
        }
    }

    public var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
