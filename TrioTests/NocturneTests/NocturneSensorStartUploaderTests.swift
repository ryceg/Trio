import Foundation
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Sensor Start Uploader Tests") struct NocturneSensorStartUploaderTests {
    private func sensorStart(at date: Date, notes: String = "") -> NightscoutTreatment {
        NightscoutTreatment(
            duration: nil,
            rawDuration: nil,
            rawRate: nil,
            absolute: nil,
            rate: nil,
            eventType: .nsSensorChange,
            createdAt: date,
            enteredBy: NightscoutTreatment.local,
            bolus: nil,
            insulin: nil,
            notes: notes,
            carbs: nil,
            fat: nil,
            protein: nil,
            targetTop: nil,
            targetBottom: nil
        )
    }

    private func uploader(_ starts: [NightscoutTreatment], defaults: UserDefaults) -> NocturneSensorStartUploader {
        NocturneSensorStartUploader(sensorStarts: { starts }, defaults: defaults)
    }

    private func makeDefaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "NocturneSensorStartUploaderTests.\(UUID().uuidString)"))
    }

    @Test("A sensor start becomes a sensor start device event keyed on its time") func mapsSensorStart() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)

        let event = try #require(NocturneSensorStartUploader.deviceEvent(from: sensorStart(at: date, notes: "8G activated")))

        #expect(event.eventType == .sensorStart)
        #expect(event.timestamp == date)
        #expect(event.notes == "8G activated")
        #expect(event.dataSource == NocturneRecord.dataSource)
        #expect(event.syncIdentifier == "cgm-sensor-start:1800000000000")
    }

    @Test("Empty notes are left out") func emptyNotes() throws {
        let event = try #require(NocturneSensorStartUploader.deviceEvent(from: sensorStart(at: Date())))

        #expect(event.notes == nil)
    }

    @Test("Every start is pending at first, oldest first") func allStartsPending() async throws {
        let now = Date()
        let starts = [sensorStart(at: now), sensorStart(at: now.addingTimeInterval(-10 * 24 * 3600))]

        let pending = await uploader(starts, defaults: try makeDefaults()).pending()

        #expect(pending.map(\.timestamp) == [now.addingTimeInterval(-10 * 24 * 3600), now])
    }

    @Test("Starts already uploaded are not pending, whatever their order in the file") func uploadedStartsAreNotPending(
    ) async throws {
        let now = Date()
        let defaults = try makeDefaults()
        let current = sensorStart(at: now)
        // A second sensor whose session started earlier, but was seen after the current one was uploaded.
        let earlier = sensorStart(at: now.addingTimeInterval(-3600))
        let first = uploader([current], defaults: defaults)
        first.markUploaded(await first.pending(), recorded: await first.recorded())

        let pending = await uploader([current, earlier], defaults: defaults).pending()

        #expect(pending.map(\.timestamp) == [now.addingTimeInterval(-3600)])
    }

    @Test("Starts that left the file are forgotten") func forgetsStartsNoLongerRecorded() async throws {
        let now = Date()
        let defaults = try makeDefaults()
        let old = sensorStart(at: now.addingTimeInterval(-40 * 24 * 3600))
        let recent = sensorStart(at: now)
        let before = uploader([old], defaults: defaults)
        before.markUploaded(await before.pending(), recorded: await before.recorded())

        let after = uploader([recent], defaults: defaults)
        after.markUploaded(await after.pending(), recorded: await after.recorded())

        #expect(after.uploadedIdentifiers() == ["cgm-sensor-start:\(Int64((now.timeIntervalSince1970 * 1000).rounded()))"])
    }
}
