import CoreData
import Foundation
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Pump History Uploader Tests", .serialized) struct NocturnePumpHistoryUploaderTests {
    typealias EventType = PumpEventStored.EventType

    let stack: CoreDataStack
    let uploader: NocturnePumpHistoryUploader

    init() async throws {
        let stack = try await CoreDataStack.createForTests()
        self.stack = stack
        uploader = NocturnePumpHistoryUploader(makeContext: { stack.newTaskContext() })
    }

    @discardableResult private func insertEvent(
        _ type: EventType,
        at timestamp: Date = Date().addingTimeInterval(-300),
        note: String? = nil,
        configure: @escaping (PumpEventStored, NSManagedObjectContext) -> Void = { _, _ in }
    ) async throws -> String {
        let id = UUID().uuidString
        let context = stack.newTaskContext()
        try await context.perform {
            let event = PumpEventStored(context: context)
            event.id = id
            event.timestamp = timestamp
            event.type = type.rawValue
            event.note = note
            configure(event, context)
            try context.save()
        }
        return id
    }

    @discardableResult private func insertBolus(
        _ amount: Decimal,
        programmed: Decimal? = nil,
        isSMB: Bool,
        isExternal: Bool = false,
        at timestamp: Date = Date().addingTimeInterval(-300)
    ) async throws -> String {
        try await insertEvent(.bolus, at: timestamp) { event, context in
            let bolus = BolusStored(context: context)
            bolus.amount = amount as NSDecimalNumber
            bolus.programmedAmount = (programmed ?? amount) as NSDecimalNumber
            bolus.isSMB = isSMB
            bolus.isExternal = isExternal
            bolus.pumpEvent = event
        }
    }

    @discardableResult private func insertTempBasal(
        rate: Decimal,
        duration: Int16,
        isScheduledBasal: Bool = false,
        automatic: Bool? = nil
    ) async throws -> String {
        try await insertEvent(.tempBasal) { event, context in
            let tempBasal = TempBasalStored(context: context)
            tempBasal.rate = rate as NSDecimalNumber
            tempBasal.duration = duration
            tempBasal.isScheduledBasal = isScheduledBasal
            tempBasal.automatic = automatic.map(NSNumber.init(value:))
            tempBasal.pumpEvent = event
        }
    }

    @Test("A new pump event is pending without anyone setting its Nocturne flag") func newEventIsPending() async throws {
        try await insertBolus(1.0, isSMB: false)

        let pending = try await uploader.pending()

        #expect(pending.objectIDs.count == 1)
        #expect(pending.boluses.count == 1)
    }

    @Test("An SMB becomes an automatic algorithm bolus") func mapsSMB() async throws {
        let date = Date().addingTimeInterval(-120)
        let id = try await insertBolus(0.5, isSMB: true, at: date)

        let bolus = try #require(try await uploader.pending().boluses.first)

        #expect(bolus.syncIdentifier == id)
        #expect(bolus.dataSource == NocturneRecord.dataSource)
        #expect(bolus.app == NocturneRecord.app)
        #expect(bolus.timestamp == date)
        #expect(bolus.utcOffset == NocturneRecord.utcOffset(at: date))
        #expect(bolus.insulin == 0.5)
        #expect(bolus.kind == .algorithm)
        #expect(bolus.automatic == true)
    }

    @Test("A bolus the user gave is a manual bolus with its programmed amount") func mapsManualBolus() async throws {
        try await insertBolus(2.5, programmed: 5, isSMB: false)

        let bolus = try #require(try await uploader.pending().boluses.first)

        #expect(bolus.insulin == 2.5)
        #expect(bolus.programmed == 5)
        #expect(bolus.kind == .manual)
        #expect(bolus.automatic == false)
        #expect(bolus.patientDeviceId == nil)
    }

    @Test("External insulin is a manual bolus from no registered device") func mapsExternalInsulin() async throws {
        try await insertBolus(4, isSMB: false, isExternal: true)

        let bolus = try #require(try await uploader.pending().boluses.first)

        #expect(bolus.insulin == 4)
        #expect(bolus.kind == .manual)
        #expect(bolus.patientDeviceId == "00000000-0000-0000-0000-000000000000")
    }

    @Test("A temp basal carries its rate and duration") func mapsTempBasal() async throws {
        let id = try await insertTempBasal(rate: 1.25, duration: 30)

        let tempBasal = try #require(try await uploader.pending().tempBasals.first)

        #expect(tempBasal.syncIdentifier == id)
        #expect(tempBasal.rate == 1.25)
        #expect(tempBasal.durationMinutes == 30)
        #expect(tempBasal.origin == nil)
    }

    @Test(
        "A temp basal is the algorithm's when the pump says it was automatic, and otherwise states no origin",
        arguments: [(true, TempBasalOrigin.algorithm), (false, nil)] as [(Bool, TempBasalOrigin?)]
    ) func mapsTempBasalOrigin(automatic: Bool, origin: TempBasalOrigin?) async throws {
        try await insertTempBasal(rate: 1.25, duration: 30, automatic: automatic)

        let tempBasal = try #require(try await uploader.pending().tempBasals.first)

        #expect(tempBasal.origin == origin)
    }

    @Test("A scheduled basal report is not pending") func scheduledBasalIsNotPending() async throws {
        try await insertTempBasal(rate: 0.8, duration: 0, isScheduledBasal: true)

        #expect(try await uploader.pending().objectIDs.isEmpty)
    }

    @Test("Invalid temp basals stay unmarked and a cancellation still uploads") func skipsInvalidTempBasals() async throws {
        try await insertTempBasal(rate: -1, duration: 30)
        try await insertTempBasal(rate: 1, duration: -5)
        let cancellation = try await insertTempBasal(rate: 0, duration: 0)

        let pending = try await uploader.pending()

        #expect(pending.tempBasals.map(\.syncIdentifier) == [cancellation])
        #expect(pending.objectIDs.count == 1)
    }

    @Test("Pump events become device events") func mapsDeviceEvents() async throws {
        let expected: [(EventType, DeviceEventType)] = [
            (.pumpSuspend, .pumpSuspend),
            (.pumpResume, .pumpResume),
            (.rewind, .insulinChange),
            (.prime, .priming),
            (.siteChange, .siteChange)
        ]
        var expectedByID: [String: DeviceEventType] = [:]
        for (type, deviceEventType) in expected {
            expectedByID[try await insertEvent(type)] = deviceEventType
        }

        let deviceEvents = try await uploader.pending().deviceEvents

        #expect(deviceEvents.count == expected.count)
        for deviceEvent in deviceEvents {
            #expect(deviceEvent.eventType == deviceEvent.syncIdentifier.flatMap { expectedByID[$0] })
        }
    }

    @Test("A pump alarm becomes an announcement") func mapsPumpAlarm() async throws {
        try await insertEvent(.pumpAlarm, note: "Occlusion")

        let note = try #require(try await uploader.pending().notes.first)

        #expect(note.text == "Pump alarm: Occlusion")
        #expect(note.isAnnouncement == true)
    }

    @Test("A pump event marked uploaded is no longer pending") func markedEventIsNotPending() async throws {
        try await insertBolus(1.0, isSMB: false)

        try await uploader.markUploaded(try await uploader.pending())

        #expect(try await uploader.pending().objectIDs.isEmpty)
    }

    @Test("A bolus revised while its upload was in flight stays pending") func revisedEventStaysPending() async throws {
        let id = try await insertBolus(5, isSMB: false)
        let pending = try await uploader.pending()

        let context = stack.newTaskContext()
        try await context.perform {
            let request: NSFetchRequest<PumpEventStored> = PumpEventStored.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id)
            let event = try #require(try context.fetch(request).first)
            event.bolus?.amount = 2.5 as NSDecimalNumber
            try context.save()
        }
        try await uploader.markUploaded(pending)

        let bolus = try #require(try await uploader.pending().boluses.first)
        #expect(bolus.insulin == 2.5)
    }

    @Test("A pump event older than a day is not pending") func oldEventIsNotPending() async throws {
        try await insertBolus(1.0, isSMB: false, at: Date().addingTimeInterval(-25 * 60 * 60))

        #expect(try await uploader.pending().objectIDs.isEmpty)
    }

    @Test("A pump event Nocturne has no record for is pending but becomes none") func eventWithoutRecord() async throws {
        try await insertEvent(.pumpBattery)

        let pending = try await uploader.pending()

        #expect(pending.objectIDs.count == 1)
        #expect(pending.count == 0)
    }
}
