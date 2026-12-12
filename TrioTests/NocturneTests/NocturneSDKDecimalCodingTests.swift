import Foundation
import NocturneSDK
import Testing

@testable import Trio

/// NocturneSDK once extended the keyed coding containers with public overloads that coded a
/// Decimal as a string, which took over the synthesized conformances of all of Trio's types. Its
/// overloads are internal now; these keep Trio's own coding of Decimals as JSON numbers in view.
@Suite("NocturneSDK Decimal Coding Tests") struct NocturneSDKDecimalCodingTests {
    private struct Dose: Codable, Equatable {
        let amount: Decimal
        let maximum: Decimal?
    }

    @Test("Decimals are still encoded as JSON numbers") func encodesNumbers() throws {
        let data = try JSONEncoder().encode(Dose(amount: 1.5, maximum: 10))

        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["amount"] is NSNumber)
        #expect(json["maximum"] is NSNumber)
    }

    @Test("Decimals are still decoded from JSON numbers") func decodesNumbers() throws {
        let dose = try JSONDecoder().decode(Dose.self, from: Data(#"{"amount": 1.5, "maximum": 10}"#.utf8))

        #expect(dose == Dose(amount: 1.5, maximum: 10))
    }

    @Test("A missing optional Decimal decodes as nil") func decodesMissingOptional() throws {
        let dose = try JSONDecoder().decode(Dose.self, from: Data(#"{"amount": 2}"#.utf8))

        #expect(dose == Dose(amount: 2, maximum: nil))
    }
}
