import Combine
import CoreData
import Foundation
import Swinject
import UIKit

protocol NocturneManager: AnyObject {
    /// Requests uploads of everything pending in `pipelines`. Safe to call from anywhere;
    /// bursts of requests coalesce.
    func requestUpload(_ pipelines: [NocturneUploadPipeline])

    /// Deletes the carb intake and note uploaded for the meal row with this identifier, in the
    /// background: returns at once, so no local change waits on Nocturne. The delete runs
    /// after any carbs upload in flight, so that upload cannot restore the records afterwards.
    /// Failures are logged, not retried.
    func deleteCarbs(withSyncIdentifier id: UUID)

    /// Deletes the bolus uploaded for the pump event row with this identifier, in the
    /// background, after any pump history upload in flight. Failures are logged, not retried.
    func deleteBolus(withSyncIdentifier id: String)

    /// Deletes the records uploaded for pump events the pump withdrew, in the background, after
    /// any pump history upload in flight. Failures are logged, not retried.
    func deleteWithdrawnPumpEvents(_ events: [WithdrawnPumpEvent])

    /// Deletes the record uploaded for the glucose reading with this identifier, in the
    /// background, after any glucose upload in flight. Failures are logged, not retried.
    func deleteGlucose(withSyncIdentifier id: UUID, at date: Date, isManual: Bool)

    /// Records for upload a CGM state without usable glucose, once per state; see
    /// `NocturneCGMSensorStateUploader`. Call on every reading. A state is recorded only while
    /// a site is connected.
    func reportCGMSensorObservation(_ observation: CGMSensorObservation)

    /// Lets the first state of a new sensor session be recorded, even one the last ended in.
    func startCGMSensorSession(startedAt: Date)

    /// Uploads `text` as a note at `date`, in the background, as Trio uploads a Nightscout note:
    /// once, with a failure logged, not retried. Nothing is uploaded while no site is connected.
    func uploadNote(_ text: String, at date: Date)
}

extension Foundation.Notification.Name {
    /// Posted after the user connects to or disconnects from a Nocturne site.
    static let nocturneSiteDidChange = Notification.Name("nocturneSiteDidChange")
}

/// Uploads Trio's records to the Nocturne site the user connected, alongside any Nightscout
/// upload and independently of it.
///
/// Each stored row tracks its own `isUploadedToNocturne` flag. A run reads the rows still
/// pending, uploads them, and marks them uploaded. Nocturne updates a record that it already
/// holds under the same `dataSource` and `syncIdentifier`, so a run repeated after a failure
/// never creates copies.
///
/// Runs start when pending rows appear, and after each loop, which retries anything a
/// failed run left pending. Nothing runs until a site is connected.
final class BaseNocturneManager: NocturneManager, Injectable {
    @Injected() private var keychain: Keychain!
    @Injected() private var reachabilityManager: ReachabilityManager!
    @Injected() private var apsManager: APSManager!
    @Injected() private var pumpStatusStorage: PumpStatusStorage!
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var therapyProfileStorage: TherapyProfileStorage!
    @Injected() private var overrideStorage: OverrideStorage!

    private var uploadSerializer: UploadSerializer<NocturneUploadPipeline>!
    private var subscriptions = Set<AnyCancellable>()
    /// Empty until a site is connected; then kept for the life of the app.
    private var triggers: [NocturneUploadTrigger] = []

    private let glucoseUploader = NocturneGlucoseUploader(makeContext: { CoreDataStack.shared.newTaskContext() })
    private let carbsUploader = NocturneCarbsUploader(makeContext: { CoreDataStack.shared.newTaskContext() })
    private let pumpHistoryUploader = NocturnePumpHistoryUploader(makeContext: { CoreDataStack.shared.newTaskContext() })
    private let apsSnapshotUploader: NocturneApsSnapshotUploader
    private let adjustmentUploader = NocturneAdjustmentUploader(
        makeContext: { CoreDataStack.shared.newTaskContext() },
        defaults: .standard
    )
    private let sensorStartUploader: NocturneSensorStartUploader
    private let cgmSensorStateUploader = NocturneCGMSensorStateUploader(defaults: .standard)
    private let profileUploader: NocturneProfileUploader
    private let profileSwitchUploader: NocturneProfileSwitchUploader
    private let remoteControlRegistrar = NocturneRemoteControlRegistrar(defaults: .standard)

