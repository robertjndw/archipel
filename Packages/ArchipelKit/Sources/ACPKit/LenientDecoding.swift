import Foundation

// Agents are written against different revisions of the schema and add fields freely, so
// everything optional is read leniently: a missing, null or mistyped optional field reads as
// absent instead of failing the whole message.

extension KeyedDecodingContainer {
    func lenient<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        (try? decodeIfPresent(type, forKey: key)) ?? nil
    }

    /// Decodes an array, dropping elements that fail to decode instead of failing the array.
    func lossyArray<T: Decodable>(_ type: T.Type, forKey key: Key) -> [T]? {
        lenient([Lossy<T>].self, forKey: key)?.compactMap(\.value)
    }

    /// Whether `lossyArray` left something out of `kept`: the array under `key` had more
    /// elements, or was not an array at all. For the few lists where a missing element changes
    /// what the rest means.
    func droppedElements<T>(of kept: [T], forKey key: Key) -> Bool {
        guard contains(key), (try? decodeNil(forKey: key)) == false else { return false }
        guard let all = lenient([JSONValue].self, forKey: key) else { return true }
        return all.count != kept.count
    }

    /// ACP capability markers are `true` or an object such as `{}`. Anything present that is not
    /// null or false counts as supported; a missing marker means unsupported.
    func capability(_ key: Key) -> Bool {
        guard contains(key), (try? decodeNil(forKey: key)) == false else { return false }
        if let flag = try? decode(Bool.self, forKey: key) { return flag }
        return true
    }

    /// Reads a field of a patch-style update. A missing key leaves the field as it was, JSON null
    /// clears it, and a value that does not decode is treated like a missing key: dropping one
    /// odd field beats wiping what an earlier update set.
    func patch<T: Decodable & Sendable & Hashable>(_ type: T.Type, forKey key: Key) -> Patch<T> {
        guard contains(key) else { return .unchanged }
        if (try? decodeNil(forKey: key)) == true { return .clear }
        return (try? decode(type, forKey: key)).map(Patch.set) ?? .unchanged
    }

    /// `patch(_:forKey:)` for a list, dropping elements that fail to decode like `lossyArray`.
    func lossyPatch<T: Decodable & Sendable & Hashable>(_ type: T.Type, forKey key: Key) -> Patch<[T]> {
        guard contains(key) else { return .unchanged }
        if (try? decodeNil(forKey: key)) == true { return .clear }
        return lossyArray(type, forKey: key).map(Patch.set) ?? .unchanged
    }
}

extension KeyedEncodingContainer {
    /// Writes a patch back in the shape `patch(_:forKey:)` reads: nothing, null or the value.
    mutating func encode<T: Encodable & Sendable & Hashable>(_ patch: Patch<T>, forKey key: Key) throws {
        switch patch {
        case .unchanged: break
        case .clear: try encodeNil(forKey: key)
        case let .set(value): try encode(value, forKey: key)
        }
    }
}

/// One field of an update that only carries what changed. Agents send a field to change it, null
/// to remove it, and leave it out to keep it, so a plain optional cannot tell the last two apart.
public enum Patch<Value: Sendable & Hashable>: Sendable, Hashable {
    case unchanged
    case clear
    case set(Value)

    public func apply(to value: inout Value?) {
        switch self {
        case .unchanged: break
        case .clear: value = nil
        case let .set(new): value = new
        }
    }

    /// `current` with the patch applied.
    public func applied(to current: Value?) -> Value? {
        var value = current
        apply(to: &value)
        return value
    }
}

/// Wraps an element so a bad one decodes to nil and the surrounding array keeps going.
struct Lossy<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: any Decoder) throws {
        value = try? T(from: decoder)
    }
}

/// A string-backed enum whose unknown values are kept or mapped rather than rejected. Public only
/// because the Codable witnesses of public types live in its extension.
public protocol OpenStringEnum: Codable, Hashable, Sendable {
    init(rawString: String)
    var rawString: String { get }
}

extension OpenStringEnum {
    public init(from decoder: any Decoder) throws {
        self.init(rawString: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawString)
    }
}
