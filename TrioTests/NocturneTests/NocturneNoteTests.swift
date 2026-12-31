import Foundation
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Note Tests") struct NocturneNoteTests {
    @Test("A note is a Nightscout-style Note from Trio at its time") func mapsNote() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)

        let note = NocturneNote.request(text: "Command failed", at: date, syncIdentifier: "note-1")

        #expect(note.timestamp == date)
        #expect(note.text == "Command failed")
        #expect(note.eventType == "Note")
        #expect(note.dataSource == NocturneRecord.dataSource)
        #expect(note.app == NocturneRecord.app)
        #expect(note.syncIdentifier == "note-1")
        #expect(note.utcOffset == NocturneRecord.utcOffset(at: date))
    }

    @Test("A note longer than Nocturne accepts is cut to the limit") func cutsLongNote() {
        let note = NocturneNote.request(
            text: String(repeating: "a", count: NocturneNote.lengthLimit + 5),
            at: Date(),
            syncIdentifier: "note-1"
        )

        #expect(note.text?.count == NocturneNote.lengthLimit)

        let prefix = String(repeating: "a", count: NocturneNote.lengthLimit - 1)
        let over = NocturneNote.request(text: prefix + "\u{1F4E1}", at: Date(), syncIdentifier: "note-2")
        #expect(over.text == prefix)
    }
}