    init(resolver: Resolver) {
        apsSnapshotUploader = NocturneApsSnapshotUploader(
            makeContext: { CoreDataStack.shared.newTaskContext() },
            determinationStorage: resolver.resolve(DeterminationStorage.self)!
        )
        let fileStorage = resolver.resolve(FileStorage.self)!
        sensorStartUploader = NocturneSensorStartUploader(
            sensorStarts: { await fileStorage.retrieveAsync(OpenAPS.Monitor.cgmState, as: [NightscoutTreatment].self) ?? [] },
            defaults: .standard
        )
        let settingsManager = resolver.resolve(SettingsManager.self)!
        profileUploader = NocturneProfileUploader(
            currentProfiles: { [resolver] in
                // Resolved when needed: the profile manager depends on services that are still
                // being built while this manager is.
                guard let profileManager = resolver.resolve(TherapyProfileManager.self) else { return nil }
                return await NocturneTherapyProfiles.current(profileManager: profileManager, settingsManager: settingsManager)
            },
            defaults: .standard
        )
        profileSwitchUploader = NocturneProfileSwitchUploader(
            makeContext: { CoreDataStack.shared.newTaskContext() },
            activeProfileName: { [resolver] in
                await resolver.resolve(TherapyProfileManager.self)?.loadedProfiles()?.activeProfileName
            },
            defaults: .standard
        )
        injectServices(resolver)

        uploadSerializer = UploadSerializer { [weak self] pipeline in
            await self?.performUpload(for: pipeline)
        }

        Foundation.NotificationCenter.default.publisher(for: .nocturneSiteDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.startIfConnected() }
            .store(in: &subscriptions)

        DispatchQueue.main.async { [weak self] in
            self?.startIfConnected()
        }
    }

    private var site: NocturneSite? {
        NocturneSite(keychain: keychain)
    }

    func requestUpload(_ pipelines: [NocturneUploadPipeline]) {
        Task(priority: .utility) { [weak self] in
            guard let serializer = self?.uploadSerializer else { return }
            for pipeline in pipelines {
                await serializer.request(pipeline)
            }
        }
    }

    func deleteCarbs(withSyncIdentifier id: UUID) {
        delete("meal", after: .carbs) { site in
            try await NocturneCarbsUploader.deleteCarbIntake(withSyncIdentifier: id, from: site)
        }
    }

    func deleteBolus(withSyncIdentifier id: String) {
        delete("bolus", after: .pumpHistory) { site in
            try await NocturnePumpHistoryUploader.deleteBolus(withSyncIdentifier: id, using: site.apiConfiguration)
        }
    }

    func deleteGlucose(withSyncIdentifier id: UUID, at date: Date, isManual: Bool) {
        delete("glucose reading", after: .glucose) { site in
            try await NocturneGlucoseUploader.deleteReading(withSyncIdentifier: id, at: date, isManual: isManual, from: site)
        }
    }

    func deleteWithdrawnPumpEvents(_ events: [WithdrawnPumpEvent]) {
        delete("\(events.count) withdrawn pump events", after: .pumpHistory) { site in
            let configuration = site.apiConfiguration
            var firstError: Error?
            var unconfirmedBolus = false
            for event in events {
                do {
                    let result = try await NocturnePumpHistoryUploader.delete(event, using: configuration)
                    if result == .unconfirmedBolus { unconfirmedBolus = true }
                } catch {
                    firstError = firstError ?? error
                }
            }
            if unconfirmedBolus {
                warning(
                    .nocturne,
                    "Nocturne did not confirm a bolus withdrawal (404). The bolus may already be absent. " +
                        "Withdrawing only Trio's copy requires Nocturne 0.5.0 or later."
                )
            }
            if let firstError { throw firstError }
        }
    }

    func reportCGMSensorObservation(_ observation: CGMSensorObservation) {
        // The log follows every reading, so a state seen before a site connects is not mistaken
        // for one still running after it does.
        let isConnected = site != nil
        guard cgmSensorStateUploader.observe(observation, at: Date(), recording: isConnected) else { return }
        requestUpload([.cgmSensorStates])
    }

    func startCGMSensorSession(startedAt: Date) {
        cgmSensorStateUploader.startSensor(startedAt: startedAt)
    }

