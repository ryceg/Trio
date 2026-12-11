import Foundation

/// What a caregiver app needs to send Trio remote commands, and to offer its presets, profile
/// edits and scheduled switches: the push token and build that receive the commands, and what
/// they accept. Trio publishes these with its profiles, where LoopFollow reads them.
struct TrioRemoteControlFields {
    let bundleIdentifier: String
    /// Empty until Apple issues one.
    let deviceToken: String
    let isAPNSProduction: Bool
    let teamID: String
    /// When this build stops working.
    let expirationDate: Date?
    /// The remote command types this build accepts; followers hide unsupported actions.
    let remoteCommands: [String]
    let overridePresets: [NightscoutPresetOverride]
    let profileEditLimits: NightscoutProfileEditLimits
    /// Default is named by its store key.
    let scheduledSwitches: [ScheduledProfileSwitch]

    /// Which a remote edit of the scheduled switches names.
    var scheduledSwitchesFingerprint: String {
        scheduledSwitches.fingerprint
    }
}

extension TrioRemoteControlFields {
    /// The fields as they are now, with the profile edit limits in `units`.
    static func current(
        units: GlucoseUnits,
        basalLimits: TherapyBasalLimits,
        scheduledSwitches: [ScheduledProfileSwitch],
        overridesStorage: OverrideStorage
    ) async throws -> TrioRemoteControlFields {
        let profileEditLimits = NightscoutProfileEditLimits(units: units, basalLimits: basalLimits)
        return TrioRemoteControlFields(
            bundleIdentifier: Bundle.main.bundleIdentifier ?? "",
            deviceToken: UserDefaults.standard.string(forKey: "deviceToken") ?? "",
            isAPNSProduction: UserDefaults.standard.bool(forKey: "isAPNSProduction"),
            teamID: Bundle.main.object(forInfoDictionaryKey: "TeamID") as? String ?? "",
            expirationDate: BuildDetails.shared.calculateExpirationDate(),
            remoteCommands: TrioRemoteControl.CommandType.supported.map(\.rawValue),
            overridePresets: try await overridesStorage.getPresetOverridesForNightscout(),
            profileEditLimits: profileEditLimits,
            scheduledSwitches: scheduledSwitches.withStoreKeys
        )
    }
}
