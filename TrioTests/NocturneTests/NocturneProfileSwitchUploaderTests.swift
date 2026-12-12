import CoreData
import Foundation
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Profile Switch Uploader Tests", .serialized) struct NocturneProfileSwitchUploaderTests {
    let stack: CoreDataStack
    let defaults: UserDefaults
    let active: ActiveProfile
    let uploader: NocturneProfileSwitchUploader

    /// The active profile's name, as a test sets it; nil, as while the profiles cannot be
    /// loaded, sends no switch to the active profile.
    final class ActiveProfile: @unchecked Sendable {
        var name: String?
    }

    init() async throws {
        let stack = try await CoreDataStack.createForTests()
        self.stack = stack
        let active = ActiveProfile()
        self.active = active
        let defaults = try #require(UserDefaults(suiteName: "NocturneProfileSwitchUploaderTests.\(UUID().uuidString)"))
        self.defaults = defaults
        uploader = NocturneProfileSwitchUploader(
            makeContext: { stack.newTaskContext() },
            activeProfileName: { [active] in active.name },
            defaults: defaults
        )
    }

    private func insertSwitch(
        to name: String?,
        at date: Date?,
        trigger: TherapyProfileSwitch.Trigger? = .local,
        isUploadedToNS: Bool = false
    ) async throws {
        let context = stack.newTaskContext()
        try await context.perform {
            let row = TherapyProfileSwitchStored(context: context)
            row.name = name
            row.date = date
            row.trigger = trigger?.rawValue
            row.isUploadedToNS = isUploadedToNS
            try context.save()
        }
    }

    private func failure(_ status: Int) throws -> Error {
        let url = try #require(URL(string: "https://alice.example.test"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return ErrorResponse.error(status, nil, response, URLError(.badServerResponse))
    }

    @Test("A switch is pending for Nocturne without anyone setting its flag, even once uploaded to Nightscout")
    func newSwitchIsPending() async throws {
        try await insertSwitch(to: "Sport", at: Date(), isUploadedToNS: true)

        #expect(try await uploader.pending().count == 1)
    }

    @Test("A switch goes up as an effective switch keyed on its time") func mapsSwitch() async throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try await insertSwitch(to: "Sport", at: date, trigger: .local)

        let request = try #require(try await uploader.pending().first?.request)

        #expect(request.timestamp == date)
        #expect(request.utcOffset == NocturneRecord.utcOffset(at: date))
        #expect(request.app == "Trio")
        #expect(request.dataSource == "trio")
        #expect(request.syncIdentifier == "profile-switch:1800000000000")
        #expect(request.phase == .effective)
        #expect(request.baseProfileName == "Sport")
        #expect(request.notes == nil)
        #expect(request.enteredBy == "Trio")
        // Left to Nocturne: the whole profile, from now on, on the device it attributes.
        #expect(request.percentage == nil)
        #expect(request.timeshiftHours == nil)
        #expect(request.durationMinutes == nil)
        #expect(request.patientDeviceId == nil)
    }

    @Test("A switch to Default names the profile by its store key, as the profile upload does")
    func defaultProfileUsesStoreKey() {
        let request = NocturneProfileSwitchUploader.request(to: TrioTherapyProfile.defaultName, at: Date(), trigger: nil)

        #expect(request.baseProfileName == TrioTherapyProfile.defaultStoreKey)
    }

    @Test("A remote or scheduled switch carries the note Nightscout gets") func notesFromTrigger() {
        let date = Date()

        #expect(NocturneProfileSwitchUploader.request(to: "Sport", at: date, trigger: .remote).notes == "Remote")
        #expect(NocturneProfileSwitchUploader.request(to: "Sport", at: date, trigger: .scheduled).notes == "Scheduled")
        #expect(NocturneProfileSwitchUploader.request(to: "Sport", at: date, trigger: nil).notes == nil)
    }

    @Test("Switches go up one at a time, oldest first, and are then no longer pending") func uploadsOldestFirst() async throws {
        let now = Date()
        try await insertSwitch(to: "Night", at: now)
        try await insertSwitch(to: "Sport", at: now.addingTimeInterval(-3600))

        var sent: [String] = []
        let count = try await uploader.upload { sent.append($0.baseProfileName ?? "") }

        #expect(count == 2)
        #expect(sent == ["Sport", "Night"])
        #expect(try await uploader.pending().isEmpty)
    }

    @Test("A switch Nocturne refuses for good is not sent again, and the later ones still go up", arguments: [409, 400])
    func refusalIsMarkedUploaded(status: Int) async throws {
        let now = Date()
        try await insertSwitch(to: "Sport", at: now.addingTimeInterval(-3600))
        try await insertSwitch(to: "Night", at: now)

        let refusal = try failure(status)
        var sent: [String] = []
        let count = try await uploader.upload { request in
            if request.baseProfileName == "Sport" { throw refusal }
            sent.append(request.baseProfileName ?? "")
        }

        #expect(count == 1)
        #expect(sent == ["Night"])
        #expect(try await uploader.pending().isEmpty)
    }

    @Test("A failed upload keeps that switch and the later ones pending") func failureStopsTheRun() async throws {
        let now = Date()
        try await insertSwitch(to: "Sport", at: now.addingTimeInterval(-7200))
        try await insertSwitch(to: "Night", at: now.addingTimeInterval(-3600))
        try await insertSwitch(to: "Work", at: now)

        let unavailable = try failure(503)
        var attempts = 0
        do {
            _ = try await uploader.upload { request in
                attempts += 1
                if request.baseProfileName == "Night" { throw unavailable }
            }
            Issue.record("The run did not fail")
        } catch {
            #expect(NocturneError(error) == .unavailable)
        }

        #expect(attempts == 2)
        #expect(try await uploader.pending().compactMap(\.request?.baseProfileName) == ["Night", "Work"])
    }

    @Test("A switch without a name or time is marked uploaded without being sent, and the others go up")
    func unusableRow() async throws {
        let now = Date()
        try await insertSwitch(to: "Sport", at: now.addingTimeInterval(-7200))
        try await insertSwitch(to: nil, at: now.addingTimeInterval(-3600))
        try await insertSwitch(to: "Night", at: nil)
        try await insertSwitch(to: "Work", at: now)

        var sent: [String] = []
        let count = try await uploader.upload { sent.append($0.baseProfileName ?? "") }

        #expect(count == 2)
        #expect(sent.sorted() == ["Sport", "Work"])
        #expect(try await uploader.pending().isEmpty)
    }

    @Test("Renaming the active profile sends a switch to it under its new name, once") func renamedActiveProfile() async throws {
        let switchDate = Date().addingTimeInterval(-3600)
        try await insertSwitch(to: "Sport", at: switchDate)
        active.name = "Sport"
        _ = try await uploader.upload { _ in }

        active.name = "Running"
        let now = Date()
        var sent: [UpsertProfileActivationRequest] = []
        let count = try await uploader.upload(at: now) { sent.append($0) }

        #expect(count == 1)
        let request = try #require(sent.first)
        #expect(request.baseProfileName == "Running")
        #expect(request.timestamp == now)
        #expect(request.phase == .effective)
        #expect(request.syncIdentifier == "profile-switch:\(Int64((now.timeIntervalSince1970 * 1000).rounded()))")

        var sentAgain = 0
        _ = try await uploader.upload { _ in sentAgain += 1 }
        #expect(sentAgain == 0)
    }

    @Test("The active profile named as Default is the default store key, so no switch goes up for it")
    func activeDefaultMatchesStoreKey() async throws {
        try await insertSwitch(to: "Default", at: Date())
        active.name = "Default"

        var sent = 0
        _ = try await uploader.upload { _ in sent += 1 }

        #expect(sent == 1)
        #expect(try await uploader.switchToActiveProfile(at: Date()) == nil)
    }

    @Test("No switch to the active profile follows one the user deleted in Nocturne")
    func deletedSwitchStaysDeleted() async throws {
        try await insertSwitch(to: "Sport", at: Date().addingTimeInterval(-7200))
        active.name = "Sport"
        _ = try await uploader.upload { _ in }
        try await insertSwitch(to: "Night", at: Date().addingTimeInterval(-3600))
        active.name = "Night"

        let conflict = try failure(409)
        var sent = 0
        _ = try await uploader.upload { _ in
            sent += 1
            throw conflict
        }

        #expect(sent == 1)
        #expect(try await uploader.switchToActiveProfile(at: Date()) == nil)
    }

    @Test("No switch to the active profile goes up while the newest sent is dated later, after a clock change")
    func newestInTheFuture() async throws {
        let now = Date()
        try await insertSwitch(to: "Sport", at: now.addingTimeInterval(3600))
        active.name = "Sport"
        _ = try await uploader.upload { _ in }
        active.name = "Running"

        #expect(try await uploader.switchToActiveProfile(at: now) == nil)
        #expect(try await uploader.switchToActiveProfile(at: now.addingTimeInterval(7200)) != nil)
    }

    @Test("No switch to the active profile goes up before Nocturne holds any of Trio's switches")
    func nothingBeforeFirstSwitch() async throws {
        active.name = "Sport"

        #expect(try await uploader.switchToActiveProfile(at: Date()) == nil)
    }

    @Test("No switch to the active profile goes up while a switch is pending") func waitsForPendingSwitch() async throws {
        try await insertSwitch(to: "Sport", at: Date().addingTimeInterval(-3600))
        active.name = "Sport"
        _ = try await uploader.upload { _ in }
        try await insertSwitch(to: "Night", at: Date())
        active.name = "Night"

        #expect(try await uploader.switchToActiveProfile(at: Date()) == nil)
    }
}
