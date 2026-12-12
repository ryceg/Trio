import Foundation
import Testing

@testable import Trio

@Suite("Nocturne Record Tests") struct NocturneRecordTests {
    @Test("A Decimal goes to Nocturne as the Double its text reads as", arguments: [
        "0.07", "0.11", "0.14", "0.175", "0.3", "0.35", "1.025", "123.45", "0", "35"
    ])
    func decimalToNearestDouble(text: String) throws {
        let decimal = try #require(Decimal(string: text))
        let nearest = try #require(Double(text))

        #expect(NocturneRecord.double(decimal) == nearest)
        #expect(NocturneRecord.double(NSDecimalNumber(decimal: decimal)) == nearest)
    }

    @Test("A Decimal made from a Double goes to Nocturne without the stray digits it carries")
    func decimalFromDouble() throws {
        #expect(NocturneRecord.double(Decimal(0.1)) == 0.1)
        #expect(NocturneRecord.double(Decimal(1.35)) == 1.35)
        #expect(NocturneRecord.double(try #require(Decimal(string: "0.1000000000000000512"))) == 0.1)
    }

    @Test("Every rate and dose on a thousandth step keeps its text in JSON") func thousandthSteps() throws {
        let encoder = JSONEncoder()
        for thousandths in 0 ... 30000 {
            let decimal = Decimal(thousandths) / 1000
            let json = try #require(String(data: try encoder.encode([NocturneRecord.double(decimal)]), encoding: .utf8))
            let expected = "[\(decimal)]"
            if json != expected {
                Issue.record("\(decimal) encoded as \(json)")
                return
            }
        }
    }
}
