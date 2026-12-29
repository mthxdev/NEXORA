import XCTest

@MainActor
final class NexoraSessionUITests: XCTestCase {
    func testSessionPersistsAcrossRelaunchAndHistoryShowsActiveDuration() throws {
        let app = XCUIApplication()
        app.launch()

        let muscuLogTab = app.buttons["MuscuLog"]
        XCTAssertTrue(muscuLogTab.waitForExistence(timeout: 20))
        muscuLogTab.tap()

        cancelPreviousUnfinishedWorkout(in: app)
        let historySegment = app.buttons["Historique"]
        XCTAssertTrue(historySegment.waitForExistence(timeout: 10))
        historySegment.tap()
        let previousFinishedCount = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Upper S1")
        ).count
        app.segmentedControls.buttons["Accueil"].tap()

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
        replaceText(in: weightField, with: "42.5")
        let weightFieldIdentifier = weightField.identifier

        let repsField = app.textFields.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "workout.set.reps.")
        ).firstMatch
        XCTAssertTrue(repsField.waitForExistence(timeout: 5))
        replaceText(in: repsField, with: "8")
        let repsFieldIdentifier = repsField.identifier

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

        let recoveredWeightField = app.textFields[weightFieldIdentifier]
        XCTAssertTrue(recoveredWeightField.waitForExistence(timeout: 5))
        XCTAssertEqual(recoveredWeightField.value as? String, "42.5")
        let recoveredRepsField = app.textFields[repsFieldIdentifier]
        XCTAssertTrue(recoveredRepsField.waitForExistence(timeout: 5))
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

        let historyAfterFinish = app.buttons["Historique"]
        XCTAssertTrue(historyAfterFinish.waitForExistence(timeout: 10))
        historyAfterFinish.tap()
        let finishedWorkoutRow = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Upper S1")
        )
        XCTAssertEqual(finishedWorkoutRow.count, previousFinishedCount + 1)
        finishedWorkoutRow.firstMatch.tap()

        let historyDuration = app.staticTexts["workout.history.activeDuration"]
        XCTAssertTrue(historyDuration.waitForExistence(timeout: 10))
        XCTAssertNotEqual(historyDuration.label, "Non enregistrée")
        XCTAssertTrue(app.staticTexts["Durée totale"].waitForExistence(timeout: 5))
    }

    private func cancelPreviousUnfinishedWorkout(in app: XCUIApplication) {
        let resumeWorkout = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Reprendre")
        ).firstMatch
        guard resumeWorkout.waitForExistence(timeout: 3) else { return }

        resumeWorkout.tap()
        let cancelButton = app.buttons["Annuler"]
        XCTAssertTrue(cancelButton.waitForExistence(timeout: 10))
        cancelButton.tap()
        let deleteButton = app.alerts["Annuler la séance ?"].buttons["Supprimer et quitter"]
        XCTAssertTrue(deleteButton.waitForExistence(timeout: 5))
        deleteButton.tap()
    }

    private func replaceText(in field: XCUIElement, with value: String) {
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        let currentValue = field.value as? String ?? ""
        if !currentValue.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: currentValue.count))
        }
        field.typeText(value)
    }
}
