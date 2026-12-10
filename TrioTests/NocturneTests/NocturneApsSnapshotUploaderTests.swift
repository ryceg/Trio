import CoreData
import Foundation
import NocturneSDK
import Swinject
import Testing

@testable import Trio

@Suite("Nocturne APS Snapshot Uploader Tests", .serialized) struct NocturneApsSnapshotUploaderTests {
    let stack: CoreDataStack
    let uploader: NocturneApsSnapshotUploader

    init() async throws {
        let stack = try await CoreDataStack.createForTests()
        self.stack = stack
        uploader = NocturneApsSnapshotUploader(
            makeContext: { stack.newTaskContext() },
            determinationStorage: BaseDeterminationStorage(resolver: Container(), contextProvider: { stack.newTaskContext() })
        )
    }

    @discardableResult private func insertDetermination(
        deliverAt: Date = Date().addingTimeInterval(-60),
        enacted: Bool = false,
        setsTempBasal: Bool = true,
        iobForecast: [Int32]? = nil
    ) async throws -> UUID {
        let id = UUID()
        let context = stack.newTaskContext()
        try await context.perform {
            let row = OrefDetermination(context: context)
            row.id = id
            row.deliverAt = deliverAt
            row.timestamp = deliverAt
            row.enacted = enacted
            row.reason = "Eventual BG 132 >= 100"
            row.glucose = NSDecimalNumber(value: 145)
            row.eventualBG = NSDecimalNumber(value: 132)
            row.currentTarget = NSDecimalNumber(value: 100)
            row.iob = NSDecimalNumber(value: 1.5)
            row.cob = 20
            row.insulinReq = NSDecimalNumber(value: 0.5)
            row.sensitivityRatio = NSDecimalNumber(value: 1.1)
            // Without a temp basal, Trio stores nil, as OpenAPS.processDetermination does; the
            // model's default for both is 0.
            row.rate = setsTempBasal ? NSDecimalNumber(value: 1.25) : nil
            row.duration = setsTempBasal ? NSDecimalNumber(value: 30) : nil
            row.smbToDeliver = NSDecimalNumber(value: 0.25)
            if let iobForecast {
                let forecast = Forecast(context: context)
                forecast.id = UUID()
                forecast.date = deliverAt
                forecast.type = "iob"
                forecast.orefDetermination = row
                for (index, value) in iobForecast.enumerated() {
                    let forecastValue = ForecastValue(context: context)
                    forecastValue.index = Int32(index)
                    forecastValue.value = value
                    forecastValue.forecast = forecast
                }
            }
            try context.save()
        }
        return id
    }

    private func setEnacted(_ id: UUID) async throws {
        let context = stack.newTaskContext()
        try await context.perform {
            let request: NSFetchRequest<OrefDetermination> = OrefDetermination.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
            let row = try #require(try context.fetch(request).first)
            row.enacted = true
            row.timestamp = Date()
            try context.save()
        }
    }

    @Test("A new determination is pending without anyone setting its Nocturne flag") func newDeterminationIsPending() async throws {
        try await insertDetermination()

        let pending = try await uploader.pending()

        #expect(pending.revisions.count == 1)
        #expect(pending.snapshots.count == 1)
    }

    @Test("A suggestion becomes an APS snapshot in mg/dL, not enacted") func mapsSuggestion() async throws {
        let deliverAt = Date().addingTimeInterval(-120)
        let id = try await insertDetermination(deliverAt: deliverAt)

        let snapshot = try #require(try await uploader.pending().snapshots.first)

        #expect(snapshot.syncIdentifier == id.uuidString)
        #expect(snapshot.correlationId == id.uuidString)
        #expect(snapshot.dataSource == NocturneRecord.dataSource)
        #expect(snapshot.app == NocturneRecord.app)
        #expect(snapshot.aidAlgorithm == .trio)
        #expect(snapshot.timestamp == deliverAt)
        #expect(snapshot.currentBg == 145)
        #expect(snapshot.eventualBg == 132)
        #expect(snapshot.targetBg == 100)
        #expect(snapshot.iob == 1.5)
        #expect(snapshot.cob == 20)
        #expect(snapshot.recommendedBolus == 0.5)
        #expect(snapshot.enacted == false)
        #expect(snapshot.enactedRate == nil)
        #expect(snapshot.enactedBolusVolume == nil)
        #expect(snapshot.enactedJson == nil)
        #expect(snapshot.suggestedJson?.contains("Eventual BG 132") == true)
    }

