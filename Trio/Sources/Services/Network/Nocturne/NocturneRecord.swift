import Foundation

/// Conventions every record Trio writes to Nocturne follows.
enum NocturneRecord {
    /// The writer of the record. Nocturne keys each record on `dataSource` and
    /// `syncIdentifier`, so re-uploading a record updates it rather than adding a copy.
    static let dataSource = "trio"

    /// The uploading app. Nocturne reads some records differently when they come from Trio,
    /// for example temp basals default to an algorithm origin.
    static let app = "Trio"

    /// Records per bulk request. Nocturne accepts up to 1000; a smaller request is quicker
    /// to repeat when a poor connection drops it.
    static let bulkLimit = 500

    /// The `patientDeviceId` that tells Nocturne a record came from no registered device, which
    /// also stops Nocturne attributing it to one.
    static let noRegisteredDevice = "00000000-0000-0000-0000-000000000000"

    /// `value` as the Double its decimal text reads as, to 15 significant digits, which Nocturne
    /// stores and serves. Trio keeps doses, rates and therapy values as Decimals, as Nightscout
    /// receives them in text. Foundation's `doubleValue` builds the Double by arithmetic that can
    /// land a step away (0.06999999999999999 for 0.07), and a Decimal Trio made from a Double can
    /// carry stray digits (0.1000000000000000512); 15 digits, as many as every Double holds,
    /// keeps every value Trio means and drops those.
    static func double(_ value: Decimal) -> Double {
        let parsed = Double(value.description) ?? NSDecimalNumber(decimal: value).doubleValue
        return Double(String(format: "%.15g", parsed)) ?? parsed
    }

    static func double(_ value: NSDecimalNumber) -> Double {
        double(value.decimalValue)
    }

    /// The offset of local time at `date`, in minutes, which Nocturne uses to show local time.
    static func utcOffset(at date: Date, in timeZone: TimeZone = .current) -> Int {
        timeZone.secondsFromGMT(for: date) / 60
    }
}