    func uploadNote(_ text: String, at date: Date) {
        guard let site else { return }
        Task(priority: .utility) {
            do {
                try await NocturneNote.upload(text: text, at: date, to: site)
                debug(.nocturne, "Uploaded a note to Nocturne")
            } catch {
                warning(.nocturne, "Uploading a note to Nocturne failed", error: NocturneError(error))
            }
        }
    }

    /// Runs `operation` in the background, so no local change waits on Nocturne, after a run of
    /// `pipeline`. A run in flight may have read the row before it was deleted locally, and would
    /// otherwise put the record back after the delete. Waiting for a run starts one, or joins the
    /// one queued behind the run in flight, so the delete can wait a run longer than it needs.
    private func delete(
        _ record: String,
        after pipeline: NocturneUploadPipeline,
        _ operation: @escaping (NocturneSite) async throws -> Void
    ) {
        guard let site, let uploadSerializer else { return }
        Task(priority: .utility) {
            await uploadSerializer.run(pipeline)
            do {
                try await operation(site)
                debug(.nocturne, "Finished the Nocturne delete request for \(record)")
            } catch {
                warning(.nocturne, "Deleting \(record) from Nocturne failed", error: NocturneError(error))
            }
        }
    }

    /// Uploads whatever is pending once a site is connected, starting the upload triggers the
    /// first time. Runs on the main queue, which the triggers' view context requires.
    private func startIfConnected() {
        guard site != nil else { return }
        if triggers.isEmpty {
            startTriggers()
        }
        requestUpload(NocturneUploadPipeline.allCases)
    }

