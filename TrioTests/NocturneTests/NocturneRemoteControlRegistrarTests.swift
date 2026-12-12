import Foundation
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Remote Control Registrar Tests") struct NocturneRemoteControlRegistrarTests {
    private let site = NocturneSite(url: URL(string: "https://alice.example.test")!, token: "noc_test")

    private func makeDefaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "NocturneRemoteControlRegistrarTests.\(UUID().uuidString)"))
    }

    private func fields(
        deviceToken: String = "a1b2c3",
        paused: Bool = false,
        expirationDate: Date? = Date(timeIntervalSince1970: 1_800_000_000)
    ) -> TrioRemoteControlFields {
        TrioRemoteControlFields(
            bundleIdentifier: "org.example.Trio",
            deviceToken: deviceToken,
            isAPNSProduction: true,
            teamID: "TEAM123456",
            expirationDate: expirationDate,
            remoteCommands: ["bolus", "meal"],
            overridePresets: [
                NightscoutPresetOverride(name: "Exercise", duration: 60, percentage: 80, target: 140),
                NightscoutPresetOverride(name: "Sick", duration: nil, percentage: 120, target: nil)
            ],
            profileEditLimits: NightscoutProfileEditLimits(
                units: .mmolL,
                basalLimits: TherapyBasalLimits(supportedRates: [0.05, 0.1, 0.15, 5], maxBasal: 2)
            ),
            scheduledSwitches: [
                Trio.ScheduledProfileSwitch(id: "s-1", profileName: "default", weekday: 2, time: 25200),
                Trio.ScheduledProfileSwitch(id: "s-2", profileName: "Sport", weekday: 7, time: 64800, paused: paused)
            ]
        )
    }

    @Test("The registration carries the fields the Nightscout profile upload sends") func mapsFields() throws {
        let fields = fields(paused: true)

        let registration = NocturneRemoteControlRegistrar.registration(from: fields)

        #expect(registration.dataSource == nil)
        #expect(registration.app == "Trio")
        #expect(registration.deviceToken == "a1b2c3")
        #expect(registration.bundleIdentifier == "org.example.Trio")
        #expect(registration.isAPNSProduction == true)
        #expect(registration.teamID == "TEAM123456")
        #expect(registration.expirationDate == fields.expirationDate)
        #expect(registration.remoteCommands == ["bolus", "meal"])
        #expect(registration.scheduledSwitchesFingerprint == fields.scheduledSwitchesFingerprint)

        let presets = try #require(registration.overridePresets)
        #expect(presets.map(\.name) == ["Exercise", "Sick"])
        #expect(presets[0].duration == 60)
        #expect(presets[0].percentage == 80)
        #expect(presets[0].target == 140)
        #expect(presets[1].duration == nil)
        #expect(presets[1].target == nil)

        let limits = try #require(registration.profileEditLimits)
        let source = fields.profileEditLimits
        #expect(limits.units == "mmol/L")
        #expect(limits.maxBasal == 2)
        #expect(limits.basalRates == [0.05, 0.1, 0.15])
        #expect(limits.basalMinimum == 0.05)
        #expect(limits.sensitivity?.min == NSDecimalNumber(decimal: source.sensitivity.min).doubleValue)
        #expect(limits.target?.max == NSDecimalNumber(decimal: source.target.max).doubleValue)
        #expect(limits.carbRatio?.step == NSDecimalNumber(decimal: source.carbRatio.step).doubleValue)
        #expect(limits.maxSegments == source.maxSegments)
        #expect(limits.segmentSeconds == source.segmentSeconds)

        let switches = try #require(registration.scheduledSwitches)
        #expect(switches.map(\.id) == ["s-1", "s-2"])
        #expect(switches.map(\.profile) == ["default", "Sport"])
        #expect(switches.map(\.weekday) == [2, 7])
        #expect(switches.map(\.time) == [25200, 64800])
        #expect(switches.map(\.paused) == [nil, true])
    }

    @Test("A switch that is not paused leaves paused out, as the Nightscout profile does") func pausedLeftOut() throws {
        let registration = NocturneRemoteControlRegistrar.registration(from: fields())

        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(registration)) as? [String: Any]
        let switches = try #require(json?["scheduledSwitches"] as? [[String: Any]])
        #expect(switches.allSatisfy { $0["paused"] == nil })
        #expect(json?["teamID"] as? String == "TEAM123456")
    }

    @Test("A registration is pending until it is sent, then only when a field changes") func pendingUntilChanged() throws {
        let registrar = NocturneRemoteControlRegistrar(defaults: try makeDefaults())
        let now = Date()

        let pending = try #require(try registrar.pending(fields(), for: site, at: now))
        registrar.markRegistered(pending, at: now)

        #expect(try registrar.pending(fields(), for: site, at: now) == nil)
        #expect(try registrar.pending(fields(deviceToken: "d4e5f6"), for: site, at: now) != nil)
        #expect(try registrar.pending(fields(paused: true), for: site, at: now) != nil)
        #expect(try registrar.pending(fields(expirationDate: nil), for: site, at: now) != nil)
    }

    @Test("An unchanged registration is sent again a day later, in case Nocturne lost it") func resentDaily() throws {
        let registrar = NocturneRemoteControlRegistrar(defaults: try makeDefaults())
        let sentAt = Date()
        registrar.markRegistered(try #require(try registrar.pending(fields(), for: site, at: sentAt)), at: sentAt)

        let interval = NocturneRemoteControlRegistrar.resendInterval
        #expect(try registrar.pending(fields(), for: site, at: sentAt.addingTimeInterval(interval - 60)) == nil)
        #expect(try registrar.pending(fields(), for: site, at: sentAt.addingTimeInterval(interval)) != nil)
        // A clock set back is not trusted to mean it was sent recently.
        #expect(try registrar.pending(fields(), for: site, at: sentAt.addingTimeInterval(-60)) != nil)
    }

    @Test("A refusal that sending again soon would not change waits for a change or the next day")
    func lastingRefusals() {
        #expect(NocturneRemoteControlRegistrar.isLasting(.http(status: 400)))
        #expect(NocturneRemoteControlRegistrar.isLasting(.notFound))
        #expect(NocturneRemoteControlRegistrar.isLasting(.forbidden))
        #expect(!NocturneRemoteControlRegistrar.isLasting(.unavailable))
        #expect(!NocturneRemoteControlRegistrar.isLasting(.transport("offline")))
        #expect(!NocturneRemoteControlRegistrar.isLasting(.unauthorized))
    }

    @Test("Another site gets the registration even when the fields are unchanged") func anotherSite() throws {
        let registrar = NocturneRemoteControlRegistrar(defaults: try makeDefaults())
        let now = Date()
        registrar.markRegistered(try #require(try registrar.pending(fields(), for: site, at: now)), at: now)

        let other = NocturneSite(url: URL(string: "https://bob.example.test")!, token: "noc_test")

        #expect(try registrar.pending(fields(), for: other, at: now) != nil)
    }
}
