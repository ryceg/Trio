import CoreData
import Foundation
import NocturneSDK

/// Uploads Trio's profile switches as the profile switches of an AID uploader.
///
/// Trio records a switch in the same save that makes the profile active, so each goes up as
/// effective: the profile Trio runs from then on, not one asked of a pump. Once the first one
/// arrives, Nocturne reads Trio's active profile from these switches.
///
/// Nocturne settles each switch against the ones it holds when it arrives, so they go up one at
/// a time, oldest first, and each is marked uploaded as it lands. A switch Nocturne refuses for
/// good is marked uploaded too, so it does not hold back the ones after it: a conflict, for a
/// switch the user deleted there, or an invalid request.
///
/// Trio also makes a profile active without recording a switch, when the active profile is
/// renamed or the profiles are imported: the Nightscout profile document names the active profile
/// as its default, which the profile upload keeps right. Nocturne would go on reading the profile
/// of the newest switch it holds, so when that is not the active profile, with no switch pending,
/// a switch to the active profile goes up as made at the time of the run.
struct NocturneProfileSwitchUploader {
    /// The time and profile of the newest switch sent to Nocturne, accepted or refused.
    static let newestSentKey = "NocturneProfileSwitchUploader.newestSent"

    let makeContext: () -> NSManagedObjectContext
    /// The active profile's name, or nil while the profiles cannot be loaded.
    let activeProfileName: () async -> String?
    let defaults: UserDefaults

    struct Pending {
        let objectID: NSManagedObjectID
        /// Nil for a row without a name or date, which cannot be uploaded and is marked
        /// uploaded so it is not read again.
        let request: UpsertProfileActivationRequest?
    }

    /// Every pending switch, oldest first.
    func pending() async throws -> [Pending] {
        let context = makeContext()
        context.name = "NocturneProfileSwitchUploader.pending"
        return try await context.perform {
            let request: NSFetchRequest<TherapyProfileSwitchStored> = TherapyProfileSwitchStored.fetchRequest()
            request.predicate = NSPredicate.profileSwitchesNotYetUploadedToNocturne
            request.sortDescriptors = [NSSortDescriptor(keyPath: \TherapyProfileSwitchStored.date, ascending: true)]
            return try context.fetch(request).map { row in
                Pending(objectID: row.objectID, request: Self.request(from: row))
            }
        }
    }

    /// - Returns: The number of switches uploaded.
    func upload(to site: NocturneSite) async throws -> Int {
        let configuration = site.apiConfiguration
        return try await upload { request in
            _ = try await ProfileActivationsAPI.profileActivationsUpsertUploadedActivation(
                upsertProfileActivationRequest: request,
                apiConfiguration: configuration
            )
        }
    }

    /// Uploads each pending switch with `send`, oldest first, marking each uploaded once it is
    /// sent, then a switch to the active profile at `now` if Nocturne would read another. Stops at
    /// the first failure Nocturne may not repeat, which leaves that switch and the later ones
    /// pending.
    /// - Returns: The number of switches uploaded.
    func upload(
        at now: Date = Date(),
        sending send: (UpsertProfileActivationRequest) async throws -> Void
    ) async throws -> Int {
        var uploaded = 0
        for row in try await pending() {
            if let request = row.request {
                if try await Self.isAccepted(request, sending: send) { uploaded += 1 }
                // Kept even when refused: a switch the user deleted in Nocturne is not followed by
                // a switch to the same profile in its place.
                recordSent(request)
            } else {
                warning(.nocturne, "A profile switch without a name or time was not uploaded to Nocturne")
            }
            try await NocturneUploadMarker.markUploaded(TherapyProfileSwitchStored.self, [row.objectID], in: makeContext())
        }

        if let request = try await switchToActiveProfile(at: now) {
            if try await Self.isAccepted(request, sending: send) { uploaded += 1 }
            // Kept even when refused, so the same switch is not sent each run.
            recordSent(request)
        }
        return uploaded
    }

