import CoreData
import Foundation
import NocturneSDK

/// Uploads overrides and temp targets as Nocturne state spans.
///
/// An adjustment goes up when it starts, as a span ending when it is due to end, or open if
/// it runs indefinitely. When it ends, Trio stores a run with the time it actually ran, which
/// goes up as the same span with its real end.
///
/// Nocturne keys a span on `originalId` alone. A run takes its start from the row that started
/// it, so the category and the start time identify an activation; the preset does not, as a run
/// loses its link to the preset once the preset runs again.
///
/// Trio applies the override and the temp target that started last, but more than one of a
/// kind can be enabled at once: editing a running override runs a copy of it, editing a temp
/// target's start time moves its start, and a temp target fetched from Nightscout is enabled
/// without ending the one running. So that Nocturne never holds two of a kind at once, the
/// uploader keeps the latest-starting span it sent of each kind. A span that starts after it
/// ends it; a span that starts before it ends no later than its start.
struct NocturneAdjustmentUploader {
    let makeContext: () -> NSManagedObjectContext
    let defaults: UserDefaults

    /// The kind of adjustment a span records; one of each applies at a time.
    enum Kind: String, CaseIterable {
        case override
        case tempTarget = "temp-target"

        var category: StateSpanCategory {
            switch self {
            case .override: return ._override
            case .tempTarget: return .temporaryTarget
            }
        }

        /// The state Nocturne gives the spans of this category that it writes itself.
        var state: String {
            switch self {
            case .override: return "Custom"
            case .tempTarget: return "Active"
            }
        }

        /// Nocturne matches spans on `originalId` across every writer, hence the prefix.
        func originalId(startMills: Int64) -> String {
            "trio-\(rawValue):\(startMills)"
        }

        var latestSpanKey: String {
            "NocturneAdjustmentUploader.latestSpan.\(rawValue)"
        }
    }

    struct Item: Equatable {
        enum Role: Equatable {
            /// Running now; the span ends when the adjustment is due to end.
            case started
            /// A run, which records an adjustment that ended; the span ends when it ended.
            case ended
            /// A run that ended before its start, which was moved later: the adjustment never
            /// applied. Its span is empty, and its end, in milliseconds, cancels whatever
            /// applied before it.
            case endedBeforeStart(at: Int64)
            /// A temp target without a duration, or its run, which Nightscout stores to cancel
            /// the one running. Only the span's start is used.
            case cancels
        }

        let kind: Kind
        let role: Role
        let span: CreateStateSpanRequest
    }

    struct Pending {
        /// In the order to send them: ended runs first, then whatever runs now, so an
        /// adjustment ending and the next starting arrive in the order they happened.
        var items: [Item] = []
        /// The span read for each pending row; nil for rows that cannot be uploaded, which
        /// are marked uploaded with the rest so they are not read again.
        var spansByRow: [NSManagedObjectID: CreateStateSpanRequest?] = [:]

        var spans: [CreateStateSpanRequest] { items.map(\.span) }
    }

