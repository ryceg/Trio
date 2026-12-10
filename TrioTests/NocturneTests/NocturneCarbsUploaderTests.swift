import CoreData
import Foundation
import NocturneSDK
import Testing

@testable import Trio

@Suite("Nocturne Carbs Uploader Tests", .serialized) struct NocturneCarbsUploaderTests {
    let stack: CoreDataStack
    let uploader: NocturneCarbsUploader

    init() async throws {
        let stack = try await CoreDataStack.createForTests()
        self.stack = stack
        uploader = NocturneCarbsUploader(makeContext: { stack.newTaskContext() })
    }

    @discardableResult private func insertCarbs(
        _ carbs: Double,
        fat: Double = 0,
        protein: Double = 0,
        at date: Date = Date(),
        isFPU: Bool = false,
        id: UUID? = UUID()
    ) async throws -> UUID? {
        let context = stack.newTaskContext()
        try await context.perform {
            let row = CarbEntryStored(context: context)
            row.id = id
            row.date = date
            row.carbs = carbs
            row.fat = fat
            row.protein = protein
            row.isFPU = isFPU
            try context.save()
        }
        return id
    }

    @Test("A new meal is pending without anyone setting its Nocturne flag") func newMealIsPending() async throws {
        try await insertCarbs(30)

        let pending = try await uploader.pending()

        #expect(pending.objectIDs.count == 1)
        #expect(pending.carbIntakes.count == 1)
    }

    @Test("A meal becomes a carb intake keyed on its identifier") func mapsCarbIntake() async throws {
        let date = Date().addingTimeInterval(-600)
        let id = try await insertCarbs(45, fat: 12, protein: 20, at: date)

        let intake = try #require(try await uploader.pending().carbIntakes.first)

        #expect(intake.syncIdentifier == id?.uuidString)
        #expect(intake.dataSource == NocturneRecord.dataSource)
        #expect(intake.app == NocturneRecord.app)
        #expect(intake.timestamp == date)
        #expect(intake.utcOffset == NocturneRecord.utcOffset(at: date))
        #expect(intake.carbs == 45)
        #expect(intake.fatGrams == 12)
        #expect(intake.proteinGrams == 20)
    }

    @Test("A carbs-only meal sends no fat or protein") func carbsOnlyMeal() async throws {
        try await insertCarbs(25)

        let intake = try #require(try await uploader.pending().carbIntakes.first)

        #expect(intake.fatGrams == nil)
        #expect(intake.proteinGrams == nil)
    }

    @Test("A fat and protein only meal is pending with no carbs") func fatAndProteinOnlyMeal() async throws {
        try await insertCarbs(0, fat: 30, protein: 10)

        let intake = try #require(try await uploader.pending().carbIntakes.first)

        #expect(intake.carbs == 0)
        #expect(intake.fatGrams == 30)
        #expect(intake.proteinGrams == 10)
    }

    @Test("Carb equivalents are never pending") func carbEquivalentsAreNotPending() async throws {
        try await insertCarbs(10, isFPU: true)
        try await insertCarbs(10, isFPU: true)

        let pending = try await uploader.pending()

        #expect(pending.objectIDs.isEmpty)
    }

    @Test("An empty meal is not pending") func emptyMealIsNotPending() async throws {
        try await insertCarbs(0)

        #expect(try await uploader.pending().objectIDs.isEmpty)
    }

    @Test("A meal marked uploaded is no longer pending") func markedMealIsNotPending() async throws {
        try await insertCarbs(30)
        let pending = try await uploader.pending()

        try await NocturneUploadMarker.markUploaded(CarbEntryStored.self, pending.objectIDs, in: stack.newTaskContext())

        #expect(try await uploader.pending().objectIDs.isEmpty)
    }

    @Test("A meal older than a day is not pending") func oldMealIsNotPending() async throws {
        try await insertCarbs(30, at: Date().addingTimeInterval(-25 * 60 * 60))

        #expect(try await uploader.pending().objectIDs.isEmpty)
    }

    @Test("A meal without an identifier is pending but becomes no record") func mealWithoutIdentifier() async throws {
        try await insertCarbs(30, id: nil)

        let pending = try await uploader.pending()

        #expect(pending.objectIDs.count == 1)
        #expect(pending.carbIntakes.isEmpty)
    }
}
