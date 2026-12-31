import CoreData
import Foundation
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Glucose Uploader Tests", .serialized) struct NocturneGlucoseUploaderTests {
    let stack: CoreDataStack
    let uploader: NocturneGlucoseUploader

    init() async throws {
        let stack = try await CoreDataStack.createForTests()
        self.stack = stack
        uploader = NocturneGlucoseUploader(makeContext: { stack.newTaskContext() })
    }

    @discardableResult private func insertGlucose(
        _ glucose: Int16,
        at date: Date,
        direction: String? = "Flat",
        isManual: Bool = false,
        id: UUID? = UUID()
    ) async throws -> UUID? {
        let context = stack.newTaskContext()
        try await context.perform {
            let row = GlucoseStored(context: context)
            row.id = id
            row.date = date
            row.glucose = glucose
            row.direction = direction
            row.isManual = isManual
            try context.save()
        }
        return id
    }

    @Test("A new reading is pending without anyone setting its Nocturne flag") func newReadingIsPending() async throws {
        try await insertGlucose(120, at: Date())

        let pending = try await uploader.pending()

        #expect(pending.objectIDs.count == 1)
        #expect(pending.sensorGlucose.count == 1)
    }

    /// GlucoseStorage saves CGM readings with a batch insert, which must apply the flag's
    /// model default as an ordinary insert does.
    @Test("A batch-inserted reading is pending too") func batchInsertedReadingIsPending() async throws {
        let context = stack.newTaskContext()
        try await context.perform {
            var inserted = false
            let request = NSBatchInsertRequest(entityName: "GlucoseStored", managedObjectHandler: { object in
                guard !inserted, let row = object as? GlucoseStored else { return true }
                row.id = UUID()
                row.date = Date()
                row.glucose = 110
                inserted = true
                return false
            })
            try context.execute(request)
        }

        let pending = try await uploader.pending()

        #expect(pending.objectIDs.count == 1)
        #expect(pending.sensorGlucose.count == 1)
    }

    @Test("A CGM reading becomes sensor glucose keyed on its identifier") func mapsSensorGlucose() async throws {
        let date = Date().addingTimeInterval(-300)
        let id = try await insertGlucose(142, at: date, direction: "SingleUp")

        let reading = try #require(try await uploader.pending().sensorGlucose.first)

        #expect(reading.syncIdentifier == id?.uuidString)
        #expect(reading.dataSource == "trio")
        #expect(reading.app == "Trio")
        #expect(reading.mgdl == 142)
        #expect(reading.direction == .singleUp)
        #expect(reading.timestamp == date)
        #expect(reading.utcOffset == TimeZone.current.secondsFromGMT(for: date) / 60)
    }

    @Test("A manual reading becomes a fingerstick BG check in mg/dL") func mapsBGCheck() async throws {
        let id = try await insertGlucose(95, at: Date(), direction: nil, isManual: true)

        let pending = try await uploader.pending()
        let check = try #require(pending.bgChecks.first)

        #expect(pending.sensorGlucose.isEmpty)
        #expect(check.syncIdentifier == id?.uuidString)
        #expect(check.glucose == 95)
        #expect(check.units == .mgDl)
        #expect(check.glucoseType == .finger)
    }

    @Test("A reading marked uploaded is no longer pending") func markedReadingIsNotPending() async throws {
        try await insertGlucose(120, at: Date())
        let pending = try await uploader.pending()

        try await NocturneUploadMarker.markUploaded(GlucoseStored.self, pending.objectIDs, in: stack.newTaskContext())

        #expect(try await uploader.pending().objectIDs.isEmpty)
    }

    @Test("A reading older than a day is not pending") func oldReadingIsNotPending() async throws {
        try await insertGlucose(120, at: Date().addingTimeInterval(-25 * 60 * 60))

        #expect(try await uploader.pending().objectIDs.isEmpty)
    }

    @Test("A future reading stays out of the batch and its upload markers") func defersFutureReading() async throws {
        let now = Date()
        try await insertGlucose(95, at: now, isManual: true)
        try await insertGlucose(120, at: now.addingTimeInterval(4 * 60))
        try await insertGlucose(130, at: now.addingTimeInterval(6 * 60))

        let pending = try await uploader.pending()

        #expect(pending.sensorGlucose.map(\.mgdl) == [120])
        #expect(pending.bgChecks.map(\.glucose) == [95])
        #expect(pending.objectIDs.count == 2)
    }

    @Test("A reading without an identifier is pending but becomes no record") func readingWithoutIdentifier() async throws {
        try await insertGlucose(120, at: Date(), id: nil)

        let pending = try await uploader.pending()

        #expect(pending.objectIDs.count == 1)
        #expect(pending.sensorGlucose.isEmpty)
    }

    @Test("Triple arrows read as double arrows; the rest map one to one") func mapsDirections() {
        #expect(NocturneGlucoseUploader.glucoseDirection(.tripleUp) == .doubleUp)
        #expect(NocturneGlucoseUploader.glucoseDirection(.tripleDown) == .doubleDown)
        #expect(NocturneGlucoseUploader.glucoseDirection(.fortyFiveDown) == .fortyFiveDown)
        #expect(NocturneGlucoseUploader.glucoseDirection(.none) == ._none)
        #expect(NocturneGlucoseUploader.glucoseDirection(.notComputable) == .notComputable)
        #expect(NocturneGlucoseUploader.glucoseDirection(.rateOutOfRange) == .rateOutOfRange)
    }
}
