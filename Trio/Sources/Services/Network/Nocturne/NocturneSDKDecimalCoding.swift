import Foundation

/// Keeps Decimal values coded as JSON numbers throughout Trio.
///
/// NocturneSDK extends `KeyedEncodingContainerProtocol` and `KeyedDecodingContainerProtocol`
/// with public overloads that code a Decimal as a string, as its generated models expect.
/// Until Swift's member import visibility is enabled, extension members of a module imported by
/// any file are visible in every file, so those overloads would take over the synthesized
/// Codable conformances of all of Trio's types: settings files would be written with strings
/// where numbers were, and existing files would no longer decode.
///
/// A member of the concrete container type is chosen over a protocol extension member, so these
/// overloads win, and hand each value to the standard generic coding.
extension KeyedEncodingContainer {
    mutating func encode(_ value: Decimal, forKey key: Key) throws {
        try encodeAsEncodable(value, forKey: key)
    }

    mutating func encodeIfPresent(_ value: Decimal?, forKey key: Key) throws {
        try encodeIfPresentAsEncodable(value, forKey: key)
    }

    private mutating func encodeAsEncodable<T: Encodable>(_ value: T, forKey key: Key) throws {
        try encode(value, forKey: key)
    }

    private mutating func encodeIfPresentAsEncodable<T: Encodable>(_ value: T?, forKey key: Key) throws {
        try encodeIfPresent(value, forKey: key)
    }
}

extension KeyedDecodingContainer {
    func decode(_ type: Decimal.Type, forKey key: Key) throws -> Decimal {
        try decodeAsDecodable(type, forKey: key)
    }

    func decodeIfPresent(_ type: Decimal.Type, forKey key: Key) throws -> Decimal? {
        try decodeIfPresentAsDecodable(type, forKey: key)
    }

    private func decodeAsDecodable<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        try decode(type, forKey: key)
    }

    private func decodeIfPresentAsDecodable<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T? {
        try decodeIfPresent(type, forKey: key)
    }
}