    private func startTriggers() {
        let viewContext = CoreDataStack.shared.persistentContainer.viewContext
        let pendingRows: [(entity: NSManagedObject.Type, predicate: NSPredicate, sortKey: String, pipeline: NocturneUploadPipeline)] = [
            (GlucoseStored.self, .glucoseNotYetUploadedToNocturne, #keyPath(GlucoseStored.date), .glucose),
            (CarbEntryStored.self, .carbsNotYetUploadedToNocturne, #keyPath(CarbEntryStored.date), .carbs),
            (PumpEventStored.self, .pumpEventsNotYetUploadedToNocturne, #keyPath(PumpEventStored.timestamp), .pumpHistory),
            (OrefDetermination.self, .determinationsNotYetUploadedToNocturne, #keyPath(OrefDetermination.deliverAt), .deviceStatus),
            (OverrideStored.self, .activeAdjustmentNotYetUploadedToNocturne, #keyPath(OverrideStored.date), .adjustments),
            (OverrideRunStored.self, .adjustmentRunsNotYetUploadedToNocturne, #keyPath(OverrideRunStored.startDate), .adjustments),
            (TempTargetStored.self, .activeAdjustmentNotYetUploadedToNocturne, #keyPath(TempTargetStored.date), .adjustments),
            (TempTargetRunStored.self, .adjustmentRunsNotYetUploadedToNocturne, #keyPath(TempTargetRunStored.startDate), .adjustments),
            (
                TherapyProfileSwitchStored.self,
                .profileSwitchesNotYetUploadedToNocturne,
                #keyPath(TherapyProfileSwitchStored.date),
                .profileSwitches
            )
        ]
        triggers = pendingRows.map { rows in
            NocturneUploadTrigger(
                entity: rows.entity,
                predicate: rows.predicate,
                sortKey: rows.sortKey,
                context: viewContext
            ) { [weak self] in self?.requestUpload([rows.pipeline]) }
        }
        do {
            for trigger in triggers {
                try trigger.start()
            }
        } catch {
            warning(.nocturne, "Failed to start the Nocturne upload triggers", error: error)
        }

        apsManager.lastLoopDateSubject
            .sink { [weak self] _ in self?.requestUpload(NocturneUploadPipeline.allCases) }
            .store(in: &subscriptions)
    }

    /// How recent a loop cycle must be for the current pump and phone state to be its own.
    private static let currentCycleWindow: TimeInterval = 10 * 60

    @MainActor private func currentDeviceState(delivery: PumpStatus?) -> NocturneDeviceState {
        let phone = UIDevice.current
        // -1 while battery monitoring is off
        let batteryLevel = phone.batteryLevel
        let pumpManager = apsManager.pumpManager
        return NocturneDeviceState(
            pump: pumpManager.flatMap { pumpManager in
                delivery.map { NocturneDeviceState.Pump(status: pumpManager.status, reservoir: pumpManager.currentReservoir, delivery: $0) }
            },
            phoneModel: phone.getDeviceId,
            phoneBatteryPercent: batteryLevel < 0 ? nil : Int((batteryLevel * 100).rounded()),
            phoneIsCharging: batteryLevel < 0 ? nil : [.charging, .full].contains(phone.batteryState)
        )
    }

    /// The fields as the Nightscout profile upload reads them.
    private func currentRemoteControlFields() async throws -> TrioRemoteControlFields {
        try await TrioRemoteControlFields.current(
            units: settingsManager.settings.units,
            basalLimits: TherapyBasalLimits(pumpManager: apsManager.pumpManager, maxBasal: settingsManager.pumpSettings.maxBasal),
            scheduledSwitches: therapyProfileStorage.fetchProfiles().scheduledSwitches,
            overridesStorage: overrideStorage
        )
    }

    /// Runs inside the serializer, one run per pipeline at a time.
    private func performUpload(for pipeline: NocturneUploadPipeline) async {
        guard let site else { return }
        guard reachabilityManager.isReachable else {
            debug(.nocturne, "Nocturne \(pipeline) upload skipped: network unreachable")
            return
        }

        do {
            switch pipeline {
            case .glucose:
                let count = try await glucoseUploader.upload(to: site)
                if count > 0 { info(.nocturne, "Uploaded \(count) glucose readings to Nocturne") }
            case .carbs:
                let count = try await carbsUploader.upload(to: site)
                if count > 0 { info(.nocturne, "Uploaded \(count) carb entries to Nocturne") }
            case .pumpHistory:
                let count = try await pumpHistoryUploader.upload(to: site)
                if count > 0 { info(.nocturne, "Uploaded \(count) pump events to Nocturne") }
            case .deviceStatus:
                let snapshots = try await apsSnapshotUploader.upload(to: site)
                if !snapshots.isEmpty { info(.nocturne, "Uploaded \(snapshots.count) loop decisions to Nocturne") }
                // The pump and phone as they are now belong only with a cycle that just ran.
                if let latest = snapshots.last, let id = latest.syncIdentifier, let timestamp = latest.timestamp,
                   Date().timeIntervalSince(timestamp) < Self.currentCycleWindow
                {
                    // The cycle's loop decisions are marked uploaded by now, so a failure here is
                    // its own: these snapshots are not retried, and the next cycle sends fresh ones.
                    do {
                        let delivery = await PumpStatus.forUpload(pumpManager: apsManager.pumpManager, storage: pumpStatusStorage)
                        try await currentDeviceState(delivery: delivery).upload(ofCycle: id, to: site)
                    } catch {
                        warning(.nocturne, "Nocturne pump and phone status upload failed", error: NocturneError(error))
                    }
                }
            case .adjustments:
                let count = try await adjustmentUploader.upload(to: site)
                if count > 0 { info(.nocturne, "Uploaded \(count) overrides and temp targets to Nocturne") }
            case .sensorStarts:
                let count = try await sensorStartUploader.upload(to: site)
                if count > 0 { info(.nocturne, "Uploaded \(count) CGM sensor starts to Nocturne") }
            case .cgmSensorStates:
                let count = try await cgmSensorStateUploader.upload(to: site)
                if count > 0 { info(.nocturne, "Uploaded \(count) CGM sensor states to Nocturne") }
            case .profiles:
                let count = try await profileUploader.upload(to: site)
                if count > 0 { info(.nocturne, "Uploaded \(count) therapy profiles to Nocturne") }
            case .profileSwitches:
                let count = try await profileSwitchUploader.upload(to: site)
                if count > 0 { info(.nocturne, "Uploaded \(count) profile switches to Nocturne") }
            case .remoteControl:
                if try await remoteControlRegistrar.upload(currentRemoteControlFields(), to: site) {
                    info(.nocturne, "Registered for remote control with Nocturne")
                }
            }
        } catch {
            warning(.nocturne, "Nocturne \(pipeline) upload failed", error: NocturneError(error))
        }
    }
}