    func pending() async throws -> Pending {
        let context = makeContext()
        context.name = "NocturneAdjustmentUploader.pending"
        return try await context.perform {
            func fetch(_ entity: NSManagedObject.Type, _ predicate: NSPredicate, sortKey: String) throws -> [NSManagedObject] {
                let request = NSFetchRequest<NSManagedObject>(entityName: String(describing: entity))
                request.predicate = predicate
                request.sortDescriptors = [NSSortDescriptor(key: sortKey, ascending: true)]
                return try context.fetch(request)
            }

            let runs =
                try fetch(OverrideRunStored.self, .adjustmentRunsNotYetUploadedToNocturne, sortKey: #keyPath(OverrideRunStored.startDate))
                    + fetch(TempTargetRunStored.self, .adjustmentRunsNotYetUploadedToNocturne, sortKey: #keyPath(TempTargetRunStored.startDate))
            let running =
                try fetch(OverrideStored.self, .activeAdjustmentNotYetUploadedToNocturne, sortKey: #keyPath(OverrideStored.date))
                    + fetch(TempTargetStored.self, .activeAdjustmentNotYetUploadedToNocturne, sortKey: #keyPath(TempTargetStored.date))

            var pending = Pending()
            for row in runs + running {
                let item = Self.item(for: row)
                pending.spansByRow[row.objectID] = .some(item?.span)
                if let item {
                    pending.items.append(item)
                }
            }
            return pending
        }
    }

    /// - Returns: The number of spans uploaded.
    func upload(to site: NocturneSite) async throws -> Int {
        let pending = try await pending()
        guard !pending.spansByRow.isEmpty else { return 0 }

        let plan = Self.requests(for: pending.items, latestSpans: latestSpans(), now: Self.milliseconds(Date()))
        // Nocturne takes state spans one at a time.
        for span in plan.requests {
            _ = try await StateSpansAPI.stateSpansCreateStateSpan(
                createStateSpanRequest: span,
                apiConfiguration: site.apiConfiguration
            )
        }

        // Saved only once every span is sent; a run that fails part way plans the same again.
        saveLatestSpans(plan.latestSpans)
        try await markUploaded(pending)
        return plan.requests.count
    }

    /// Marks the pending rows uploaded, except any adjustment edited while its upload was in
    /// flight. Runs are never edited once stored, so they are marked as they are: comparing
    /// their spans again would see a run whose preset has run since as changed.
    func markUploaded(_ pending: Pending) async throws {
        let spansByRow = pending.spansByRow
        let objectIDs = Array(spansByRow.keys)
        let context = makeContext()
        try await NocturneUploadMarker.markUploaded(OverrideRunStored.self, objectIDs, in: context)
        try await NocturneUploadMarker.markUploaded(TempTargetRunStored.self, objectIDs, in: context)
        try await NocturneUploadMarker.markUploaded(OverrideStored.self, objectIDs, in: context) { row in
            spansByRow[row.objectID] == .some(NocturneAdjustmentUploader.item(for: row)?.span)
        }
        try await NocturneUploadMarker.markUploaded(TempTargetStored.self, objectIDs, in: context) { row in
            spansByRow[row.objectID] == .some(NocturneAdjustmentUploader.item(for: row)?.span)
        }
    }

    // MARK: - Latest spans

    /// The latest-starting span sent of each kind, whether it has ended or not, or the empty
    /// span of a cancel that came after it.
    func latestSpans() -> [Kind: CreateStateSpanRequest] {
        var spans: [Kind: CreateStateSpanRequest] = [:]
        for kind in Kind.allCases {
            if let data = defaults.data(forKey: kind.latestSpanKey),
               let span = try? JSONDecoder().decode(CreateStateSpanRequest.self, from: data)
            {
                spans[kind] = span
            }
        }
        return spans
    }

    func saveLatestSpans(_ spans: [Kind: CreateStateSpanRequest]) {
        for kind in Kind.allCases {
            if let span = spans[kind], let data = try? JSONEncoder().encode(span) {
                defaults.set(data, forKey: kind.latestSpanKey)
            } else {
                defaults.removeObject(forKey: kind.latestSpanKey)
            }
        }
    }

    /// Metadata a run takes from the span its start uploaded when the run has none of its own:
    /// a run reads its percentage through its preset, which it loses once the preset runs again.
    private static let carriedOverKeys = ["insulinNeedsScaleFactor"]

    /// The requests that send `items`, given the latest-starting span sent of each kind, and
    /// those spans afterwards. `now` ends the latest span when an item starts in the future,
    /// as a temp target whose start was moved later does.
    static func requests(
        for items: [Item],
        latestSpans: [Kind: CreateStateSpanRequest],
        now: Int64
    ) -> (requests: [CreateStateSpanRequest], latestSpans: [Kind: CreateStateSpanRequest]) {
        var latest = latestSpans
        var requests: [CreateStateSpanRequest] = []
        for item in items {
            var span = item.span
            let start = span.startMills ?? 0
            var current = latest[item.kind]

            let cancelsAt: Int64?
            switch item.role {
            case .cancels:
                cancelsAt = start
            case let .endedBeforeStart(end):
                requests.append(span)
                // Its span, already sent at the later start, never applied.
                if current?.originalId == span.originalId { current = nil }
                cancelsAt = end
            case .ended,
                 .started:
                cancelsAt = nil
            }
            if let cancelsAt {
                // Nothing of this kind applies from then on. That is kept as the latest, as an
                // empty span that is never sent, so a run of the adjustment it cancelled ends no
                // later than it.
                if let current, (current.startMills ?? 0) >= cancelsAt { continue }
                if let current, endsAfter(current, cancelsAt) {
                    requests.append(ending(current, at: cancelsAt))
                }
                latest[item.kind] = emptySpan(item.kind, at: cancelsAt)
                continue
            }
            let currentStart = current?.startMills ?? 0

            if let current, current.originalId == span.originalId {
                // The same activation: a run with the time it ran, or a running adjustment edited.
                if item.role == .ended {
                    for key in carriedOverKeys where span.metadata?[key] == nil {
                        span.metadata?[key] = current.metadata?[key]
                    }
                }
                latest[item.kind] = span
            } else if let current, currentStart > start {
                // An adjustment that started before the latest: the latest applied from its start.
                if endsAfter(span, currentStart) {
                    span = ending(span, at: currentStart)
                }
            } else {
                // A later adjustment: the latest applied until it started, or until now if it
                // starts in the future.
                if let current {
                    let end = max(min(start, now), currentStart)
                    if endsAfter(current, end) {
                        requests.append(ending(current, at: end))
                    }
                }
                latest[item.kind] = span
            }
            requests.append(span)
        }
        return (requests, latest)
    }

    /// An empty span of `kind` at `time`, which stands for a cancel in the latest spans.
    static func emptySpan(_ kind: Kind, at time: Int64) -> CreateStateSpanRequest {
        CreateStateSpanRequest(
            category: kind.category,
            state: kind.state,
            startMills: time,
            endMills: time,
            source: NocturneRecord.dataSource,
            originalId: kind.originalId(startMills: time)
        )
    }

    /// Whether `span` is open or ends after `time`.
    private static func endsAfter(_ span: CreateStateSpanRequest, _ time: Int64) -> Bool {
        span.endMills.map { $0 > time } ?? true
    }

    /// `span` ending at `end`.
    static func ending(_ span: CreateStateSpanRequest, at end: Int64) -> CreateStateSpanRequest {
        var span = span
        span.endMills = end
        span.metadata?["durationType"] = nil
        if span.metadata?["duration"] != nil, let start = span.startMills {
            span.metadata?["duration"] = .double(Double(end - start) / 60000)
        }
        return span
    }

    // MARK: - Spans

    static func item(for row: NSManagedObject) -> Item? {
        switch row {
        case let run as OverrideRunStored:
            guard let start = run.startDate, let end = run.endDate else { return nil }
            let planned = run.override.flatMap { plannedEnd(start: start, duration: $0.duration, indefinite: $0.indefinite) }
            let span = overrideSpan(
                start: start,
                end: runEnd(start: start, end: end, planned: planned),
                name: run.name,
                target: run.target,
                percentage: run.override?.percentage,
                indefinite: false
            )
            return Item(kind: .override, role: runRole(start: start, end: end), span: span)

        case let override as OverrideStored:
            guard let start = override.date else { return nil }
            let span = overrideSpan(
                start: start,
                end: plannedEnd(start: start, duration: override.duration, indefinite: override.indefinite),
                name: override.name,
                target: override.target,
                percentage: override.percentage,
                indefinite: override.indefinite
            )
            return Item(kind: .override, role: .started, span: span)

        case let run as TempTargetRunStored:
            guard let start = run.startDate, let end = run.endDate else { return nil }
            // The run that disabling a cancel records: the cancel applied from its start.
            if let row = run.tempTarget, !hasDuration(row) {
                return Item(kind: .tempTarget, role: .cancels, span: tempTargetSpan(start: start, end: nil, name: nil, target: nil))
            }
            let planned = run.tempTarget.flatMap { plannedEnd(start: start, duration: $0.duration, indefinite: false) }
            let span = tempTargetSpan(
                start: start,
                end: runEnd(start: start, end: end, planned: planned),
                name: run.name,
                target: run.target
            )
            return Item(kind: .tempTarget, role: runRole(start: start, end: end), span: span)

        case let tempTarget as TempTargetStored:
            guard let start = tempTarget.date else { return nil }
            let span = tempTargetSpan(
                start: start,
                end: plannedEnd(start: start, duration: tempTarget.duration, indefinite: false),
                name: tempTarget.name,
                target: tempTarget.target
            )
            return Item(kind: .tempTarget, role: hasDuration(tempTarget) ? .started : .cancels, span: span)

        default:
            return nil
        }
    }

    /// Durations are in minutes; an override without one runs until it is cancelled.
    private static func plannedEnd(start: Date, duration: NSDecimalNumber?, indefinite: Bool) -> Date? {
        guard !indefinite, let minutes = duration?.doubleValue, minutes > 0 else { return nil }
        return start.addingTimeInterval(minutes * 60)
    }

    /// A temp target with no duration cancels the one running.
    private static func hasDuration(_ tempTarget: TempTargetStored) -> Bool {
        (tempTarget.duration?.doubleValue ?? 0) > 0
    }

    private static func runRole(start: Date, end: Date) -> Item.Role {
        end < start ? .endedBeforeStart(at: milliseconds(end)) : .ended
    }

    /// When a run ended, as far as anything applied. An adjustment stops at its planned end even
    /// while its row stays enabled; AdjustmentManager ends a run there, but some views end it
    /// when the next adjustment starts, however long after. A temp target whose start was moved
    /// later and that was cancelled before that start leaves an empty span.
    private static func runEnd(start: Date, end: Date, planned: Date?) -> Date {
        max(start, min(end, planned ?? end))
    }

    private static func overrideSpan(
        start: Date,
        end: Date?,
        name: String?,
        target: NSDecimalNumber?,
        percentage: Double?,
        indefinite: Bool
    ) -> CreateStateSpanRequest {
        var metadata = commonMetadata(start: start)
        if let name {
            metadata["reason"] = .string(name)
            metadata["reasonDisplay"] = .string(name)
        }
        if let target = target.map(NocturneRecord.double), target > 0 {
            metadata["targetTop"] = .double(target)
            metadata["targetBottom"] = .double(target)
        }
        if let percentage {
            metadata["insulinNeedsScaleFactor"] = .double(percentage / 100)
        }
        if indefinite {
            metadata["durationType"] = .string("indefinite")
        }
        return span(.override, start: start, end: end, metadata: metadata)
    }

    private static func tempTargetSpan(start: Date, end: Date?, name: String?, target: NSDecimalNumber?) -> CreateStateSpanRequest {
        var metadata = commonMetadata(start: start)
        if let name {
            metadata["reason"] = .string(name)
        }
        if let target = target.map(NocturneRecord.double), target > 0 {
            metadata["targetTop"] = .double(target)
            metadata["targetBottom"] = .double(target)
            metadata["units"] = .string("mg/dl")
        }
        if let end {
            metadata["duration"] = .double(Double(milliseconds(end) - milliseconds(start)) / 60000)
        }
        return span(.tempTarget, start: start, end: end, metadata: metadata)
    }

    private static func commonMetadata(start: Date) -> [String: JSONValue] {
        [
            "app": .string(NocturneRecord.app),
            "utcOffset": .int(NocturneRecord.utcOffset(at: start))
        ]
    }

    private static func span(_ kind: Kind, start: Date, end: Date?, metadata: [String: JSONValue]) -> CreateStateSpanRequest {
        let startMills = milliseconds(start)
        let originalId = kind.originalId(startMills: startMills)
        var metadata = metadata
        metadata["syncIdentifier"] = .string(originalId)
        return CreateStateSpanRequest(
            category: kind.category,
            state: kind.state,
            startMills: startMills,
            endMills: end.map(milliseconds),
            source: NocturneRecord.dataSource,
            metadata: metadata,
            originalId: originalId
        )
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}
