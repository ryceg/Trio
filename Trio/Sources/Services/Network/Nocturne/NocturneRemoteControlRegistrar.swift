import CryptoKit
import Foundation
import NocturneSDK

/// Registers Trio with Nocturne as the app a caregiver app sends remote commands to, with the
/// fields the Nightscout profile upload carries: the push token and build, the commands Trio
/// accepts, its override presets, its profile edit limits and its scheduled switches.
///
/// Nocturne keeps one registration per data source, replaced whole by each write, and serves it
/// on the profile documents LoopFollow reads. The fields seldom change, so a run sends them when
/// they, or the connected site, differ from what was last sent, and otherwise once a day, which
/// restores a registration Nocturne lost: deleted there, purged with Trio's data, or restored
/// from a backup.
struct NocturneRemoteControlRegistrar {
    /// The fingerprint of the registration last sent, and when.
    static let registeredKey = "NocturneRemoteControlRegistrar.registered"
    static let resendInterval: TimeInterval = 24 * 3600

    let defaults: UserDefaults

    struct Pending {
        let registration: RemoteControlRegistration
        /// Of the registration and the site it goes to, so a site connected later gets it too.
        let fingerprint: String
    }

    /// The registration of `fields`, or nil when it was sent to `site` within a day of `now`.
    func pending(_ fields: TrioRemoteControlFields, for site: NocturneSite, at now: Date = Date()) throws -> Pending? {
        let registration = Self.registration(from: fields)
        let fingerprint = try Self.fingerprint(of: registration, for: site)
        if let sent = defaults.dictionary(forKey: Self.registeredKey),
           sent["fingerprint"] as? String == fingerprint,
           let sentAt = sent["at"] as? Date,
           now.timeIntervalSince(sentAt) < Self.resendInterval, sentAt <= now
        {
            return nil
        }
        return Pending(registration: registration, fingerprint: fingerprint)
    }

    /// - Returns: Whether the registration was sent.
    func upload(_ fields: TrioRemoteControlFields, to site: NocturneSite, at now: Date = Date()) async throws -> Bool {
        guard let pending = try pending(fields, for: site, at: now) else { return false }
        do {
            _ = try await RemoteControlRegistrationsAPI.remoteControlRegistrationsPutRemoteControlRegistration(
                dataSource: NocturneRecord.dataSource,
                remoteControlRegistration: pending.registration,
                apiConfiguration: site.apiConfiguration
            )
        } catch where Self.isLasting(NocturneError(error)) {
            // Sending the same fields again soon would not change the answer; they go again
            // when they change, or the next day.
            markRegistered(pending, at: now)
            throw error
        }
        markRegistered(pending, at: now)
        return true
    }

    /// A refusal that lasts: the fields are invalid there, the site has no registrations yet
    /// (404), or the token may not write them (403).
    static func isLasting(_ error: NocturneError) -> Bool {
        switch error {
        case .forbidden,
             .http(status: 400),
             .notFound: return true
        default: return false
        }
    }

    func markRegistered(_ pending: Pending, at now: Date) {
        defaults.set(["fingerprint": pending.fingerprint, "at": now], forKey: Self.registeredKey)
    }

    /// The fields as the Nightscout profile upload sends them. Nocturne takes the data source
    /// from the path.
    static func registration(from fields: TrioRemoteControlFields) -> RemoteControlRegistration {
        let limits = fields.profileEditLimits
        func range(_ limit: NightscoutProfileEditLimits.Limit) -> ProfileEditLimitRange {
            ProfileEditLimitRange(min: double(limit.min), max: double(limit.max), step: double(limit.step))
        }
        return RemoteControlRegistration(
            app: NocturneRecord.app,
            deviceToken: fields.deviceToken,
            bundleIdentifier: fields.bundleIdentifier,
            isAPNSProduction: fields.isAPNSProduction,
            teamID: fields.teamID,
            expirationDate: fields.expirationDate,
            remoteCommands: fields.remoteCommands,
            overridePresets: fields.overridePresets.map { preset in
                RemoteOverridePreset(
                    name: preset.name,
                    duration: preset.duration.map(double),
                    percentage: preset.percentage,
                    target: preset.target.map(double)
                )
            },
            profileEditLimits: ProfileEditLimits(
                units: limits.units,
                maxBasal: double(limits.maxBasal),
                basalRates: limits.basalRates.map(double),
                basalMinimum: limits.basalMinimum.map(double),
                carbRatio: range(limits.carbRatio),
                sensitivity: range(limits.sensitivity),
                target: range(limits.target),
                maxSegments: limits.maxSegments,
                segmentSeconds: limits.segmentSeconds
            ),
            scheduledSwitches: fields.scheduledSwitches.map { entry in
                NocturneSDK.ScheduledProfileSwitch(
                    id: entry.id,
                    profile: entry.profileName,
                    weekday: entry.weekday,
                    time: entry.time,
                    // Left out when false, as in the Nightscout profile.
                    paused: entry.paused ? true : nil
                )
            },
            scheduledSwitchesFingerprint: fields.scheduledSwitchesFingerprint
        )
    }

    static func fingerprint(of registration: RemoteControlRegistration, for site: NocturneSite) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var data = Data(site.url.absoluteString.utf8)
        data.append(try encoder.encode(registration))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func double(_ value: Decimal) -> Double {
        NSDecimalNumber(decimal: value).doubleValue
    }
}