    @Test("An enacted determination carries what the loop enacted") func mapsEnacted() async throws {
        try await insertDetermination(enacted: true)

        let snapshot = try #require(try await uploader.pending().snapshots.first)

        #expect(snapshot.enacted == true)
        #expect(snapshot.enactedRate == 1.25)
        #expect(snapshot.enactedDuration == 30)
        #expect(snapshot.enactedBolusVolume == 0.25)
        #expect(snapshot.enactedJson != nil)
    }

    @Test("An enacted cycle that left the temp basal running has no enacted rate, not a zero temp") func mapsNoTempChange(
    ) async throws {
        try await insertDetermination(enacted: true, setsTempBasal: false)

        let snapshot = try #require(try await uploader.pending().snapshots.first)

        #expect(snapshot.enacted == true)
        #expect(snapshot.enactedRate == nil)
        #expect(snapshot.enactedDuration == nil)
        #expect(snapshot.enactedBolusVolume == 0.25)
    }

    @Test("Values the algorithm did not give are left out rather than sent as 0") func leavesOutMissingValues() async throws {
        let id = try await insertDetermination()
        let context = stack.newTaskContext()
        try await context.perform {
            let request: NSFetchRequest<OrefDetermination> = OrefDetermination.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
            let row = try #require(try context.fetch(request).first)
            row.sensitivityRatio = nil
            row.insulinReq = nil
            try context.save()
        }

        let snapshot = try #require(try await uploader.pending().snapshots.first)

        #expect(snapshot.sensitivityRatio == nil)
        #expect(snapshot.recommendedBolus == nil)
        #expect(snapshot.currentBg == 145)
    }

    @Test("Without forecasts there are no curves and no curve start") func noForecasts() async throws {
        try await insertDetermination()

        let snapshot = try #require(try await uploader.pending().snapshots.first)

        #expect(snapshot.predictedIobJson == nil)
        #expect(snapshot.predictedStartTimestamp == nil)
    }

    @Test("Forecasts become prediction curves") func mapsForecasts() async throws {
        let deliverAt = Date().addingTimeInterval(-60)
        try await insertDetermination(deliverAt: deliverAt, iobForecast: [145, 140, 136])

        let snapshot = try #require(try await uploader.pending().snapshots.first)

        #expect(snapshot.predictedIobJson == "[145,140,136]")
        #expect(snapshot.predictedDefaultJson == "[145,140,136]")
        #expect(snapshot.predictedStartTimestamp == deliverAt)
    }

    @Test("A determination marked uploaded is no longer pending") func markedDeterminationIsNotPending() async throws {
        try await insertDetermination()

        try await uploader.markUploaded(try await uploader.pending())

        #expect(try await uploader.pending().revisions.isEmpty)
    }

    @Test("A determination enacted while its upload was in flight stays pending") func enactedInFlightStaysPending() async throws {
        let id = try await insertDetermination()
        let pending = try await uploader.pending()

        try await setEnacted(id)
        try await uploader.markUploaded(pending)

        let snapshot = try #require(try await uploader.pending().snapshots.first)
        #expect(snapshot.enacted == true)
    }

    @Test("A determination older than a day is not pending") func oldDeterminationIsNotPending() async throws {
        try await insertDetermination(deliverAt: Date().addingTimeInterval(-25 * 60 * 60))

        #expect(try await uploader.pending().revisions.isEmpty)
    }
}
