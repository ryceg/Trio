import Foundation
import NocturneSDK

/// The notes Trio writes to Nocturne, which are the "Note" treatments it writes to Nightscout.
enum NocturneNote {
    /// Nocturne measures note length in UTF-16 code units.
    static let lengthLimit = 10000

    /// Keep the longest prefix that fits without splitting a character.
    static func limitedText(_ text: String) -> String {
        var length = 0
        return String(text.prefix { character in
            length += character.utf16.count
            return length <= lengthLimit
        })
    }

    /// A note with `text`, cut to `lengthLimit`, at `date`.
    static func request(text: String, at date: Date, syncIdentifier: String) -> UpsertNoteRequest {
        UpsertNoteRequest(
            timestamp: date,
            utcOffset: NocturneRecord.utcOffset(at: date),
            app: NocturneRecord.app,
            dataSource: NocturneRecord.dataSource,
            text: limitedText(text),
            eventType: PumpEventStored.EventType.nsNote.rawValue,
            syncIdentifier: syncIdentifier
        )
    }

    /// Uploads a note with `text` at `date` under a new identifier: each note is a record of its
    /// own, as each Nightscout note is.
    static func upload(text: String, at date: Date, to site: NocturneSite) async throws {
        let note = request(text: text, at: date, syncIdentifier: UUID().uuidString)
        _ = try await NoteAPI.noteCreateBulk(upsertNoteRequest: [note], apiConfiguration: site.apiConfiguration)
    }
}
