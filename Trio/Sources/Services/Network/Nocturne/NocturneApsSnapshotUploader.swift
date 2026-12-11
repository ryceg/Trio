import CoreData
import Foundation
import NocturneSDK

/// Uploads each loop's determination as an APS snapshot.
///
/// A determination is first stored as a suggestion, then updated once the loop reports
/// whether it was enacted, which makes it pending again. Nocturne updates the snapshot it
/// holds under the same syncIdentifier, so the enacted outcome replaces the suggestion.
struct NocturneApsSnapshotUploader {
    let makeContext: () -> NSManagedObjectContext
    let determinationStorage: DeterminationStorage

    /// Snapshots per bulk request. Each carries the determination's JSON with its forecasts,
    /// so this is well below `NocturneRecord.bulkLimit`.
    static let bulkLimit = 50

    /// What a run uploaded for a row, to tell whether the loop updated it in the meantime.
    struct Revision: Equatable {
        let enacted: Bool
        let timestamp: Date?
    }

    /// A row's values as stored. A value the algorithm did not give stays missing here, where
    /// the determination the storage reads for Nightscout has 0 for it: a cycle that left the
    /// temp basal running has no rate, which is not a zero temp.
    struct LoopValues: Equatable {
        let id: UUID?
        let deliverAt: Date?
        let enacted: Bool
        let bg: Decimal?
        let eventualBg: Decimal?
        let targetBg: Decimal?
        let iob: Decimal?
        let cob: Decimal
        let insulinReq: Decimal?
        let sensitivityRatio: Decimal?
        let rate: Decimal?
        let duration: Decimal?
        let smbToDeliver: Decimal?
        /// The mode the determination was made in, or nil for one made before Trio recorded it.
        let dosingMode: DosingMode?

        init(_ row: OrefDetermination) {
            id = row.id
            deliverAt = row.deliverAt
            enacted = row.enacted
            bg = row.glucose as Decimal?
            eventualBg = row.eventualBG as Decimal?
            targetBg = row.currentTarget as Decimal?
            iob = row.iob as Decimal?
            cob = Decimal(row.cob)
            insulinReq = row.insulinReq as Decimal?
            sensitivityRatio = row.sensitivityRatio as Decimal?
            rate = row.rate as Decimal?
            duration = row.duration as Decimal?
            smbToDeliver = row.smbToDeliver as Decimal?
            dosingMode = row.dosingMode.flatMap(DosingMode.init(rawValue:))
        }
    }

    struct Pending {
        var snapshots: [UpsertApsSnapshotRequest] = []
        /// Every pending row that was read, including any that cannot be uploaded, which is
        /// marked uploaded with the rest so it is not read again.
        var revisions: [NSManagedObjectID: Revision] = [:]
    }

    func pending() async throws -> Pending {
        let context = makeContext()
        context.name = "NocturneApsSnapshotUploader.pending"
        let rows: [(objectID: NSManagedObjectID, revision: Revision, values: LoopValues)] = try await context.perform {
            let request: NSFetchRequest<OrefDetermination> = OrefDetermination.fetchRequest()
            request.predicate = NSPredicate.determinationsNotYetUploadedToNocturne
            request.sortDescriptors = [NSSortDescriptor(keyPath: \OrefDetermination.deliverAt, ascending: true)]
            return try context.fetch(request).map { row in
                (row.objectID, Revision(enacted: row.enacted, timestamp: row.timestamp), LoopValues(row))
            }
        }

        let version = Bundle.main.releaseVersionNumber
        var pending = Pending()
        for row in rows {
            // The determination's JSON and forecasts, as the Nightscout device status upload reads
            // them. A row that could not be read stays pending for the next run.
            guard let determination = await determinationStorage.getOrefDeterminationNotYetUploadedToNightscout([row.objectID])
            else { continue }
            pending.revisions[row.objectID] = row.revision
            if let snapshot = Self.apsSnapshot(
                from: row.values,
                json: determination.rawJSON,
                predictions: determination.predictions,
                version: version
            ) {
                pending.snapshots.append(snapshot)
            }
        }
        return pending
    }

