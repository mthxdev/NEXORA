import XCTest

@MainActor
final class NexoraSessionUITests: XCTestCase {
    func testSessionPersistsAcrossRelaunchAndHistoryShowsActiveDuration() throws {
        let app = XCUIApplication()
        app.launch()

        let muscuLogTab = app.buttons["MuscuLog"]
        XCTAssertTrue(muscuLogTab.waitForExistence(timeout: 20))
        muscuLogTab.tap()

        let startButton = app.buttons.matching(
            NSPredicate(format: "label == %@", "Démarrer la séance")
        ).firstMatch
        XCTAssertTrue(startButton.waitForExistence(timeout: 10))
        startButton.tap()

        let activeDuration = app.staticTexts["workout.activeDuration"]
        XCTAssertTrue(activeDuration.waitForExistence(timeout: 10))

        let addExercise = app.buttons["workout.addExercise"].firstMatch
        XCTAssertTrue(addExercise.waitForExistence(timeout: 10))
        addExercise.tap()
        let exerciseNameField = app.textFields["Nom de l'exercice"]
        XCTAssertTrue(exerciseNameField.waitForExistence(timeout: 5))
        exerciseNameField.tap()
        exerciseNameField.typeText("CI Integration Pull")
        app.buttons["Ajouter"].tap()
        XCTAssertTrue(app.staticTexts["CI Integration Pull"].waitForExistence(timeout: 10))

        let addSet = app.buttons.matching(
            NSPredicate(format: "label == %@", "Ajouter une série")
        ).firstMatch
        XCTAssertTrue(addSet.waitForExistence(timeout: 10))
        addSet.tap()

        let weightField = app.textFields.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "workout.set.weight.")
        ).firstMatch
        XCTAssertTrue(weightField.waitForExistence(timeout: 5))
        weightField.tap()
        weightField.typeText("42.5")

        let repsField = app.textFields.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "workout.set.reps.")
        ).firstMatch
        XCTAssertTrue(repsField.waitForExistence(timeout: 5))
        repsField.tap()
        repsField.typeText("8")

        app.staticTexts["CI Integration Pull"].tap()
        let pauseResumeButton = app.buttons["workout.pauseResume"]
        XCTAssertTrue(pauseResumeButton.waitForExistence(timeout: 5))
        pauseResumeButton.tap()
        XCTAssertTrue(pauseResumeButton.label.contains("Reprendre"))
        let pausedDurationText = activeDuration.label

        app.terminate()
        app.launch()

        let relaunchedMuscuLogTab = app.buttons["MuscuLog"]
        XCTAssertTrue(relaunchedMuscuLogTab.waitForExistence(timeout: 20))
        relaunchedMuscuLogTab.tap()

        let resumeWorkout = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Reprendre")
        ).firstMatch
        XCTAssertTrue(resumeWorkout.waitForExistence(timeout: 20))
        resumeWorkout.tap()

        let resumedPauseButton = app.buttons["workout.pauseResume"]
        XCTAssertTrue(resumedPauseButton.waitForExistence(timeout: 10))
        XCTAssertTrue(resumedPauseButton.label.contains("Reprendre"))
        XCTAssertEqual(activeDuration.label, pausedDurationText)
        XCTAssertTrue(app.staticTexts["CI Integration Pull"].waitForExistence(timeout: 10))

        let recoveredWeightField = app.textFields.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "workout.set.weight.")
        ).firstMatch
        XCTAssertTrue(recoveredWeightField.waitForExistence(timeout: 5))
        XCTAssertEqual(recoveredWeightField.value as? String, "42.5")
        let recoveredRepsField = app.textFields.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "workout.set.reps.")
        ).firstMatch
        XCTAssertEqual(recoveredRepsField.value as? String, "8")

        resumedPauseButton.tap()
        let activeDurationChanged = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label != %@", pausedDurationText),
            object: activeDuration
        )
        XCTAssertEqual(XCTWaiter.wait(for: [activeDurationChanged], timeout: 10), .completed)

        let finishButton = app.buttons["workout.finish"]
        XCTAssertTrue(finishButton.waitForExistence(timeout: 5))
        finishButton.tap()

        let historySegment = app.buttons["Historique"]
        XCTAssertTrue(historySegment.waitForExistence(timeout: 10))
        historySegment.tap()
        let finishedWorkoutRow = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Upper S1")
        )
        XCTAssertEqual(finishedWorkoutRow.count, 1)
        finishedWorkoutRow.firstMatch.tap()

        let historyDuration = app.staticTexts["workout.history.activeDuration"]
        XCTAssertTrue(historyDuration.waitForExistence(timeout: 10))
        XCTAssertNotEqual(historyDuration.label, "Non enregistrée")
        XCTAssertTrue(app.staticTexts["Durée totale"].waitForExistence(timeout: 5))
    }
}
