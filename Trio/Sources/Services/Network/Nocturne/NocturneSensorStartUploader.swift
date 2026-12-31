import Foundation
import NocturneSDK

/// Uploads CGM sensor starts as device events.
///
/// Trio records each sensor session's start in the CGM state file, not in Core Data, so there
/// is no flag per start. The uploader remembers the syncIdentifiers of the starts it uploaded
/// instead. Starts are appended as they are seen, which is not always in the order the
/// sessions started, so a start older than one already uploaded can still be pending.
struct NocturneSensorStartUploader {
    static let uploadedKey = "NocturneSensorStartUploader.uploaded"

    /// The recorded sensor starts, as GlucoseStorage writes them to the CGM state file.
    let sensorStarts: () async -> [NightscoutTreatment]
    let defaults: UserDefaults

    /// Every start in the file, oldest first.
    func recorded() async -> [UpsertDeviceEventRequest] {
        await sensorStarts()
            .compactMap(Self.deviceEvent(from:))
            .sorted { ($0.timestamp ?? .distantPast) < ($1.timestamp ?? .distantPast) }
    }

    func pending() async -> [UpsertDeviceEventRequest] {
        Self.pending(in: await recorded(), uploaded: uploadedIdentifiers())
    }

    /// - Returns: The number of sensor starts uploaded.
    func upload(to site: NocturneSite) async throws -> Int {
        let recorded = await recorded()
        let events = Self.pending(in: recorded, uploaded: uploadedIdentifiers())
        guard !events.isEmpty else { return 0 }

        _ = try await DeviceEventAPI.deviceEventCreateBulk(
            upsertDeviceEventRequest: events,
            apiConfiguration: site.apiConfiguration
        )
        markUploaded(events, recorded: recorded)
        return events.count
    }

    /// Remembers `events` as uploaded. Starts no longer in the file, which keeps only recent
    /// ones, are forgotten, so the list stays as short as the file.
    func markUploaded(_ events: [UpsertDeviceEventRequest], recorded: [UpsertDeviceEventRequest]) {
        let inFile = Set(recorded.compactMap(\.syncIdentifier))
        let uploaded = uploadedIdentifiers().union(events.compactMap(\.syncIdentifier)).intersection(inFile)
        defaults.set(uploaded.sorted(), forKey: Self.uploadedKey)
    }

    func uploadedIdentifiers() -> Set<String> {
        Set(defaults.stringArray(forKey: Self.uploadedKey) ?? [])
    }

    private static func pending(in recorded: [UpsertDeviceEventRequest], uploaded: Set<String>) -> [UpsertDeviceEventRequest] {
        recorded.filter { event in event.syncIdentifier.map { !uploaded.contains($0) } ?? false }
    }

    static func deviceEvent(from sensorStart: NightscoutTreatment) -> UpsertDeviceEventRequest? {
        guard let date = sensorStart.createdAt else { return nil }
        let notes = sensorStart.notes.flatMap { $0.isEmpty ? nil : NocturneNote.limitedText($0) }
        return UpsertDeviceEventRequest(
            timestamp: date,
            utcOffset: NocturneRecord.utcOffset(at: date),
            app: NocturneRecord.app,
            dataSource: NocturneRecord.dataSource,
            eventType: .sensorStart,
            notes: notes,
            // A start has no identifier of its own; its time identifies it.
            syncIdentifier: "cgm-sensor-start:\(Int64((date.timeIntervalSince1970 * 1000).rounded()))"
        )
    }
}
