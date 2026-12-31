import CoreData
import Foundation
import NocturneSDK

/// The Nocturne record for a stored pump event.
///
/// Equatable, so that storage can tell when a pump's revision of a row changes what Nocturne
/// holds, and a run can tell whether a row changed while its upload was in flight.
enum NocturnePumpRecord: Hashable {
    case bolus(CreateBolusRequest)
    case tempBasal(CreateTempBasalRequest)
    case deviceEvent(UpsertDeviceEventRequest)
    case note(UpsertNoteRequest)
}

extension PumpEventStored {
    /// The record this row uploads as, or nil for rows Nocturne has no record for.
    var nocturneRecord: NocturnePumpRecord? {
        guard let id, let timestamp, let type = type.flatMap(EventType.init(rawValue:)) else { return nil }
        let utcOffset = NocturneRecord.utcOffset(at: timestamp)

        func deviceEvent(_ eventType: DeviceEventType) -> NocturnePumpRecord {
            .deviceEvent(UpsertDeviceEventRequest(
                timestamp: timestamp,
                utcOffset: utcOffset,
                app: NocturneRecord.app,
                dataSource: NocturneRecord.dataSource,
                eventType: eventType,
                syncIdentifier: id
            ))
        }

        switch type {
        case .bolus:
            guard let bolus, let amount = bolus.amount else { return nil }
            return .bolus(CreateBolusRequest(
                timestamp: timestamp,
                utcOffset: utcOffset,
                // Nocturne has no flag for insulin given outside the pump, as Nightscout's External
                // Insulin event type is; it attributes a bolus to the pump unless told it came from
                // no registered device.
                patientDeviceId: bolus.isExternal ? NocturneRecord.noRegisteredDevice : nil,
                app: NocturneRecord.app,
                dataSource: NocturneRecord.dataSource,
                insulin: NocturneRecord.double(amount),
                programmed: bolus.programmedAmount.map(NocturneRecord.double),
                bolusType: .normal,
                // Nocturne records a bolus as manual unless told otherwise.
                kind: bolus.isSMB ? .algorithm : .manual,
                automatic: bolus.isSMB,
                syncIdentifier: id
            ))

        case .tempBasal:
            guard let tempBasal, !tempBasal.isScheduledBasal, let rate = tempBasal.rate else { return nil }
            return .tempBasal(CreateTempBasalRequest(
                timestamp: timestamp,
                utcOffset: utcOffset,
                app: NocturneRecord.app,
                dataSource: NocturneRecord.dataSource,
                syncIdentifier: id,
                rate: NocturneRecord.double(rate),
                durationMinutes: Double(tempBasal.duration),
                // Set by the algorithm when the pump says so. Otherwise no origin: Nocturne takes a temp
                // basal from Trio as the algorithm's until the loop's snapshots confirm or overturn it,
                // which a stated origin would stop. Not automatic is no statement it was manual:
                // MinimedKit reports every temp basal it reads from pump history that way until it
                // matches one Trio set.
                origin: tempBasal.automatic?.boolValue == true ? .algorithm : nil
            ))

        case .pumpSuspend: return deviceEvent(.pumpSuspend)
        case .pumpResume: return deviceEvent(.pumpResume)
        // A pump rewinds to take a new reservoir; Nightscout records it as an insulin change too.
        case .rewind: return deviceEvent(.insulinChange)
        case .prime: return deviceEvent(.priming)
        case .siteChange: return deviceEvent(.siteChange)

        case .pumpAlarm:
            return .note(UpsertNoteRequest(
                timestamp: timestamp,
                utcOffset: utcOffset,
                app: NocturneRecord.app,
                dataSource: NocturneRecord.dataSource,
                text: note.map { "Pump alarm: \($0)" } ?? "Pump alarm",
                isAnnouncement: true,
                syncIdentifier: id
            ))

        default:
            return nil
        }
    }
}

/// Uploads boluses, temp basals, pump device events and pump alarms.
struct NocturnePumpHistoryUploader {
    let makeContext: () -> NSManagedObjectContext

    struct Pending {
        var boluses: [CreateBolusRequest] = []
        var tempBasals: [CreateTempBasalRequest] = []
        var invalidTempBasalCount = 0
        var deviceEvents: [UpsertDeviceEventRequest] = []
        var notes: [UpsertNoteRequest] = []
        /// Rows to mark uploaded, including events with no Nocturne record. Invalid temp
        /// basals stay out of this list so a corrected value can upload later.
        var objectIDs: [NSManagedObjectID] = []
        /// The record read for each pending row that has one.
        var records: [NSManagedObjectID: NocturnePumpRecord] = [:]

        var count: Int { boluses.count + tempBasals.count + deviceEvents.count + notes.count }
    }