    /// Sends `request`. False when Nocturne refuses it for good, which sending it again would not
    /// change.
    private static func isAccepted(
        _ request: UpsertProfileActivationRequest,
        sending send: (UpsertProfileActivationRequest) async throws -> Void
    ) async throws -> Bool {
        do {
            try await send(request)
            return true
        } catch {
            let reason: String
            switch NocturneError(error) {
            case .conflict: reason = "it was deleted there"
            case .http(status: 400): reason = "it is not valid there"
            default: throw error
            }
            let date = request.timestamp.map { "\($0)" } ?? "an unknown time"
            warning(.nocturne, "Nocturne refused the profile switch of \(date), as \(reason); it is not sent again")
            return false
        }
    }

    /// A switch to the active profile at `now`, when the newest switch sent to Nocturne was to
    /// another and no switch is pending. Nil before any was sent: Nocturne then reads the default,
    /// which the profile upload sets. Nil too while the newest is dated after `now`, as after the
    /// clock was set back: Nocturne would go on reading that one.
    func switchToActiveProfile(at now: Date) async throws -> UpsertProfileActivationRequest? {
        // Read before the pending switches: a switch is saved with the active profile it makes,
        // so one made in between is pending, and is not taken for a change without a switch.
        guard let activeName = await activeProfileName(), let newestSent = newestSent(),
              newestSent.profile != Self.storeKey(of: activeName), newestSent.date < now
        else { return nil }
        guard try await pending().isEmpty else { return nil }
        return Self.request(to: activeName, at: now, trigger: nil)
    }

    func newestSent() -> (date: Date, profile: String)? {
        guard let record = defaults.dictionary(forKey: Self.newestSentKey),
              let date = record["date"] as? Date,
              let profile = record["profile"] as? String
        else { return nil }
        return (date, profile)
    }

    /// Keeps `request` as the newest switch Nocturne holds, unless one it holds is newer.
    private func recordSent(_ request: UpsertProfileActivationRequest) {
        guard let date = request.timestamp, let profile = request.baseProfileName else { return }
        if let newest = newestSent(), newest.date > date { return }
        defaults.set(["date": date, "profile": profile], forKey: Self.newestSentKey)
    }

    static func request(from row: TherapyProfileSwitchStored) -> UpsertProfileActivationRequest? {
        guard let name = row.name, let date = row.date else { return nil }
        return request(
            to: name,
            at: date,
            trigger: row.trigger.flatMap(TherapyProfileSwitch.Trigger.init(rawValue:))
        )
    }

    static func request(
        to profileName: String,
        at date: Date,
        trigger: TherapyProfileSwitch.Trigger?
    ) -> UpsertProfileActivationRequest {
        UpsertProfileActivationRequest(
            timestamp: date,
            utcOffset: NocturneRecord.utcOffset(at: date),
            app: NocturneRecord.app,
            dataSource: NocturneRecord.dataSource,
            // A switch has no identifier of its own; Trio makes at most one at a time, so its
            // time identifies it.
            syncIdentifier: "profile-switch:\(Int64((date.timeIntervalSince1970 * 1000).rounded()))",
            phase: .effective,
            baseProfileName: storeKey(of: profileName),
            // As Nightscout's Profile Switch treatment is entered.
            enteredBy: NightscoutTreatment.local,
            notes: trigger?.nightscoutNote
        )
    }

    /// The profile as the profile upload names it: Default by its store key.
    private static func storeKey(of profileName: String) -> String {
        profileName == TrioTherapyProfile.defaultName ? TrioTherapyProfile.defaultStoreKey : profileName
    }
}

extension NSPredicate {
    static var profileSwitchesNotYetUploadedToNocturne: NSPredicate {
        NSPredicate(format: "isUploadedToNocturne == %@", false as NSNumber)
    }
}
