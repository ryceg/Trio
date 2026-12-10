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

    /// The offset of local time at `date`, in minutes, which Nocturne uses to show local time.
    static func utcOffset(at date: Date, in timeZone: TimeZone = .current) -> Int {
        timeZone.secondsFromGMT(for: date) / 60
    }
}