    /// - Returns: The snapshots uploaded, oldest first.
    func upload(to site: NocturneSite) async throws -> [UpsertApsSnapshotRequest] {
        let pending = try await pending()
        guard !pending.revisions.isEmpty else { return [] }

        for chunk in pending.snapshots.chunks(ofCount: Self.bulkLimit) {
            _ = try await ApsSnapshotAPI.apsSnapshotCreateApsSnapshots(
                upsertApsSnapshotRequest: chunk,
                apiConfiguration: site.apiConfiguration
            )
        }

        try await markUploaded(pending)
        return pending.snapshots
    }

    /// Marks the pending rows uploaded, except any the loop updated while their upload was in
    /// flight; those go up again with the outcome.
    func markUploaded(_ pending: Pending) async throws {
        let revisions = pending.revisions
        try await NocturneUploadMarker.markUploaded(
            OrefDetermination.self,
            Array(revisions.keys),
            in: makeContext(),
            isStillCurrent: { row in revisions[row.objectID] == Revision(enacted: row.enacted, timestamp: row.timestamp) }
        )
    }

    /// Values are in mg/dL, as the algorithm computes them; Nocturne converts for display.
    static func apsSnapshot(
        from values: LoopValues,
        json: String,
        predictions: Predictions?,
        version: String?
    ) -> UpsertApsSnapshotRequest? {
        guard let id = values.id?.uuidString, let deliverAt = values.deliverAt else { return nil }
        let enacted = values.enacted
        // A rate only when the loop set a temp basal; a cycle that left the running one has none.
        let enactedTemp = enacted ? values.rate : nil
        let curves = [predictions?.iob, predictions?.zt, predictions?.cob, predictions?.uam]
        let hasCurves = curves.contains { !($0 ?? []).isEmpty }
        return UpsertApsSnapshotRequest(
            timestamp: deliverAt,
            utcOffset: NocturneRecord.utcOffset(at: deliverAt),
            app: NocturneRecord.app,
            dataSource: NocturneRecord.dataSource,
            syncIdentifier: id,
            // Shared with the other snapshots of the same loop cycle.
            correlationId: id,
            aidAlgorithm: .trio,
            aidVersion: version,
            iob: double(values.iob),
            cob: double(values.cob),
            currentBg: double(values.bg),
            eventualBg: double(values.eventualBg),
            targetBg: double(values.targetBg),
            recommendedBolus: double(values.insulinReq),
            sensitivityRatio: double(values.sensitivityRatio),
            enacted: enacted,
            closedLoop: values.dosingMode.map(closedLoop),
            enactedRate: double(enactedTemp),
            enactedDuration: enactedTemp == nil ? nil : values.duration.map { NSDecimalNumber(decimal: $0).intValue },
            enactedBolusVolume: enacted ? double(values.smbToDeliver) : nil,
            suggestedJson: json,
            enactedJson: enacted ? json : nil,
            predictedDefaultJson: jsonArray(predictions?.iob),
            predictedIobJson: jsonArray(predictions?.iob),
            predictedZtJson: jsonArray(predictions?.zt),
            predictedCobJson: jsonArray(predictions?.cob),
            predictedUamJson: jsonArray(predictions?.uam),
            predictedStartTimestamp: hasCurves ? deliverAt : nil
        )
    }

    /// Whether the loop was closed in `mode`: whether Trio may change basal as its forecast calls
    /// for. Low glucose suspend may only lower it, but the loop runs the pump, as Nocturne counts
    /// AAPS's low glucose suspend closed. Basal testing only suspends for a low, so Nocturne counts
    /// it open, as it reads the dosing mode Trio reports to Nightscout.
    static func closedLoop(_ mode: DosingMode) -> Bool {
        switch mode {
        case .closed,
             .lowGlucoseSuspend:
            return true
        case .basalTesting,
             .open:
            return false
        }
    }

    private static func double(_ value: Decimal?) -> Double? {
        value.map(NocturneRecord.double)
    }

    private static func jsonArray(_ values: [Int]?) -> String? {
        values.map { "[" + $0.map(String.init).joined(separator: ",") + "]" }
    }
}
