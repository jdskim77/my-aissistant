import XCTest
@testable import MyAIssistant

final class AIPromptBuilderTests: XCTestCase {

    // MARK: - Chat System Prompt

    func testChatSystemPromptContainsSchedule() {
        let prompt = AIPromptBuilder.chatSystemPrompt(
            scheduleSummary: "○ Feb 16: Team meeting [High] (Work)",
            completionRate: 75,
            streak: 3
        )

        XCTAssertTrue(prompt.contains("Team meeting"))
        XCTAssertTrue(prompt.contains("75%"))
        XCTAssertTrue(prompt.contains("3-day streak"))
    }

    func testChatSystemPromptEmptySchedule() {
        let prompt = AIPromptBuilder.chatSystemPrompt(
            scheduleSummary: "",
            completionRate: 0,
            streak: 0
        )

        XCTAssertTrue(prompt.contains("No tasks yet."))
    }

    func testChatSystemPromptContainsDate() {
        let prompt = AIPromptBuilder.chatSystemPrompt(
            scheduleSummary: "test",
            completionRate: 50,
            streak: 1
        )

        // Should contain today's formatted date
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy"
        let year = formatter.string(from: Date())
        XCTAssertTrue(prompt.contains(year))
    }

    // MARK: - Check-in Prompt

    func testCheckInPromptContainsTimeSlot() {
        let prompt = AIPromptBuilder.checkInPrompt(
            timeSlot: "Morning",
            scheduleSummary: "Tasks here",
            completionRate: 60,
            streak: 2,
            mood: nil
        )

        XCTAssertTrue(prompt.contains("Morning"))
        XCTAssertTrue(prompt.contains("60%"))
        XCTAssertTrue(prompt.contains("2-day streak"))
    }

    func testCheckInPromptWithMood() {
        let prompt = AIPromptBuilder.checkInPrompt(
            timeSlot: "Afternoon",
            scheduleSummary: "",
            completionRate: 80,
            streak: 5,
            mood: 4
        )

        XCTAssertTrue(prompt.contains("4/5"))
    }

    func testCheckInPromptWithoutMood() {
        let prompt = AIPromptBuilder.checkInPrompt(
            timeSlot: "Night",
            scheduleSummary: "",
            completionRate: 80,
            streak: 5,
            mood: nil
        )

        XCTAssertFalse(prompt.contains("/5"))
    }

    // MARK: - Weekly Review Prompt

    func testWeeklyReviewPromptContainsStats() {
        let prompt = AIPromptBuilder.weeklyReviewPrompt(
            weekSummary: "Task 1 (done)\nTask 2 (pending)",
            averageMood: 3.8,
            totalTasks: 10,
            completedTasks: 7,
            streak: 4
        )

        XCTAssertTrue(prompt.contains("7/10"))
        XCTAssertTrue(prompt.contains("4 days"))
        XCTAssertTrue(prompt.contains("3.8"))
        XCTAssertTrue(prompt.contains("Task 1"))
    }

    func testWeeklyReviewPromptWithoutMood() {
        let prompt = AIPromptBuilder.weeklyReviewPrompt(
            weekSummary: "",
            averageMood: nil,
            totalTasks: 0,
            completedTasks: 0,
            streak: 0
        )

        XCTAssertFalse(prompt.contains("Average mood"))
        XCTAssertTrue(prompt.contains("No tasks recorded."))
    }

    func testWeeklyReviewPromptContainsStructure() {
        let prompt = AIPromptBuilder.weeklyReviewPrompt(
            weekSummary: "test",
            averageMood: 4.0,
            totalTasks: 5,
            completedTasks: 3,
            streak: 2
        )

        // Should contain structural instructions. Commit 688a281 (Life
        // Compass phase 1) reworded bullet #2 from "pattern" to "life
        // balance across dimensions" — this test still asserted the old
        // wording and never caught up, so it failed against correct,
        // intentional prompt copy. Assert the current structural anchors.
        XCTAssertTrue(prompt.contains("life balance"))
        XCTAssertTrue(prompt.contains("suggestion"))
        XCTAssertTrue(prompt.contains("150 words"))
    }

    // MARK: - Evening Reflection Prompt (Evening Flow redesign)

    func test_eveningReflectionPrompt_includesRatings() {
        let prompt = AIPromptBuilder.eveningReflectionPrompt(
            ratings: ["physical": 4, "mental": 3],
            energyRating: 2
        )
        XCTAssertTrue(prompt.contains("physical: 4/5"))
        XCTAssertTrue(prompt.contains("mental: 3/5"))
        XCTAssertTrue(prompt.contains("Energy: +2"))
    }

    func test_eveningReflectionPrompt_instructsOneReflectionAtMostTwoSentencesPlusQuestion() {
        let prompt = AIPromptBuilder.eveningReflectionPrompt(
            ratings: ["physical": 4],
            energyRating: nil
        )
        XCTAssertTrue(prompt.contains("ONE reflection"))
        XCTAssertTrue(prompt.contains("At most 2 sentences"))
        XCTAssertTrue(prompt.contains("one question"))
    }

