import Foundation
import NocturneSDK

/// Trio's therapy profiles as Nocturne receives them.
struct NocturneTherapyProfiles: Equatable {
    /// Every profile; the active one holds the live settings.
    var profiles: [TrioTherapyProfile]
    var activeProfileName: String
    /// Hours of insulin action.
    var dia: Decimal
    /// From which the carb absorption rate is derived, as for Nightscout.
    var min5mCarbimpact: Decimal
    /// The units the user reads glucose in. Nocturne keeps it as the profile's display unit;
    /// the values themselves are always mg/dL.
    var units: GlucoseUnits
    var timezone: String

    var activeProfile: TrioTherapyProfile? {
        profiles.first { $0.name == activeProfileName }
    }

    /// Changes whenever anything sent for `profile` would change, apart from whether it is
    /// the default.
    func fingerprint(of profile: TrioTherapyProfile) -> String {
        TrioTherapyProfile.fingerprint(of: [
            profile.storeKey,
            profile.fingerprintCanonicalString(units: .mgdL),
            "dia=\(dia)",
            "min5mCarbimpact=\(min5mCarbimpact)",
            "units=\(units.rawValue)",
            "timezone=\(timezone)"
        ].joined(separator: "\n"))
    }
}

extension NocturneTherapyProfiles {
    /// The profiles as the therapy profile manager holds them, which settles a profile switch
    /// that stopped part way. Nil while they cannot be loaded or the active profile is not
    /// among them.
    static func current(profileManager: TherapyProfileManager, settingsManager: SettingsManager) async -> NocturneTherapyProfiles? {
        guard let loaded = await profileManager.loadedProfiles() else { return nil }
        let profiles = NocturneTherapyProfiles(
            profiles: loaded.profiles,
            activeProfileName: loaded.activeProfileName,
            dia: settingsManager.pumpSettings.insulinActionCurve,
            min5mCarbimpact: settingsManager.preferences.min5mCarbimpact,
            units: settingsManager.settings.units,
            timezone: TimeZone.current.identifier
        )
        return profiles.activeProfile == nil ? nil : profiles
    }
}

/// Uploads the therapy profiles that changed.
///
/// Each profile is a therapy settings record and its four schedules, which share a
/// correlationId. Nocturne keeps every upload of a profile as a new version rather than
/// replacing the last, so only a profile whose records would change goes up again; a switch to
/// a profile already uploaded only makes it the default. The schedules go before the settings
/// record, which is what Nocturne resolves a profile from, so a run that fails part way leaves
/// no settings without schedules. The retry sends the schedules again under a new
/// correlationId; Nocturne resolves a profile's schedules by name and time, so the earlier
/// ones go unused.
///
/// A profile deleted or renamed in Trio stays in Nocturne: deleting a profile there deletes
/// its history too.
///
/// Trio's profile switches are not uploaded as activations: Nocturne records an activation
/// only as happening now, by the user, so it cannot hold a switch at the time Trio made it.
/// Making the active profile the default keeps Nocturne's current profile right, though
/// Nocturne then reads it as the default from when it was last uploaded.
struct NocturneProfileUploader {
    static let uploadedFingerprintsKey = "NocturneProfileUploader.uploadedFingerprints"
    static let uploadedDefaultKey = "NocturneProfileUploader.uploadedDefault"

    let currentProfiles: () async -> NocturneTherapyProfiles?
    let defaults: UserDefaults

    struct Pending: Equatable {
        let therapy: NocturneTherapyProfiles
        /// The profiles whose records changed, the active one first.
        let changed: [TrioTherapyProfile]
        /// Whether the active profile became the default without its records changing.
        let setsDefault: Bool
    }

    func pending() async -> Pending? {
        guard let therapy = await currentProfiles(), let active = therapy.activeProfile else { return nil }
        let uploaded = uploadedFingerprints()
        let changed = (therapy.profiles.filter { $0.name == active.name } + therapy.profiles.filter { $0.name != active.name })
            .filter { uploaded[$0.storeKey] != therapy.fingerprint(of: $0) }
        let setsDefault = defaults.string(forKey: Self.uploadedDefaultKey) != active.storeKey
            && !changed.contains { $0.name == active.name }
        guard !changed.isEmpty || setsDefault else { return nil }
        return Pending(therapy: therapy, changed: changed, setsDefault: setsDefault)
    }

    /// - Returns: The number of profiles uploaded.
    func upload(to site: NocturneSite, at date: Date = Date()) async throws -> Int {
        guard let pending = await pending() else { return 0 }
        let therapy = pending.therapy
        let configuration = site.apiConfiguration

        for profile in pending.changed {
            try await create(profile, of: therapy, at: date, configuration: configuration)
            // Kept per profile, so a later failure does not send this one again.
            markUploaded(profile, of: therapy)
        }

        var uploaded = pending.changed.count
        if pending.setsDefault, let active = therapy.activeProfile {
            do {
                try await ProfileAPI.profileSetDefaultProfile(profileName: active.storeKey, apiConfiguration: configuration)
                defaults.set(active.storeKey, forKey: Self.uploadedDefaultKey)
            } catch where Self.needsCreating(after: error) {
                try await create(active, of: therapy, at: date, configuration: configuration)
                markUploaded(active, of: therapy)
                uploaded += 1
            }
        }

        forgetProfiles(notIn: therapy)
        return uploaded
    }

