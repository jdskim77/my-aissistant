import XCTest
import SwiftData
@testable import MyAIssistant

/// `TestModelContainer` used to hand-list 16 of the 19 `SchemaV1` models, so
/// anything touching `CheckInPreference` / `CheckInBehavior` /
/// `CheckInSuggestion` could not be exercised under test. This guards parity
/// with `SchemaV1.models` so the next new @Model can't silently drift out.
@MainActor
final class TestModelContainerTests: XCTestCase {

    func testRegistersEverySchemaV1Model() throws {
        let container = try TestModelContainer.create()
        let registered = Set(container.schema.entities.map(\.name))
        let expected = Set(Schema(SchemaV1.models).entities.map(\.name))

        XCTAssertEqual(expected.count, SchemaV1.models.count)
        XCTAssertEqual(registered.subtracting(expected), [], "TestModelContainer registers models not in SchemaV1")
        XCTAssertEqual(expected.subtracting(registered), [], "SchemaV1 models missing from TestModelContainer")
    }

    func testPreviouslyMissingModelsRoundTrip() throws {
        let container = try TestModelContainer.create()
        let context = container.mainContext

        context.insert(CheckInPreference(windowRaw: CheckInTime.morning.rawValue, customHour: 8))
        context.insert(CheckInBehavior(windowRaw: CheckInTime.morning.rawValue))
        context.insert(CheckInSuggestion(type: .addWindow, reason: "r", suggestedHour: 15))
        try context.save()

        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CheckInPreference>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CheckInBehavior>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CheckInSuggestion>()), 1)
    }
}
