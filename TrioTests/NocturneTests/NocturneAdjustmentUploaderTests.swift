import CoreData
import Foundation
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Adjustment Uploader Tests", .serialized) struct NocturneAdjustmentUploaderTests {
    let stack: CoreDataStack
    let uploader: NocturneAdjustmentUploader

    init() async throws {
        let stack = try await CoreDataStack.createForTests()
        self.stack = stack
        let defaults = try #require(UserDefaults(suiteName: "NocturneAdjustmentUploaderTests.\(UUID().uuidString)"))
        uploader = NocturneAdjustmentUploader(makeContext: { stack.newTaskContext() }, defaults: defaults)
    }

    private func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// Inserts an enabled override started at `start`, and, if `endedAt` is set, ends it the
    /// way AdjustmentManager does: a run holding the time it ran, and the row disabled.
    @discardableResult private func insertOverride(
        start: Date,
        duration: Decimal = 60,
        indefinite: Bool = false,
        endedAt: Date? = nil
    ) async throws -> String {
        let id = UUID().uuidString
        let context = stack.newTaskContext()
        try await context.perform {
            let override = OverrideStored(context: context)
            override.id = id
            override.name = "Exercise"
            override.date = start
            override.duration = NSDecimalNumber(decimal: duration)
            override.indefinite = indefinite
            override.percentage = 80
            override.target = NSDecimalNumber(value: 140)
            override.enabled = true
            if let endedAt {
                let run = OverrideRunStored(context: context)
                run.id = UUID()
                run.name = override.name
                run.startDate = start
                run.endDate = endedAt
                run.target = override.target
                run.override = override
                override.enabled = false
            }
            try context.save()
        }
        return id
    }

    @discardableResult private func insertTempTarget(
        start: Date,
        duration: Decimal = 30,
        target: Decimal = 150,
        endedAt: Date? = nil
    ) async throws -> UUID {
        let id = UUID()
        let context = stack.newTaskContext()
        try await context.perform {
            let tempTarget = TempTargetStored(context: context)
            tempTarget.id = id
            tempTarget.name = "Activity"
            tempTarget.date = start
            tempTarget.duration = NSDecimalNumber(decimal: duration)
            tempTarget.target = NSDecimalNumber(decimal: target)
            tempTarget.enabled = true
            if let endedAt {
                let run = TempTargetRunStored(context: context)
                run.id = UUID()
                run.name = tempTarget.name
                run.startDate = start
                run.endDate = endedAt
                run.target = tempTarget.target
                run.tempTarget = tempTarget
                tempTarget.enabled = false
            }
            try context.save()
        }
        return id
    }

    @Test("A running override is a span due to end when its duration runs out") func mapsActiveOverride() async throws {
        let start = Date().addingTimeInterval(-600)
        try await insertOverride(start: start, duration: 60)

        let span = try #require(try await uploader.pending().spans.first)

        #expect(span.category == ._override)
        #expect(span.state == "Custom")
        #expect(span.source == NocturneRecord.dataSource)
        #expect(span.startMills == milliseconds(start))
        #expect(span.endMills == milliseconds(start.addingTimeInterval(3600)))
        #expect(span.originalId == "trio-override:\(milliseconds(start))")
        #expect(span.metadata?["insulinNeedsScaleFactor"] == .double(0.8))
        #expect(span.metadata?["targetTop"] == .double(140))
        #expect(span.metadata?["reason"] == .string("Exercise"))
    }

    @Test("An indefinite override is an open span") func mapsIndefiniteOverride() async throws {
        try await insertOverride(start: Date().addingTimeInterval(-600), indefinite: true)

        let span = try #require(try await uploader.pending().spans.first)

        #expect(span.endMills == nil)
        #expect(span.metadata?["durationType"] == .string("indefinite"))
    }

    @Test("An ended override replaces its span with the time it ran") func mapsOverrideRun() async throws {
        let start = Date().addingTimeInterval(-1200)
        let end = Date().addingTimeInterval(-300)
        try await insertOverride(start: start, endedAt: end)

        let pending = try await uploader.pending()

        #expect(pending.spans.count == 1, "The disabled row is no longer pending; its run is")
        let span = try #require(pending.spans.first)
        #expect(span.originalId == "trio-override:\(milliseconds(start))")
        #expect(span.endMills == milliseconds(end))
        #expect(span.metadata?["insulinNeedsScaleFactor"] == .double(0.8))
    }

    @Test("A temp target and its run share a span") func mapsTempTarget() async throws {
        let now = Date()
        let start = now.addingTimeInterval(-1200)
        let end = now.addingTimeInterval(-600)
        try await insertTempTarget(start: start, endedAt: end)

        let span = try #require(try await uploader.pending().spans.first)

        #expect(span.category == .temporaryTarget)
        #expect(span.state == "Active")
        #expect(span.originalId == "trio-temp-target:\(milliseconds(start))")
        #expect(span.endMills == milliseconds(end))
        #expect(span.metadata?["targetTop"] == .double(150))
        #expect(span.metadata?["targetBottom"] == .double(150))
        #expect(span.metadata?["units"] == .string("mg/dl"))
        #expect(span.metadata?["duration"] == .double(10))
        #expect(span.metadata?["utcOffset"] == .int(NocturneRecord.utcOffset(at: start)))
    }

    @Test("A run ends no later than its adjustment was due to end") func runEndsByPlannedEnd() async throws {
        let now = Date()
        let start = now.addingTimeInterval(-3 * 3600)
        try await insertTempTarget(start: start, duration: 30, endedAt: now)

        let span = try #require(try await uploader.pending().spans.first)

        #expect(span.endMills == milliseconds(start.addingTimeInterval(1800)))
        #expect(span.metadata?["duration"] == .double(30))
    }

    @Test("A run that ended before its start, which was moved later, is an empty span ending at that start")
    func runEndsNoEarlierThanStart() async throws {
        let now = Date()
        try await insertTempTarget(start: now.addingTimeInterval(600), endedAt: now)

        let item = try #require(try await uploader.pending().items.first)

        #expect(item.span.endMills == item.span.startMills)
        #expect(item.role == .endedBeforeStart(at: milliseconds(now)))
    }

    @Test("A temp target without a duration, and its run, cancel") func zeroDurationTempTargetCancels() async throws {
        let now = Date()
        try await insertTempTarget(start: now.addingTimeInterval(-600), duration: 0, target: 0)
        try await insertTempTarget(start: now.addingTimeInterval(-1200), duration: 0, target: 0, endedAt: now.addingTimeInterval(-900))

        let pending = try await uploader.pending()

        #expect(pending.items.map(\.role) == [.cancels, .cancels])
        #expect(pending.items.map(\.span.startMills) == [
            milliseconds(now.addingTimeInterval(-1200)),
            milliseconds(now.addingTimeInterval(-600))
        ])
    }

    @Test("Ended adjustments go before the one running now") func endedSpansFirst() async throws {
        let now = Date()
        try await insertOverride(start: now.addingTimeInterval(-60))
        try await insertOverride(start: now.addingTimeInterval(-1200), endedAt: now.addingTimeInterval(-60))

        let spans = try await uploader.pending().spans

        #expect(spans.map(\.originalId) == [
            "trio-override:\(milliseconds(now.addingTimeInterval(-1200)))",
            "trio-override:\(milliseconds(now.addingTimeInterval(-60)))"
        ])
    }

    @Test("A preset that is not running is not pending") func presetIsNotPending() async throws {
        let context = stack.newTaskContext()
        try await context.perform {
            let preset = OverrideStored(context: context)
            preset.id = UUID().uuidString
            preset.date = Date()
            preset.isPreset = true
            preset.enabled = false
            try context.save()
        }

        #expect(try await uploader.pending().spansByRow.isEmpty)
    }

    @Test("An uploaded adjustment is no longer pending") func markedAdjustmentIsNotPending() async throws {
        try await insertOverride(start: Date().addingTimeInterval(-600))
        try await insertTempTarget(start: Date().addingTimeInterval(-1200), endedAt: Date())

        try await uploader.markUploaded(try await uploader.pending())

        #expect(try await uploader.pending().spansByRow.isEmpty)
    }

    @Test("An override edited while its upload was in flight stays pending") func editedInFlightStaysPending() async throws {
        let id = try await insertOverride(start: Date().addingTimeInterval(-600))
        let pending = try await uploader.pending()

        let context = stack.newTaskContext()
        try await context.perform {
            let request: NSFetchRequest<OverrideStored> = OverrideStored.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", id)
            let override = try #require(try context.fetch(request).first)
            override.percentage = 50
            try context.save()
        }
        try await uploader.markUploaded(pending)

        let span = try #require(try await uploader.pending().spans.first)
        #expect(span.metadata?["insulinNeedsScaleFactor"] == .double(0.5))
    }

    // MARK: - Planning

    private typealias Item = NocturneAdjustmentUploader.Item

    private func item(_ role: Item.Role, start: Int64, end: Int64?, percentage: Double? = 0.8) -> Item {
        var metadata: [String: JSONValue] = [:]
        metadata["insulinNeedsScaleFactor"] = percentage.map { .double($0) }
        return Item(
            kind: .override,
            role: role,
            span: CreateStateSpanRequest(
                category: ._override,
                state: "Custom",
                startMills: start,
                endMills: end,
                source: NocturneRecord.dataSource,
                metadata: metadata,
                originalId: NocturneAdjustmentUploader.Kind.override.originalId(startMills: start)
            )
        )
    }

    private func requests(_ items: [Item], latest: Item? = nil, now: Int64 = .max) -> (
        requests: [CreateStateSpanRequest],
        latestSpans: [NocturneAdjustmentUploader.Kind: CreateStateSpanRequest]
    ) {
        NocturneAdjustmentUploader.requests(for: items, latestSpans: latest.map { [.override: $0.span] } ?? [:], now: now)
    }

    @Test("A run that lost its preset keeps the percentage its start uploaded") func runKeepsPercentage() {
        let started = item(.started, start: 1000, end: 4_600_000)
        let run = item(.ended, start: 1000, end: 600_000, percentage: nil)

        let plan = requests([run], latest: started)

        #expect(plan.requests.count == 1)
        #expect(plan.requests[0].endMills == 600_000)
        #expect(plan.requests[0].metadata?["insulinNeedsScaleFactor"] == .double(0.8))
        #expect(plan.latestSpans[.override] == plan.requests[0])
    }

    @Test("An adjustment that replaces a running one without ending it ends that one first") func replacementEndsRunning() {
        let first = item(.started, start: 1000, end: 3_601_000)
        let copy = item(.started, start: 2000, end: 3_602_000, percentage: 0.5)

        let plan = requests([copy], latest: first)

        #expect(plan.requests.map(\.originalId) == [first.span.originalId, copy.span.originalId])
        #expect(plan.requests[0].endMills == 2000)
        #expect(plan.latestSpans[.override] == copy.span)
    }

    @Test("A latest span that had already ended is left as it is") func endedLatestIsLeft() {
        let first = item(.started, start: 1000, end: 5000)
        let next = item(.started, start: 9000, end: nil)

        #expect(requests([next], latest: first).requests == [next.span])
    }

    @Test("A later run ends the span still open before it") func laterRunEndsLatest() {
        let first = item(.started, start: 1000, end: nil)

        let plan = requests([item(.ended, start: 2000, end: 3000)], latest: first)

        #expect(plan.requests.count == 2)
        #expect(plan.requests[0].originalId == first.span.originalId)
        #expect(plan.requests[0].endMills == 2000)
        #expect(plan.latestSpans[.override]?.startMills == 2000)
    }

    @Test("A start still to come ends the latest span now") func futureStartEndsLatestNow() {
        let first = item(.started, start: 1000, end: nil)
        let moved = item(.started, start: 9000, end: 12000)

        let plan = requests([moved], latest: first, now: 4000)

        #expect(plan.requests[0].endMills == 4000)
        #expect(plan.requests[1] == moved.span)
    }

    @Test("An adjustment that started before the latest, as one fetched from Nightscout can, ends at the latest's start")
    func earlierAdjustmentEndsAtLatestStart() {
        let latest = item(.started, start: 5000, end: nil)
        let fetched = item(.started, start: 2000, end: 7000)

        let plan = requests([fetched], latest: latest)

        #expect(plan.requests.count == 1)
        #expect(plan.requests[0].originalId == fetched.span.originalId)
        #expect(plan.requests[0].endMills == 5000)
        #expect(plan.latestSpans[.override] == latest.span)
    }

    @Test("A run of an adjustment the latest replaced does not reopen over it") func earlierRunEndsAtLatestStart() {
        let latest = item(.started, start: 5000, end: nil)

        let plan = requests([item(.ended, start: 1000, end: 8000)], latest: latest)

        #expect(plan.requests.map(\.endMills) == [5000])
        #expect(plan.latestSpans[.override] == latest.span)
    }

    @Test("A run that ended before the latest started is sent as it is") func olderRunIsLeft() {
        let latest = item(.started, start: 9000, end: nil)
        let run = item(.ended, start: 1000, end: 2000)

        #expect(requests([run], latest: latest).requests == [run.span])
    }

    @Test("A cancel ends the latest span, and a later run of it ends no later than the cancel") func cancelEndsLatest() {
        let latest = item(.started, start: 1000, end: nil)

        let cancelled = requests([item(.cancels, start: 3000, end: nil)], latest: latest)

        #expect(cancelled.requests.count == 1)
        #expect(cancelled.requests[0].originalId == latest.span.originalId)
        #expect(cancelled.requests[0].endMills == 3000)

        let run = NocturneAdjustmentUploader.requests(
            for: [item(.ended, start: 1000, end: 6000)],
            latestSpans: cancelled.latestSpans,
            now: .max
        )
        #expect(run.requests.map(\.endMills) == [3000])
    }

    @Test("A start moved later and cancelled before it leaves its end, not its start, as the latest")
    func endedBeforeStartMovesLatestToItsEnd() {
        let moved = item(.started, start: 11000, end: 14000)
        let neverApplied = item(.ended, start: 11000, end: 11000)
        let run = Item(kind: .override, role: .endedBeforeStart(at: 4000), span: neverApplied.span)
        let next = item(.started, start: 4000, end: 8000)

        let plan = requests([run, next], latest: moved)

        #expect(plan.requests == [neverApplied.span, next.span], "The next start is not cut at the start that never applied")
        #expect(plan.latestSpans[.override] == next.span)
    }

    @Test("A cancel before the latest started changes nothing") func earlierCancelIsIgnored() {
        let latest = item(.started, start: 5000, end: nil)

        let plan = requests([item(.cancels, start: 3000, end: nil)], latest: latest)

        #expect(plan.requests.isEmpty)
        #expect(plan.latestSpans[.override] == latest.span)
    }

    @Test("Ending a temp target span updates its duration and drops an indefinite marker") func endingUpdatesDuration() {
        let span = CreateStateSpanRequest(
            category: .temporaryTarget,
            startMills: 0,
            endMills: 3_600_000,
            metadata: ["duration": .double(60), "durationType": .string("indefinite")],
            originalId: "trio-temp-target:0"
        )

        let ended = NocturneAdjustmentUploader.ending(span, at: 600_000)

        #expect(ended.endMills == 600_000)
        #expect(ended.metadata?["duration"] == .double(10))
        #expect(ended.metadata?["durationType"] == nil)
    }

    @Test("The latest spans are kept between runs") func latestSpansPersist() throws {
        let span = item(.started, start: 1000, end: nil).span

        uploader.saveLatestSpans([.override: span])

        #expect(uploader.latestSpans() == [.override: span])

        uploader.saveLatestSpans([:])

        #expect(uploader.latestSpans().isEmpty)
    }

    @Test("A run is marked uploaded even after its preset has run again") func runMarkedAfterPresetRunsAgain() async throws {
        let start = Date().addingTimeInterval(-1200)
        try await insertOverride(start: start, endedAt: Date().addingTimeInterval(-600))
        let pending = try await uploader.pending()

        let context = stack.newTaskContext()
        try await context.perform {
            let run = try #require(try context.fetch(OverrideRunStored.fetchRequest()).first)
            run.override = nil
            try context.save()
        }
        try await uploader.markUploaded(pending)

        #expect(try await uploader.pending().spansByRow.isEmpty)
    }
}