    /// Whether setting the profile as the default failed because Nocturne cannot find it by
    /// name: it was deleted there, its name holds a "/", which cannot be put in the path, or
    /// the name matches more than one profile when case is ignored. Creating it again as the
    /// active profile makes it the default.
    static func needsCreating(after error: Error) -> Bool {
        switch NocturneError(error) {
        case .notFound,
             .conflict: return true
        default: return false
        }
    }

    /// The schedules go before the settings record, so a failure part way leaves no settings
    /// without schedules.
    private func create(
        _ profile: TrioTherapyProfile,
        of therapy: NocturneTherapyProfiles,
        at date: Date,
        configuration: NocturneSDKAPIConfiguration
    ) async throws {
        let records = Self.records(for: profile, of: therapy, at: date)
        _ = try await ProfileAPI.profileCreateBasalSchedule(basalSchedule: records.basal, apiConfiguration: configuration)
        _ = try await ProfileAPI.profileCreateCarbRatioSchedule(
            carbRatioSchedule: records.carbRatio,
            apiConfiguration: configuration
        )
        _ = try await ProfileAPI.profileCreateSensitivitySchedule(
            sensitivitySchedule: records.sensitivity,
            apiConfiguration: configuration
        )
        _ = try await ProfileAPI.profileCreateTargetRangeSchedule(
            targetRangeSchedule: records.target,
            apiConfiguration: configuration
        )
        _ = try await ProfileAPI.profileCreateTherapySettings(
            therapySettings: records.settings,
            apiConfiguration: configuration
        )
    }

    func uploadedFingerprints() -> [String: String] {
        defaults.dictionary(forKey: Self.uploadedFingerprintsKey) as? [String: String] ?? [:]
    }

    func markUploaded(_ profile: TrioTherapyProfile, of therapy: NocturneTherapyProfiles) {
        var fingerprints = uploadedFingerprints()
        fingerprints[profile.storeKey] = therapy.fingerprint(of: profile)
        defaults.set(fingerprints, forKey: Self.uploadedFingerprintsKey)
        if profile.name == therapy.activeProfileName {
            defaults.set(profile.storeKey, forKey: Self.uploadedDefaultKey)
        }
    }

    /// Forgets profiles Trio no longer has, so one created again under the same name goes up.
    func forgetProfiles(notIn therapy: NocturneTherapyProfiles) {
        let storeKeys = Set(therapy.profiles.map(\.storeKey))
        defaults.set(uploadedFingerprints().filter { storeKeys.contains($0.key) }, forKey: Self.uploadedFingerprintsKey)
    }

    // MARK: - Records

    struct Records {
        let settings: TherapySettings
        let basal: BasalSchedule
        let carbRatio: CarbRatioSchedule
        let sensitivity: SensitivitySchedule
        let target: TargetRangeSchedule
    }

    /// Glucose values are mg/dL, which Nocturne's schedules always hold; `units` only says how
    /// the user reads them. The values come from the conversion the Nightscout profile upload
    /// uses, given mg/dL.
    static func records(
        for profile: TrioTherapyProfile,
        of therapy: NocturneTherapyProfiles,
        at date: Date,
        correlationId: String = UUID().uuidString
    ) -> Records {
        let values = ScheduledNightscoutProfile(
            profile: profile,
            units: .mgdL,
            dia: therapy.dia,
            min5mCarbimpact: therapy.min5mCarbimpact,
            timezone: therapy.timezone
        )
        let utcOffset = NocturneRecord.utcOffset(at: date)
        let app = NocturneRecord.app
        let dataSource = NocturneRecord.dataSource
        let name = profile.storeKey
        return Records(
            settings: TherapySettings(
                timestamp: date,
                utcOffset: utcOffset,
                app: app,
                dataSource: dataSource,
                correlationId: correlationId,
                profileName: name,
                timezone: values.timezone,
                units: therapy.units == .mmolL ? "mmol" : "mg/dl",
                dia: double(values.dia),
                carbsHr: values.carbs_hr,
                delay: Int(double(values.delay)),
                isDefault: profile.name == therapy.activeProfileName
            ),
            basal: BasalSchedule(
                timestamp: date,
                utcOffset: utcOffset,
                app: app,
                dataSource: dataSource,
                correlationId: correlationId,
                profileName: name,
                entries: values.basal.map(scheduleEntry)
            ),
            carbRatio: CarbRatioSchedule(
                timestamp: date,
                utcOffset: utcOffset,
                app: app,
                dataSource: dataSource,
                correlationId: correlationId,
                profileName: name,
                entries: values.carbratio.map(scheduleEntry)
            ),
            sensitivity: SensitivitySchedule(
                timestamp: date,
                utcOffset: utcOffset,
                app: app,
                dataSource: dataSource,
                correlationId: correlationId,
                profileName: name,
                entries: values.sens.map(scheduleEntry)
            ),
            target: TargetRangeSchedule(
                timestamp: date,
                utcOffset: utcOffset,
                app: app,
                dataSource: dataSource,
                correlationId: correlationId,
                profileName: name,
                // Nightscout gives each bound its own schedule, built from the same entries.
                entries: zip(values.target_low, values.target_high).map { low, high in
                    TargetRangeEntry(
                        time: low.time,
                        low: double(low.value),
                        high: double(high.value),
                        timeAsSeconds: low.timeAsSeconds
                    )
                }
            )
        )
    }

    private static func scheduleEntry(_ entry: NightscoutTimevalue) -> ScheduleEntry {
        ScheduleEntry(time: entry.time, value: double(entry.value), timeAsSeconds: entry.timeAsSeconds)
    }

    private static func double(_ value: Decimal) -> Double {
        NSDecimalNumber(decimal: value).doubleValue
    }
}