    func pending() async throws -> Pending {
        let context = makeContext()
        context.name = "NocturnePumpHistoryUploader.pending"
        return try await context.perform {
            let request: NSFetchRequest<PumpEventStored> = PumpEventStored.fetchRequest()
            request.predicate = NSPredicate.pumpEventsNotYetUploadedToNocturne
            request.sortDescriptors = [NSSortDescriptor(keyPath: \PumpEventStored.timestamp, ascending: true)]
            request.relationshipKeyPathsForPrefetching = ["bolus", "tempBasal"]

            var pending = Pending()
            for row in try context.fetch(request) {
                let record = row.nocturneRecord
                switch record {
                case let .bolus(bolus): pending.boluses.append(bolus)
                case let .tempBasal(tempBasal):
                    // Nocturne rejects the whole batch for a negative rate or duration.
                    guard (tempBasal.rate ?? 0) >= 0, (tempBasal.durationMinutes ?? 0) >= 0 else {
                        pending.invalidTempBasalCount += 1
                        continue
                    }
                    pending.tempBasals.append(tempBasal)
                case let .deviceEvent(deviceEvent): pending.deviceEvents.append(deviceEvent)
                case let .note(note): pending.notes.append(note)
                case nil: break
                }
                pending.objectIDs.append(row.objectID)
                pending.records[row.objectID] = record
            }
            return pending
        }
    }

    /// - Returns: The number of records uploaded.
    func upload(to site: NocturneSite) async throws -> Int {
        let pending = try await pending()
        if pending.invalidTempBasalCount > 0 {
            debug(.nocturne, "Skipped \(pending.invalidTempBasalCount) temp basals with a negative rate or duration")
        }
        guard !pending.objectIDs.isEmpty else { return 0 }

        let configuration = site.apiConfiguration
        for chunk in pending.boluses.chunks(ofCount: NocturneRecord.bulkLimit) {
            _ = try await BolusAPI.bolusCreateBulk(createBolusRequest: chunk, apiConfiguration: configuration)
        }
        for chunk in pending.tempBasals.chunks(ofCount: NocturneRecord.bulkLimit) {
            _ = try await TempBasalAPI.tempBasalCreateBulk(createTempBasalRequest: chunk, apiConfiguration: configuration)
        }
        for chunk in pending.deviceEvents.chunks(ofCount: NocturneRecord.bulkLimit) {
            _ = try await DeviceEventAPI.deviceEventCreateBulk(upsertDeviceEventRequest: chunk, apiConfiguration: configuration)
        }
        for chunk in pending.notes.chunks(ofCount: NocturneRecord.bulkLimit) {
            _ = try await NoteAPI.noteCreateBulk(upsertNoteRequest: chunk, apiConfiguration: configuration)
        }

        try await markUploaded(pending)
        return pending.count
    }

    /// Marks the pending rows uploaded, except any a pump revised while their upload was in
    /// flight; those keep their flag and go up again with their new values.
    func markUploaded(_ pending: Pending) async throws {
        let records = pending.records
        try await NocturneUploadMarker.markUploaded(
            PumpEventStored.self,
            pending.objectIDs,
            in: makeContext(),
            isStillCurrent: { row in records[row.objectID] == row.nocturneRecord }
        )
    }

    /// Deletes the bolus uploaded for the pump event with this identifier. A record Nocturne
    /// does not hold counts as deleted.
    static func deleteBolus(withSyncIdentifier id: String, from site: NocturneSite) async throws {
        try await NocturneDeletion.ignoringNotFound {
            try await BolusAPI.bolusDeleteBySyncIdentifier(
                dataSource: NocturneRecord.dataSource,
                syncIdentifier: id,
                apiConfiguration: site.apiConfiguration
            )
        }
    }

    /// Deletes the record uploaded for a pump event the pump withdrew, if Nocturne holds one.
    static func delete(_ event: WithdrawnPumpEvent, from site: NocturneSite) async throws {
        let configuration = site.apiConfiguration
        let dataSource = NocturneRecord.dataSource
        switch event.type {
        case .bolus:
            try await deleteBolus(withSyncIdentifier: event.id, from: site)
        case .tempBasal:
            try await deleteTempBasal(withSyncIdentifier: event.id, at: event.timestamp, from: site)
        case .pumpSuspend,
             .pumpResume,
             .rewind,
             .prime,
             .siteChange:
            try await NocturneDeletion.ignoringNotFound {
                try await DeviceEventAPI.deviceEventDeleteBySyncIdentifier(
                    dataSource: dataSource,
                    syncIdentifier: event.id,
                    apiConfiguration: configuration
                )
            }
        case .pumpAlarm:
            try await NocturneDeletion.ignoringNotFound {
                try await NoteAPI.noteDeleteBySyncIdentifier(
                    dataSource: dataSource,
                    syncIdentifier: event.id,
                    apiConfiguration: configuration
                )
            }
        default:
            break
        }
    }

    /// Nocturne deletes temp basals only by its own id.
    private static func deleteTempBasal(
        withSyncIdentifier id: String,
        at timestamp: Date?,
        from site: NocturneSite
    ) async throws {
        guard let timestamp else { return }
        let configuration = site.apiConfiguration
        try await NocturneDeletion.delete(
            syncIdentifier: id,
            near: timestamp,
            list: { from, to in
                try await TempBasalAPI.tempBasalGetAll(
                    from: from,
                    to: to,
                    limit: 100,
                    source: NocturneRecord.dataSource,
                    apiConfiguration: configuration
                ).data ?? []
            },
            delete: { recordID in try await TempBasalAPI.tempBasalDelete(id: recordID, apiConfiguration: configuration) }
        )
    }
}
