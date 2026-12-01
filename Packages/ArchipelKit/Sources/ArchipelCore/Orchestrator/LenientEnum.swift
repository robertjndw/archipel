import Foundation

/// A string-backed enum that decodes an unknown value as `fallback` instead of failing, so one value
/// from a newer build cannot make a whole run file unreadable. Each conforming type picks the
/// fallback that does the least harm if the engine acts on it.
public protocol LenientEnum: RawRepresentable, Codable, CaseIterable, Sendable where RawValue == String {
    static var fallback: Self { get }
}

extension LenientEnum {
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? Self.fallback
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

extension KeyedDecodingContainer {
    func decodeArray<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> [T] {
        try decodeIfPresent([T].self, forKey: key) ?? []
    }
}
