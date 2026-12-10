import Foundation
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Profile Uploader Tests") struct NocturneProfileUploaderTests {
    private func therapyProfiles(
        units: GlucoseUnits = .mgdL,
        active: String = TrioTherapyProfile.defaultName
    ) -> NocturneTherapyProfiles {
        NocturneTherapyProfiles(
            profiles: [
                TherapyProfileFixtures.profile(TrioTherapyProfile.defaultName, basal: [(0, 0.5), (21600, 1)]),
                TherapyProfileFixtures.profile("Exercise", sens: [(0, 60)])
            ],
            activeProfileName: active,
            dia: 10,
            min5mCarbimpact: 8,
            units: units,
            timezone: "Europe/London"
        )
    }

    private func profile(_ name: String, of profiles: NocturneTherapyProfiles) throws -> TrioTherapyProfile {
        try #require(profiles.profiles.first { $0.name == name })
    }

    private func makeDefaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "NocturneProfileUploaderTests.\(UUID().uuidString)"))
    }

    private func uploader(_ profiles: NocturneTherapyProfiles, defaults: UserDefaults) -> NocturneProfileUploader {
        NocturneProfileUploader(currentProfiles: { profiles }, defaults: defaults)
    }

    /// Records every profile of `profiles` as uploaded.
    private func markAllUploaded(_ profiles: NocturneTherapyProfiles, in defaults: UserDefaults) {
        let uploader = uploader(profiles, defaults: defaults)
        for profile in profiles.profiles {
            uploader.markUploaded(profile, of: profiles)
        }
    }

    // MARK: - Records

    @Test("A profile becomes therapy settings and four schedules sharing a correlationId") func mapsProfile() throws {
        let profiles = therapyProfiles()
        let date = Date(timeIntervalSince1970: 1_800_000_000)

        let records = NocturneProfileUploader.records(
            for: try profile(TrioTherapyProfile.defaultName, of: profiles),
            of: profiles,
            at: date,
            correlationId: "correlation"
        )

        #expect(records.settings.profileName == TrioTherapyProfile.defaultStoreKey)
        #expect(records.settings.timestamp == date)
        #expect(records.settings.dataSource == NocturneRecord.dataSource)
        #expect(records.settings.app == NocturneRecord.app)
        #expect(records.settings.units == "mg/dl")
        #expect(records.settings.dia == 10)
        #expect(records.settings.timezone == "Europe/London")
        #expect(records.settings.isDefault == true)
        #expect(records.basal.entries == [
            ScheduleEntry(time: "00:00", value: 0.5, timeAsSeconds: 0),
            ScheduleEntry(time: "06:00", value: 1, timeAsSeconds: 21600)
        ])
        #expect(records.carbRatio.entries == [ScheduleEntry(time: "00:00", value: 10, timeAsSeconds: 0)])
        #expect(records.sensitivity.entries == [ScheduleEntry(time: "00:00", value: 50, timeAsSeconds: 0)])
        #expect(records.target.entries == [TargetRangeEntry(time: "00:00", low: 100, high: 100, timeAsSeconds: 0)])
        #expect([
            records.settings.correlationId,
            records.basal.correlationId,
            records.carbRatio.correlationId,
            records.sensitivity.correlationId,
            records.target.correlationId
        ] == Array(repeating: "correlation", count: 5))
        #expect(Set([
            records.basal.profileName,
            records.carbRatio.profileName,
            records.sensitivity.profileName,
            records.target.profileName
        ]) == [TrioTherapyProfile.defaultStoreKey])
    }

    @Test("For an mmol/L user the values stay mg/dL; only the display unit changes") func mmolProfile() throws {
        let profiles = therapyProfiles(units: .mmolL)

        let records = NocturneProfileUploader.records(
            for: try profile(TrioTherapyProfile.defaultName, of: profiles),
            of: profiles,
            at: Date()
        )

        #expect(records.settings.units == "mmol")
        #expect(records.sensitivity.entries?.map(\.value) == [50])
        #expect(records.target.entries?.map(\.low) == [100])
        #expect(records.target.entries?.map(\.high) == [100])
    }

    @Test("Only the active profile is the default") func inactiveProfile() throws {
        let profiles = therapyProfiles()

        let records = NocturneProfileUploader.records(for: try profile("Exercise", of: profiles), of: profiles, at: Date())

        #expect(records.settings.profileName == "Exercise")
        #expect(records.settings.isDefault == false)
        #expect(records.sensitivity.entries?.map(\.value) == [60])
    }

    // MARK: - Pending

    @Test("Every profile is pending at first, the active one first") func allPendingAtFirst() async throws {
        let profiles = therapyProfiles(active: "Exercise")

        let pending = try #require(await uploader(profiles, defaults: try makeDefaults()).pending())

        #expect(pending.changed.map(\.name) == ["Exercise", TrioTherapyProfile.defaultName])
        #expect(pending.setsDefault == false)
    }

    @Test("Nothing is pending once every profile is uploaded") func nothingPendingWhenUploaded() async throws {
        let profiles = therapyProfiles()
        let defaults = try makeDefaults()
        markAllUploaded(profiles, in: defaults)

        #expect(await uploader(profiles, defaults: defaults).pending() == nil)
    }

    @Test("Editing one profile makes only that profile pending") func editedProfileIsPending() async throws {
        let uploaded = therapyProfiles()
        let defaults = try makeDefaults()
        markAllUploaded(uploaded, in: defaults)
        var edited = uploaded
        edited.profiles[1] = edited.profiles[1].withSensitivity(70)

        let pending = try #require(await uploader(edited, defaults: defaults).pending())

        #expect(pending.changed.map(\.name) == ["Exercise"])
        #expect(pending.setsDefault == false)
    }

    @Test("Switching to a profile already uploaded only makes it the default") func switchOnlySetsDefault() async throws {
        let defaults = try makeDefaults()
        markAllUploaded(therapyProfiles(), in: defaults)

        let pending = try #require(await uploader(therapyProfiles(active: "Exercise"), defaults: defaults).pending())

        #expect(pending.changed.isEmpty)
        #expect(pending.setsDefault == true)
    }

    @Test("A change to what every profile carries makes every profile pending") func sharedChangeIsPending() async throws {
        let uploaded = therapyProfiles()
        var timezone = uploaded
        timezone.timezone = "America/New_York"
        var dia = uploaded
        dia.dia = 6

        for changed in [therapyProfiles(units: .mmolL), timezone, dia] {
            let defaults = try makeDefaults()
            markAllUploaded(uploaded, in: defaults)

            let pending = try #require(await uploader(changed, defaults: defaults).pending())

            #expect(pending.changed.count == 2)
        }
    }

    @Test("A deleted profile is forgotten, so one created again under its name goes up") func forgetsDeletedProfiles() throws {
        let profiles = therapyProfiles()
        let defaults = try makeDefaults()
        markAllUploaded(profiles, in: defaults)
        var remaining = profiles
        remaining.profiles.removeAll { $0.name == "Exercise" }

        uploader(remaining, defaults: defaults).forgetProfiles(notIn: remaining)

        #expect(Set(uploader(remaining, defaults: defaults).uploadedFingerprints().keys) == [TrioTherapyProfile.defaultStoreKey])
    }

    @Test("Nothing is pending while the profiles cannot be read") func nothingWithoutProfiles() async throws {
        let uploader = NocturneProfileUploader(currentProfiles: { nil }, defaults: try makeDefaults())

        #expect(await uploader.pending() == nil)
    }

    @Test("A profile Nocturne cannot find by name to make the default is created again") func setDefaultFallback() throws {
        let url = try #require(URL(string: "https://alice.example.test"))
        func failure(_ status: Int) throws -> Error {
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return ErrorResponse.error(status, nil, response, URLError(.badServerResponse))
        }

        #expect(NocturneProfileUploader.needsCreating(after: try failure(404)))
        #expect(NocturneProfileUploader.needsCreating(after: try failure(409)))
        #expect(!NocturneProfileUploader.needsCreating(after: try failure(403)))
        #expect(!NocturneProfileUploader.needsCreating(after: try failure(500)))
        #expect(!NocturneProfileUploader.needsCreating(after: URLError(.notConnectedToInternet)))
    }
}
