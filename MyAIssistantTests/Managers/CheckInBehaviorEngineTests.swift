import XCTest
import SwiftData
@testable import MyAIssistant

/// Covers `CheckInBehaviorEngine` — the adaptive check-in scheduler that
/// recalculates per-window completion stats and proposes disable /
/// adjust-time / add-window suggestions. It had no tests, and could not be
/// tested until `TestModelContainer` registered `CheckInPreference`,
/// `CheckInBehavior` and `CheckInSuggestion` (same PR).
///
/// All dates are built relative to "today at local midnight" the same way the
/// engine does, so the rolling 14-day window lines up with production logic.
@MainActor
final class CheckInBehaviorEngineTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private var sut: CheckInBehaviorEngine!
    private let calendar = Calendar.current

    /// `applySuggestion` (via `syncWidgetData`) writes the real App Group
    /// `enabledCheckInWindows` key, which the in-memory SwiftData container
    /// does not isolate. Snapshot it in setUp and restore it in tearDown so
    /// test preferences never leak into the simulator's widget data.
    private static let widgetWindowsKey = "enabledCheckInWindows"
    private var appGroupDefaults: UserDefaults?
    private var savedWidgetWindows: Any?

    override func setUp() async throws {
        appGroupDefaults = UserDefaults(suiteName: AppConstants.appGroupID)
        savedWidgetWindows = appGroupDefaults?.object(forKey: Self.widgetWindowsKey)
        container = try TestModelContainer.create()
        context = container.mainContext
        sut = CheckInBehaviorEngine(modelContext: context)
    }

    override func tearDown() async throws {
        sut = nil
        context = nil
        container = nil
        if let savedWidgetWindows {
            appGroupDefaults?.set(savedWidgetWindows, forKey: Self.widgetWindowsKey)
        } else {
            appGroupDefaults?.removeObject(forKey: Self.widgetWindowsKey)
        }
        appGroupDefaults = nil
        savedWidgetWindows = nil
    }

    // MARK: - Helpers

    /// Inserts a preference. By default it also inserts a `CheckInBehavior`
    /// row last calculated *yesterday*. A brand-new behavior row created by
    /// the engine is stamped `lastCalculatedDate = Date()` and is skipped
    /// that same day (see `testFirstRunCreatesBehaviorButDefersCalculationToNextDay`),
    /// so without a stale row `recalculateIfNeeded()` would compute nothing.
    @discardableResult
    private func addPreference(_ time: CheckInTime, hour: Int? = nil, minute: Int = 0, enabled: Bool = true,
                               seedStaleBehavior: Bool = true) throws -> CheckInPreference {
        let pref = CheckInPreference(
            windowRaw: time.rawValue,
            isEnabled: enabled,
            customHour: hour ?? time.hour,
            customMinute: minute
        )
        context.insert(pref)
        if seedStaleBehavior {
            context.insert(CheckInBehavior(
                windowRaw: time.rawValue,
                lastCalculatedDate: calendar.date(byAdding: .day, value: -1, to: Date())!
            ))
        }
        try context.save()
        return pref
    }

    /// Completed check-in `daysAgo` days before today, at hour:minute local.
    private func addCompletedRecord(_ time: CheckInTime, daysAgo: Int, hour: Int, minute: Int = 0) throws {
        let today = calendar.startOfDay(for: Date())
        let day = calendar.date(byAdding: .day, value: -daysAgo, to: today)!
        let date = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)!
        context.insert(CheckInRecord(timeSlot: time, date: date, completed: true))
        try context.save()
    }

    private func behavior(for time: CheckInTime) throws -> CheckInBehavior? {
        let raw = time.rawValue
        return try context.fetch(FetchDescriptor<CheckInBehavior>(predicate: #Predicate { $0.windowRaw == raw })).first
    }

    private func suggestions(status: SuggestionStatus? = nil) throws -> [CheckInSuggestion] {
        let all = try context.fetch(FetchDescriptor<CheckInSuggestion>())
        guard let status else { return all }
        return all.filter { $0.status == status }
    }

    // MARK: - Seeding

    func testSeedInsertsOneDefaultPreferencePerWindow() throws {
        sut.seedDefaultPreferencesIfNeeded()

        let prefs = sut.allPreferences()
        XCTAssertEqual(prefs.count, CheckInTime.allCases.count)
        XCTAssertEqual(Set(prefs.map(\.windowRaw)), Set(CheckInTime.allCases.map(\.rawValue)))
        for pref in prefs {
            XCTAssertEqual(pref.customHour, pref.checkInTime?.hour)
            XCTAssertTrue(pref.isEnabled)
            XCTAssertTrue(pref.isSystemGenerated)
        }
    }

    func testSeedIsIdempotent() {
        sut.seedDefaultPreferencesIfNeeded()
        sut.seedDefaultPreferencesIfNeeded()
        XCTAssertEqual(sut.allPreferences().count, CheckInTime.allCases.count)
    }

    func testSeedDoesNothingWhenUserAlreadyHasPreferences() throws {
        try addPreference(.night)
        sut.seedDefaultPreferencesIfNeeded()
        XCTAssertEqual(sut.allPreferences().map(\.windowRaw), [CheckInTime.night.rawValue])
    }

    // MARK: - Preference queries

    func testActivePreferencesExcludesDisabledAndSortsByHour() throws {
        try addPreference(.night)
        try addPreference(.morning)
        try addPreference(.midday, enabled: false)

        XCTAssertEqual(sut.activePreferences().map(\.windowRaw),
                       [CheckInTime.morning.rawValue, CheckInTime.night.rawValue])
        XCTAssertEqual(sut.allPreferences().count, 3)
    }

    // MARK: - Recalculation

    func testRecalculateWithNoPreferencesIsNoOp() throws {
        sut.recalculateIfNeeded()
        XCTAssertTrue(try context.fetch(FetchDescriptor<CheckInBehavior>()).isEmpty)
        XCTAssertTrue(sut.windowInsights.isEmpty)
        XCTAssertNil(sut.activeSuggestion)
    }

    func testRecalculateComputesStatsAndQuietlyAdjustsSmallDrift() throws {
        let pref = try addPreference(.morning) // scheduled 8:00
        for daysAgo in 1...7 {
            try addCompletedRecord(.morning, daysAgo: daysAgo, hour: 8, minute: 30)
        }

        sut.recalculateIfNeeded()

        let b = try XCTUnwrap(behavior(for: .morning))
        XCTAssertEqual(b.totalCompleted, 7)
        XCTAssertEqual(b.totalOpportunities, AppConstants.behaviorWindowDays)
        XCTAssertEqual(b.completionRate, 7.0 / Double(AppConstants.behaviorWindowDays), accuracy: 0.0001)
        XCTAssertEqual(b.averageCompletionHour, 8)
        XCTAssertEqual(b.averageCompletionMinute, 30)
        XCTAssertEqual(b.consecutiveSkips, 0, "completed yesterday → no skips")
        XCTAssertNotNil(b.lastCompletedDate)
        XCTAssertTrue(calendar.isDateInToday(b.lastCalculatedDate))

        // 30-min drift is within [timeDriftThreshold, quietAdjustMax] → quiet move, no prompt.
        XCTAssertEqual(pref.customHour, 8)
        XCTAssertEqual(pref.customMinute, 30)
        XCTAssertTrue(try suggestions().isEmpty)

        XCTAssertEqual(sut.windowInsights.count, 1)
        XCTAssertEqual(sut.windowInsights.first?.completionPercentage, 50)
    }

    func testRecalculateIgnoresRecordsOutsideRollingWindowAndOtherSlots() throws {
        try addPreference(.morning)
        try addCompletedRecord(.morning, daysAgo: 2, hour: 8)
        try addCompletedRecord(.morning, daysAgo: AppConstants.behaviorWindowDays + 3, hour: 8) // too old
        try addCompletedRecord(.night, daysAgo: 1, hour: 22) // other window
        context.insert(CheckInRecord(timeSlot: .morning, date: calendar.date(byAdding: .day, value: -1, to: Date())!, completed: false)) // not completed
        try context.save()

        sut.recalculateIfNeeded()

        let b = try XCTUnwrap(behavior(for: .morning))
        XCTAssertEqual(b.totalCompleted, 1)
        XCTAssertEqual(b.consecutiveSkips, 1, "yesterday missed, 2 days ago completed")
    }

    func testConsecutiveSkipsCountBackFromYesterdayToLastCompletion() throws {
        try addPreference(.morning)
        try addCompletedRecord(.morning, daysAgo: 5, hour: 8)
        try addCompletedRecord(.morning, daysAgo: 6, hour: 8)

        sut.recalculateIfNeeded()

        let b = try XCTUnwrap(behavior(for: .morning))
        XCTAssertEqual(b.consecutiveSkips, 4)
        // Low rate (2/14) but skips < window → disable needs BOTH, so no suggestion.
        XCTAssertLessThan(b.completionRate, AppConstants.disableThreshold)
        XCTAssertTrue(try suggestions().isEmpty)
    }

    /// Pins current behaviour: `fetchOrCreateBehavior` stamps a new row
    /// `lastCalculatedDate = Date()`, so the first recalculation the day a
    /// window's row is created is a no-op. Stats only appear the next day.
    /// If that changes deliberately, update this test.
    func testFirstRunCreatesBehaviorButDefersCalculationToNextDay() throws {
        try addPreference(.morning, seedStaleBehavior: false)
        try addCompletedRecord(.morning, daysAgo: 1, hour: 8)

        sut.recalculateIfNeeded()

        let b = try XCTUnwrap(behavior(for: .morning), "engine should create the behavior row")
        XCTAssertEqual(b.totalCompleted, 0)
        XCTAssertEqual(b.consecutiveSkips, 0)
        XCTAssertTrue(try suggestions().isEmpty, "no suggestion on the first day")
    }

    func testRecalculateSkipsWindowAlreadyCalculatedToday() throws {
        try addPreference(.morning, seedStaleBehavior: false)
        let existing = CheckInBehavior(windowRaw: CheckInTime.morning.rawValue, totalCompleted: 99, lastCalculatedDate: Date())
        context.insert(existing)
        try context.save()
        try addCompletedRecord(.morning, daysAgo: 1, hour: 8)

        sut.recalculateIfNeeded()

        XCTAssertEqual(try behavior(for: .morning)?.totalCompleted, 99)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CheckInBehavior>()), 1, "must reuse, not duplicate, the behavior row")
    }

    func testRecalculateRunsAgainWhenLastCalculatedYesterday() throws {
        try addPreference(.morning, seedStaleBehavior: false)
        let stale = CheckInBehavior(
            windowRaw: CheckInTime.morning.rawValue,
            totalCompleted: 99,
            lastCalculatedDate: calendar.date(byAdding: .day, value: -1, to: Date())!
        )
        context.insert(stale)
        try context.save()
        try addCompletedRecord(.morning, daysAgo: 1, hour: 8)

        sut.recalculateIfNeeded()

        XCTAssertEqual(try behavior(for: .morning)?.totalCompleted, 1)
    }

    // MARK: - Suggestion generation

    func testNeverCompletedWindowProducesDisableSuggestion() throws {
        try addPreference(.morning)

        sut.recalculateIfNeeded()

        let b = try XCTUnwrap(behavior(for: .morning))
        XCTAssertEqual(b.consecutiveSkips, AppConstants.behaviorWindowDays)
        let pending = try suggestions(status: .pending)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.type, .disableWindow)
        XCTAssertEqual(pending.first?.targetWindowRaw, CheckInTime.morning.rawValue)
        XCTAssertEqual(sut.activeSuggestion?.id, pending.first?.id)
    }

    func testDisabledWindowGetsNoSuggestionOrRecalculation() throws {
        try addPreference(.morning, enabled: false)

        sut.recalculateIfNeeded()

        XCTAssertTrue(try suggestions().isEmpty)
        XCTAssertNil(sut.activeSuggestion)
    }

    func testLargeDriftProducesAdjustTimeSuggestionWithoutMovingPreference() throws {
        let pref = try addPreference(.morning) // 8:00
        for daysAgo in 1...6 {
            try addCompletedRecord(.morning, daysAgo: daysAgo, hour: 10)
        }

        sut.recalculateIfNeeded()

        let pending = try suggestions(status: .pending)
        XCTAssertEqual(pending.count, 1)
        let s = try XCTUnwrap(pending.first)
        XCTAssertEqual(s.type, .adjustTime)
        XCTAssertEqual(s.targetWindowRaw, CheckInTime.morning.rawValue)
        XCTAssertEqual(s.suggestedHour, 10)
        XCTAssertEqual(s.suggestedMinute, 0)
        XCTAssertEqual(pref.customHour, 8, "large drift asks first; it must not silently move the window")
    }

    func testDriftNeedsAtLeastFiveCompletions() throws {
        let pref = try addPreference(.morning)
        for daysAgo in 1...4 {
            try addCompletedRecord(.morning, daysAgo: daysAgo, hour: 10)
        }

        sut.recalculateIfNeeded()

        XCTAssertTrue(try suggestions().isEmpty)
        XCTAssertEqual(pref.customHour, 8)
    }

    func testQuietAdjustSkippedWhenItWouldCollideWithAnotherWindow() throws {
        let morning = try addPreference(.morning) // 8:00, users actually check in 8:20
        try addPreference(.midday, hour: 8, minute: 40) // 20 min from 8:20 → conflict
        for daysAgo in 1...6 {
            try addCompletedRecord(.morning, daysAgo: daysAgo, hour: 8, minute: 20)
            try addCompletedRecord(.midday, daysAgo: daysAgo, hour: 8, minute: 40)
        }

        sut.recalculateIfNeeded()

        XCTAssertEqual(morning.customHour, 8)
        XCTAssertEqual(morning.customMinute, 0)
        XCTAssertTrue(try suggestions().isEmpty)
    }

    func testExistingPendingSuggestionBlocksNewOnesAndBecomesActive() throws {
        try addPreference(.morning) // would otherwise yield a disable suggestion
        let existing = CheckInSuggestion(type: .addWindow, reason: "existing", suggestedHour: 15)
        context.insert(existing)
        try context.save()

        sut.recalculateIfNeeded()

        XCTAssertEqual(try suggestions().count, 1)
        XCTAssertEqual(sut.activeSuggestion?.id, existing.id)
    }

    func testDismissedSuggestionInCooldownIsNotReissued() throws {
        try addPreference(.morning)
        let dismissed = CheckInSuggestion(
            type: .disableWindow,
            targetWindowRaw: CheckInTime.morning.rawValue,
            reason: "old",
            status: .dismissed,
            dismissedUntil: calendar.date(byAdding: .day, value: 10, to: Date())
        )
        context.insert(dismissed)
        try context.save()

        sut.recalculateIfNeeded()

        XCTAssertTrue(try suggestions(status: .pending).isEmpty)
        XCTAssertNil(sut.activeSuggestion)
    }

    func testDismissedSuggestionPastCooldownIsReissued() throws {
        try addPreference(.morning)
        context.insert(CheckInSuggestion(
            type: .disableWindow,
            targetWindowRaw: CheckInTime.morning.rawValue,
            reason: "old",
            status: .dismissed,
            dismissedUntil: calendar.date(byAdding: .day, value: -1, to: Date())
        ))
        try context.save()

        sut.recalculateIfNeeded()

        XCTAssertEqual(try suggestions(status: .pending).first?.type, .disableWindow)
    }

    func testOrganicClusterAwayFromScheduledWindowsSuggestsAddWindow() throws {
        try addPreference(.morning) // 8:00, healthy and on time
        for daysAgo in 1...7 {
            try addCompletedRecord(.morning, daysAgo: daysAgo, hour: 8)
        }
        // 5 unscheduled check-ins around 3 PM (afternoon slot has no preference).
        for daysAgo in 1...AppConstants.organicClusterMinCount {
            try addCompletedRecord(.afternoon, daysAgo: daysAgo, hour: 15, minute: 10)
        }

        sut.recalculateIfNeeded()

        let pending = try suggestions(status: .pending)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.type, .addWindow)
        XCTAssertEqual(pending.first?.suggestedHour, 15)
        XCTAssertEqual(pending.first?.suggestedMinute, 0)
        XCTAssertNil(pending.first?.targetWindowRaw)
        XCTAssertEqual(sut.activeSuggestion?.type, .addWindow)
    }

    func testClusterBelowThresholdOrNearScheduledWindowIsIgnored() throws {
        try addPreference(.morning)
        for daysAgo in 1...7 {
            try addCompletedRecord(.morning, daysAgo: daysAgo, hour: 8)
        }
        // 9 AM is within 1h of the 8 AM window → not organic.
        for daysAgo in 1...6 {
            try addCompletedRecord(.midday, daysAgo: daysAgo, hour: 9)
        }
        // One short of the threshold at 3 PM.
        for daysAgo in 1..<AppConstants.organicClusterMinCount {
            try addCompletedRecord(.afternoon, daysAgo: daysAgo, hour: 15)
        }

        sut.recalculateIfNeeded()

        XCTAssertTrue(try suggestions().isEmpty)
    }

    // MARK: - Suggestion actions

    func testApplyDisableSuggestionDisablesWindow() throws {
        let pref = try addPreference(.morning)
        let s = CheckInSuggestion(type: .disableWindow, targetWindowRaw: CheckInTime.morning.rawValue, reason: "r")
        context.insert(s)

        sut.applySuggestion(s)

        XCTAssertFalse(pref.isEnabled)
        XCTAssertEqual(s.status, .accepted)
        XCTAssertNil(sut.activeSuggestion)
    }

    func testApplyAdjustTimeSuggestionMovesWindow() throws {
        let pref = try addPreference(.morning)
        let s = CheckInSuggestion(type: .adjustTime, targetWindowRaw: CheckInTime.morning.rawValue,
                                  reason: "r", suggestedHour: 9, suggestedMinute: 45)
        context.insert(s)

        sut.applySuggestion(s)

        XCTAssertEqual(pref.customHour, 9)
        XCTAssertEqual(pref.customMinute, 45)
        XCTAssertEqual(s.status, .accepted)
    }

    func testApplyAddWindowSuggestionCreatesUserPreference() throws {
        try addPreference(.morning)
        let s = CheckInSuggestion(type: .addWindow, reason: "r", suggestedHour: 15, suggestedMinute: 0)
        context.insert(s)

        sut.applySuggestion(s)

        let added = try XCTUnwrap(sut.allPreferences().first { $0.windowRaw.hasPrefix("Custom-") })
        XCTAssertEqual(added.customHour, 15)
        XCTAssertEqual(added.customMinute, 0)
        XCTAssertTrue(added.isEnabled)
        XCTAssertFalse(added.isSystemGenerated)
        XCTAssertNotNil(added.customTitle)
        XCTAssertEqual(s.status, .accepted)
    }

    func testApplySuggestionForMissingWindowOnlyMarksAccepted() throws {
        let pref = try addPreference(.morning)
        let s = CheckInSuggestion(type: .disableWindow, targetWindowRaw: "Gone", reason: "r")
        context.insert(s)

        sut.applySuggestion(s)

        XCTAssertTrue(pref.isEnabled)
        XCTAssertEqual(s.status, .accepted)
    }

    func testDismissSuggestionStartsCooldown() throws {
        let s = CheckInSuggestion(type: .disableWindow, targetWindowRaw: CheckInTime.morning.rawValue, reason: "r")
        context.insert(s)
        let before = Date()

        sut.dismissSuggestion(s)

        XCTAssertEqual(s.status, .dismissed)
        XCTAssertTrue(s.isDismissedAndCoolingDown)
        let until = try XCTUnwrap(s.dismissedUntil)
        let expected = calendar.date(byAdding: .day, value: AppConstants.suggestionCooldownDays, to: before)!
        XCTAssertEqual(until.timeIntervalSince(expected), 0, accuracy: 60)
        XCTAssertNil(sut.activeSuggestion)
    }

    // MARK: - recordCompletion

    func testRecordCompletionFirstTimeUsesCurrentTime() throws {
        let before = Date()
        sut.recordCompletion(window: .night)
        let after = Date()

        let b = try XCTUnwrap(behavior(for: .night))
        XCTAssertEqual(b.totalCompleted, 1)
        XCTAssertEqual(b.consecutiveSkips, 0)
        XCTAssertNotNil(b.lastCompletedDate)
        let minutes = b.averageCompletionHour * 60 + b.averageCompletionMinute
        let lo = calendar.component(.hour, from: before) * 60 + calendar.component(.minute, from: before)
        let hi = calendar.component(.hour, from: after) * 60 + calendar.component(.minute, from: after)
        XCTAssertTrue(minutes == lo || minutes == hi, "average should be the completion time")
    }

    func testRecordCompletionBlendsIntoRunningAverageAndResetsSkips() throws {
        context.insert(CheckInBehavior(
            windowRaw: CheckInTime.morning.rawValue,
            averageCompletionHour: 10,
            averageCompletionMinute: 0,
            consecutiveSkips: 5,
            totalCompleted: 3
        ))
        try context.save()
        let now = Date()
        let nowMinutes = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)

        sut.recordCompletion(window: .morning)

        let b = try XCTUnwrap(behavior(for: .morning))
        XCTAssertEqual(b.totalCompleted, 4)
        XCTAssertEqual(b.consecutiveSkips, 0)
        let expected = (600 * 3 + nowMinutes) / 4
        let actual = b.averageCompletionHour * 60 + b.averageCompletionMinute
        XCTAssertEqual(Double(actual), Double(expected), accuracy: 1, "weighted blend of 3×10:00 + now")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CheckInBehavior>()), 1)
    }
}