    func test_eveningReflectionPrompt_neverCheerleads() {
        let prompt = AIPromptBuilder.eveningReflectionPrompt(
            ratings: ["physical": 4],
            energyRating: nil
        )
        XCTAssertTrue(prompt.contains("Never cheerlead"))
    }

    /// Product rule: a low rating must never produce celebratory wording
    /// in the instruction — no "Great job" after a low mood.
    func test_eveningReflectionPrompt_lowRating_addsGentleAcknowledgementNoCelebration() {
        let prompt = AIPromptBuilder.eveningReflectionPrompt(
            ratings: ["physical": 1, "mental": 4],
            energyRating: -2
        )
        // The prompt names "Great job" explicitly as an example of what NOT
        // to say — that's expected (it's the forbidden phrase, quoted as an
        // instruction to the model), not celebratory language itself.
        XCTAssertTrue(prompt.lowercased().contains("rated low"))
        XCTAssertTrue(prompt.contains("do NOT say things like \"Great job\""))
        XCTAssertTrue(prompt.lowercased().contains("no celebratory"))
    }

    func test_eveningReflectionPrompt_noLowRating_omitsLowRatingClause() {
        let prompt = AIPromptBuilder.eveningReflectionPrompt(
            ratings: ["physical": 4, "mental": 5],
            energyRating: 3
        )
        XCTAssertFalse(prompt.contains("rated low"))
    }

    // MARK: - Daily Recap Prompt (payload never carries check-in note text)
    //
    // Backlog "[P1] Zero test coverage on five critical paths": the recap
    // crisis-gate tests only counted classifier calls and never inspected the
    // prompt payload. These pin the payload itself: check-in note text (which
    // can hold crisis language, names or medical details) must never reach the
    // LLM prompt; only a length indicator is sent (Q3-BUG-43).

    private func recapPrompt(
        checkIns: [(slot: String, mood: Int, energy: Int, notes: String?)]
    ) -> String {
        AIPromptBuilder.dailyRecapPrompt(
            dayNumber: 10,
            currentTimeSlot: "Afternoon",
            userName: "Sam",
            userFocusPreference: nil,
            todaysCheckIns: checkIns,
            tasksCompletedToday: 2,
            tasksTotalToday: 5,
            streak: 4,
            completionRate: 70,
            balanceSummary: "",
            recentMoodTrend: "",
            previousRecapTopics: []
        )
    }

    func test_dailyRecapPrompt_crisisNoteFromEarlierCheckIn_neverInPayload() {
        // Repro shape from the audit: crisis note in the morning, benign note
        // later the same day; both rows go into the recap.
        let crisis = "I want to end it all, nobody would notice if I was gone"
        let benign = "Lunch with Priya at Zanzibar Cafe, felt better"
        let prompt = recapPrompt(checkIns: [
            (slot: "Morning", mood: 1, energy: 1, notes: crisis),
            (slot: "Afternoon", mood: 3, energy: 3, notes: benign)
        ])

        XCTAssertFalse(prompt.contains(crisis))
        XCTAssertFalse(prompt.contains(benign))
        for fragment in ["end it all", "nobody would notice", "Priya", "Zanzibar"] {
            XCTAssertFalse(prompt.contains(fragment), "note text leaked into recap prompt: \(fragment)")
        }
    }

    func test_dailyRecapPrompt_noteReplacedByLengthIndicator() {
        let note = "  slept badly  \n"   // trimmed: "slept badly" = 11 chars
        let prompt = recapPrompt(checkIns: [
            (slot: "Morning", mood: 2, energy: 4, notes: note)
        ])

        XCTAssertTrue(prompt.contains("Morning: mood 2/5, energy 4/5 — notes logged (11 chars, not included in prompt)"))
        XCTAssertFalse(prompt.contains("slept"))
    }

    func test_dailyRecapPrompt_nilOrBlankNotes_noIndicator() {
        let prompt = recapPrompt(checkIns: [
            (slot: "Morning", mood: 4, energy: 3, notes: nil),
            (slot: "Afternoon", mood: 5, energy: 2, notes: "   \n\t ")
        ])

        XCTAssertTrue(prompt.contains("Morning: mood 4/5, energy 3/5"))
        XCTAssertTrue(prompt.contains("Afternoon: mood 5/5, energy 2/5"))
        XCTAssertFalse(prompt.contains("notes logged"))
    }

    func test_dailyRecapPrompt_noCheckIns_saysSo() {
        let prompt = recapPrompt(checkIns: [])
        XCTAssertTrue(prompt.contains("No check-ins yet today."))
        XCTAssertFalse(prompt.contains("notes logged"))
    }
}
