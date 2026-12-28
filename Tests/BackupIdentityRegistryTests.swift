import XCTest
import SwiftData
@testable import Nexora

@MainActor
final class BackupIdentityRegistryTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([
            Program.self,
            WorkoutTemplate.self,
            ExerciseTemplate.self,
            CompletedWorkout.self,
            CompletedExercise.self,
            CompletedSet.self,
            MovieEntry.self,
            SeriesEntry.self,
            AnimeEntry.self,
            GameEntry.self,
            ProjectEntry.self,
            LearningEntry.self,
            FavoriteRecipe.self,
            BackupIdentityRecord.self
        ])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private func makePersistentContainer(at storeURL: URL) throws -> ModelContainer {
        let schema = Schema([
            Program.self,
            WorkoutTemplate.self,
            ExerciseTemplate.self,
            CompletedWorkout.self,
            CompletedExercise.self,
            CompletedSet.self,
            MovieEntry.self,
            SeriesEntry.self,
            AnimeEntry.self,
            GameEntry.self,
            ProjectEntry.self,
            LearningEntry.self,
            FavoriteRecipe.self,
            BackupIdentityRecord.self
        ])
        let configuration = ModelConfiguration(schema: schema, url: storeURL)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private func writeJournal(
        phase: BackupRecoveryJournalPhase,
        context: ModelContext,
        to url: URL
    ) throws {
        let backup = try BackupManager.shared.makeBackup(context: context)
        let records = try BackupIdentityRegistry.shared.snapshot(context: context)
        let snapshot = try BackupRecoverySnapshot(backup: backup, identityRecords: records)
        let journal = try BackupRecoveryJournal(snapshot: snapshot, phase: phase)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(journal).write(to: url, options: .atomic)
    }

    func testPreparedJournalRecoversAfterPersistentStoreReopen() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.sqlite")
        let journalURL = root.appendingPathComponent("recovery.json")
        let workoutID = UUID()
        let exerciseID = UUID()
        let setID = UUID()

        var container: ModelContainer? = try makePersistentContainer(at: storeURL)
        do {
            let context = try XCTUnwrap(container).mainContext
            let program = Program(name: "Persistent program")
            let templateWorkout = WorkoutTemplate(name: "Template", displayOrder: 0)
            templateWorkout.program = program
            let templateExercise = ExerciseTemplate(
                name: "Template exercise", targetSets: 2, targetReps: "8", displayOrder: 0
            )
            templateExercise.workout = templateWorkout
            context.insert(program)

            let workout = CompletedWorkout(programName: "Persistent program", workoutName: "Session")
            workout.id = workoutID
            let exercise = CompletedExercise(exerciseName: "Squat", displayOrder: 0)
            exercise.id = exerciseID
            exercise.workout = workout
            let set = CompletedSet(weight: 80, reps: 8, setNumber: 1)
            set.id = setID
            set.exercise = exercise
            context.insert(workout)
            context.insert(MovieEntry(title: "Persistent movie", status: .completed))
            context.insert(FavoriteRecipe(recipeID: "persistent-recipe"))
            try context.save()
            BackupIdentityRegistry.shared.markOperational()
            try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: context)
            try writeJournal(phase: .prepared, context: context, to: journalURL)

            try BackupManager.shared.deleteAllData(context: context)
            try context.save()
        }
        container = nil

        container = try makePersistentContainer(at: storeURL)
        do {
            let context = try XCTUnwrap(container).mainContext
            XCTAssertThrowsError(
                try BackupManager.shared.recoverFromFallback(
                    context: context,
                    journalURL: journalURL,
                    afterApplying: {
                        throw NSError(domain: "RecoveryInterruption", code: 1)
                    }
                )
            )
            XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
        }
        container = nil

        container = try makePersistentContainer(at: storeURL)
        do {
            let context = try XCTUnwrap(container).mainContext
            XCTAssertEqual(
                try BackupManager.shared.recoverFromFallback(context: context, journalURL: journalURL),
                .recovered
            )
            let workouts = try context.fetch(FetchDescriptor<CompletedWorkout>())
            XCTAssertEqual(workouts.map(\.id), [workoutID])
            let exercises = try XCTUnwrap(workouts.first).exercises
            XCTAssertEqual(exercises.map(\.id), [exerciseID])
            XCTAssertEqual(exercises.first?.sets.map(\.id), [setID])
            XCTAssertEqual(exercises.first?.workout?.id, workoutID)
            XCTAssertEqual(exercises.first?.sets.first?.exercise?.id, exerciseID)
            XCTAssertEqual(try context.fetch(FetchDescriptor<Program>()).count, 1)
            XCTAssertEqual(try context.fetch(FetchDescriptor<WorkoutTemplate>()).count, 1)
            XCTAssertEqual(try context.fetch(FetchDescriptor<ExerciseTemplate>()).count, 1)
            XCTAssertEqual(try context.fetch(FetchDescriptor<MovieEntry>()).map(\.title), ["Persistent movie"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<FavoriteRecipe>()).map(\.recipeID), ["persistent-recipe"])
            XCTAssertTrue(try BackupIdentityRegistry.shared.validate(context: context).isValid)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<BackupIdentityRecord>()), 8)
            XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
            XCTAssertEqual(
                try BackupManager.shared.recoverFromFallback(context: context, journalURL: journalURL),
                .absent
            )
        }
        container = nil
    }

    func testMissingJournalLeavesPersistentStoreUntouched() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.sqlite")
        let missingJournalURL = root.appendingPathComponent("missing.json")
        let expectedID = UUID()

        var container: ModelContainer? = try makePersistentContainer(at: storeURL)
        do {
            let context = try XCTUnwrap(container).mainContext
            let workout = CompletedWorkout(programName: "Keep", workoutName: "Keep")
            workout.id = expectedID
            context.insert(workout)
            try context.save()
        }
        container = nil

        container = try makePersistentContainer(at: storeURL)
        do {
            let context = try XCTUnwrap(container).mainContext
            XCTAssertEqual(
                try BackupManager.shared.recoverFromFallback(context: context, journalURL: missingJournalURL),
                .absent
            )
            XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).map(\.id), [expectedID])
        }
        container = nil
    }

    func testLegacyInternalSnapshotRecoversAfterPersistentStoreReopen() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.sqlite")
        let journalURL = root.appendingPathComponent("legacy-snapshot.json")
        let expectedID = UUID()

        var container: ModelContainer? = try makePersistentContainer(at: storeURL)
        do {
            let context = try XCTUnwrap(container).mainContext
            let workout = CompletedWorkout(programName: "Legacy", workoutName: "Session")
            workout.id = expectedID
            context.insert(workout)
            try context.save()
            BackupIdentityRegistry.shared.markOperational()
            try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: context)
            let snapshot = try BackupRecoverySnapshot(
                backup: BackupManager.shared.makeBackup(context: context),
                identityRecords: BackupIdentityRegistry.shared.snapshot(context: context)
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(snapshot).write(to: journalURL, options: .atomic)
            try BackupManager.shared.deleteAllData(context: context)
            try context.save()
        }
        container = nil

        container = try makePersistentContainer(at: storeURL)
        do {
            let context = try XCTUnwrap(container).mainContext
            XCTAssertEqual(
                try BackupManager.shared.recoverFromFallback(context: context, journalURL: journalURL),
                .recovered
            )
            XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).map(\.id), [expectedID])
            XCTAssertTrue(try BackupIdentityRegistry.shared.validate(context: context).isValid)
        }
        container = nil
    }

    func testLegacyRawBackupRecoversAfterPersistentStoreReopen() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.sqlite")
        let journalURL = root.appendingPathComponent("legacy-backup.json")
        let expectedID = UUID()

        var container: ModelContainer? = try makePersistentContainer(at: storeURL)
        do {
            let context = try XCTUnwrap(container).mainContext
            let workout = CompletedWorkout(programName: "Legacy raw", workoutName: "Session")
            workout.id = expectedID
            context.insert(workout)
            try context.save()
            BackupIdentityRegistry.shared.markOperational()
            try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: context)
            let backup = try BackupManager.shared.makeBackup(context: context)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(backup).write(to: journalURL, options: .atomic)
            try BackupManager.shared.deleteAllData(context: context)
            try context.save()
        }
        container = nil

        container = try makePersistentContainer(at: storeURL)
        do {
            let context = try XCTUnwrap(container).mainContext
            XCTAssertEqual(
                try BackupManager.shared.recoverFromFallback(context: context, journalURL: journalURL),
                .recovered
            )
            XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).map(\.id), [expectedID])
            XCTAssertTrue(try BackupIdentityRegistry.shared.validate(context: context).isValid)
            XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
        }
        container = nil
    }

    func testInvalidJournalVariantsArePreservedWithoutChangingStore() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let seedContainer = try makeContainer()
        let seedContext = seedContainer.mainContext
        let seedWorkout = CompletedWorkout(programName: "Seed", workoutName: "Seed")
        seedContext.insert(seedWorkout)
        try seedContext.save()
        BackupIdentityRegistry.shared.markOperational()
        try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: seedContext)
        let snapshot = try BackupRecoverySnapshot(
            backup: BackupManager.shared.makeBackup(context: seedContext),
            identityRecords: BackupIdentityRegistry.shared.snapshot(context: seedContext)
        )
        let journal = try BackupRecoveryJournal(snapshot: snapshot, phase: .prepared)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let validJournalData = try encoder.encode(journal)
        var checksumObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: validJournalData) as? [String: Any]
        )
        checksumObject["checksum"] = String(repeating: "0", count: 64)
        let invalidChecksum = try JSONSerialization.data(withJSONObject: checksumObject)
        var versionObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: validJournalData) as? [String: Any]
        )
        versionObject["version"] = BackupRecoveryJournal.currentVersion + 1
        let unknownVersion = try JSONSerialization.data(withJSONObject: versionObject)

        let invalidFiles: [(String, Data)] = [
            ("corrupt.json", Data("{".utf8)),
            ("checksum.json", invalidChecksum),
            ("unknown-version.json", unknownVersion)
        ]
        for (fileName, bytes) in invalidFiles {
            let caseRoot = root.appendingPathComponent(fileName)
            try FileManager.default.createDirectory(at: caseRoot, withIntermediateDirectories: true)
            let storeURL = caseRoot.appendingPathComponent("store.sqlite")
            let journalURL = caseRoot.appendingPathComponent("recovery.json")
            let expectedID = UUID()
            var container: ModelContainer? = try makePersistentContainer(at: storeURL)
            do {
                let context = try XCTUnwrap(container).mainContext
                let existing = CompletedWorkout(programName: "Keep", workoutName: "Keep")
                existing.id = expectedID
                context.insert(existing)
                try context.save()
                try bytes.write(to: journalURL, options: .atomic)
            }
            container = nil

            container = try makePersistentContainer(at: storeURL)
            do {
                let context = try XCTUnwrap(container).mainContext
                XCTAssertThrowsError(
                    try BackupManager.shared.recoverFromFallback(context: context, journalURL: journalURL)
                )
                XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
                XCTAssertEqual(try Data(contentsOf: journalURL), bytes)
                XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).map(\.id), [expectedID])
            }
            container = nil
        }
    }

    func testCommittedJournalKeepsPersistedReplacementAfterReopen() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appendingPathComponent("store.sqlite")
        let journalURL = root.appendingPathComponent("recovery.json")
        let replacementID = UUID()

        var container: ModelContainer? = try makePersistentContainer(at: storeURL)
        do {
            let context = try XCTUnwrap(container).mainContext
            let original = CompletedWorkout(programName: "Old", workoutName: "Old")
            context.insert(original)
            try context.save()
            BackupIdentityRegistry.shared.markOperational()
            try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: context)
            try writeJournal(phase: .committed, context: context, to: journalURL)

            try BackupManager.shared.deleteAllData(context: context)
            let replacement = CompletedWorkout(programName: "New", workoutName: "New")
            replacement.id = replacementID
            context.insert(replacement)
            try context.save()
        }
        container = nil

        container = try makePersistentContainer(at: storeURL)
        do {
            let context = try XCTUnwrap(container).mainContext
            XCTAssertEqual(
                try BackupManager.shared.recoverFromFallback(context: context, journalURL: journalURL),
                .recovered
            )
            XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).map(\.id), [replacementID])
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<CompletedWorkout>()), 1)
        }
        container = nil
    }

    func testDeleteAllDataRemovesRelationshipGraphWithoutConstraintFailure() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let program = Program(name: "Program")
        let templateWorkout = WorkoutTemplate(name: "Template", displayOrder: 0)
        let templateExercise = ExerciseTemplate(
            name: "Template Exercise", targetSets: 3, targetReps: "8", displayOrder: 0
        )
        templateWorkout.program = program
        templateExercise.workout = templateWorkout
        context.insert(program)

        let workout = CompletedWorkout(programName: "Program", workoutName: "Session")
        let exercise = CompletedExercise(exerciseName: "Logged Exercise", displayOrder: 0)
        exercise.workout = workout
        for number in 1...3 {
            let set = CompletedSet(weight: Double(number * 10), reps: number + 5, setNumber: number)
            set.exercise = exercise
        }
        context.insert(workout)
        try context.save()

        try BackupManager.shared.deleteAllData(context: context)

        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CompletedSet>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CompletedExercise>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CompletedWorkout>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ExerciseTemplate>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<WorkoutTemplate>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Program>()), 0)
    }

    func testDeletingCompletedWorkoutDoesNotDeleteExerciseTemplate() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let program = Program(name: "Program")
        let templateWorkout = WorkoutTemplate(name: "Template", displayOrder: 0)
        let templateExercise = ExerciseTemplate(
            name: "Template Exercise", targetSets: 3, targetReps: "8", displayOrder: 0
        )
        templateWorkout.program = program
        templateExercise.workout = templateWorkout
        context.insert(program)
        let completed = CompletedWorkout(programName: "Program", workoutName: "Session")
        let logged = CompletedExercise(exerciseName: "Template Exercise", displayOrder: 0)
        logged.workout = completed
        context.insert(completed)
        try context.save()

        context.delete(completed)
        try context.save()

        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CompletedExercise>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ExerciseTemplate>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Program>()), 1)
    }

    func testRestorePreservesWorkoutExerciseSetUUIDsAndValues() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let workout = CompletedWorkout(programName: "Program", workoutName: "Session")
        let exercise = CompletedExercise(exerciseName: "Squat", displayOrder: 0)
        exercise.workout = workout
        let originalSets = (1...3).map { number -> CompletedSet in
            let set = CompletedSet(weight: Double(number * 20), reps: 10 - number, setNumber: number)
            set.exercise = exercise
            return set
        }
        context.insert(workout)
        try context.save()
        BackupIdentityRegistry.shared.markOperational()
        try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: context)
        let backup = try BackupManager.shared.makeBackup(context: context)
        let ids = (workout.id, exercise.id, originalSets.map(\.id))

        try BackupManager.shared.restore(from: backup, context: context)

        let restoredWorkout = try XCTUnwrap(context.fetch(FetchDescriptor<CompletedWorkout>()).first)
        XCTAssertEqual(restoredWorkout.id, ids.0)
        let restoredExercise = try XCTUnwrap(restoredWorkout.exercises.first)
        XCTAssertEqual(restoredExercise.id, ids.1)
        let restoredSets = restoredExercise.sets.sorted { $0.setNumber < $1.setNumber }
        XCTAssertEqual(restoredSets.map(\.id), ids.2)
        XCTAssertEqual(restoredSets.map(\.weight), [20, 40, 60])
        XCTAssertEqual(restoredSets.map(\.reps), [9, 8, 7])
    }

    func testRestoreFailureAfterGraphReplacementRecoversCompleteSnapshot() throws {
        let defaults = UserDefaults.standard
        let settingKeys = ["appearance", "appLogo", "reduceTransitions", "notificationsEnabled", "reminderTime"]
        let previousSettings = settingKeys.map { defaults.object(forKey: $0) }
        defer {
            for (key, previous) in zip(settingKeys, previousSettings) {
                if let previous { defaults.set(previous, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set(AppAppearance.dark.rawValue, forKey: "appearance")
        defaults.set(AppLogo.mono.rawValue, forKey: "appLogo")
        defaults.set(true, forKey: "reduceTransitions")
        defaults.set(false, forKey: "notificationsEnabled")
        defaults.set(315.0, forKey: "reminderTime")

        let container = try makeContainer()
        let context = container.mainContext
        let program = Program(name: "Saved program")
        let templateWorkout = WorkoutTemplate(name: "Independent template", displayOrder: 0)
        let templateExercise = ExerciseTemplate(
            name: "Template move", targetSets: 4, targetReps: "6-8", displayOrder: 0
        )
        templateWorkout.program = program
        templateExercise.workout = templateWorkout
        context.insert(program)

        var expectedIDs: [(UUID, UUID, [UUID])] = []
        for workoutIndex in 0..<2 {
            let workout = CompletedWorkout(
                programName: "Saved program",
                workoutName: "Session \(workoutIndex)"
            )
            workout.date = Date(timeIntervalSince1970: 1_700_000_000 + Double(workoutIndex) * 1000)
            let workoutID = workout.id
            var exercises: [(UUID, [UUID])] = []
            for exerciseIndex in 0..<2 {
                let exercise = CompletedExercise(
                    exerciseName: "Exercise \(exerciseIndex)",
                    displayOrder: exerciseIndex
                )
                exercise.workout = workout
                var setIDs: [UUID] = []
                for setNumber in 1...3 {
                    let set = CompletedSet(
                        weight: Double(40 + workoutIndex * 10 + setNumber),
                        reps: 12 - setNumber,
                        setNumber: setNumber
                    )
                    set.exercise = exercise
                    setIDs.append(set.id)
                }
                exercises.append((exercise.id, setIDs))
            }
            context.insert(workout)
            expectedIDs.append((workoutID, exercises[0].0, exercises[0].1))
        }

        context.insert(MovieEntry(title: "Saved movie", status: .completed, personalRating: 4))
        context.insert(FavoriteRecipe(recipeID: "saved-recipe"))
        try context.save()
        BackupIdentityRegistry.shared.markOperational()
        try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: context)

        let originalSnapshot = try BackupManager.shared.makeBackup(context: context)
        let targetWorkoutID = UUID()
        let targetExerciseID = UUID()
        let targetSetID = UUID()
        let interruptedBackup = NexoraBackup(
            appVersion: "test",
            appBuild: "test",
            workouts: [
                BackupWorkout(
                    id: targetWorkoutID,
                    date: Date(timeIntervalSince1970: 1_800_000_000),
                    startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                    finishedAt: nil,
                    programName: "Replacement",
                    workoutName: "Must not remain",
                    exercises: [
                        BackupExercise(
                            id: targetExerciseID,
                            exerciseName: "Replacement exercise",
                            displayOrder: 0,
                            sets: [
                                BackupSet(
                                    id: targetSetID,
                                    weight: 999,
                                    reps: 1,
                                    setNumber: 1
                                )
                            ]
                        )
                    ]
                )
            ],
            settings: BackupSettings(
                appearance: AppAppearance.light.rawValue,
                appLogo: AppLogo.classic.rawValue,
                reduceTransitions: false,
                notificationsEnabled: true,
                reminderTimeSeconds: 900
            )
        )

        XCTAssertThrowsError(
            try BackupManager.shared.restore(
                from: interruptedBackup,
                context: context,
                afterApplying: {
                    let persistedContext = ModelContext(container)
                    XCTAssertEqual(
                        try persistedContext.fetchCount(FetchDescriptor<CompletedWorkout>()),
                        1,
                        "the replacement graph must have been saved before injection"
                    )
                    XCTAssertEqual(
                        try persistedContext.fetch(FetchDescriptor<CompletedWorkout>()).first?.id,
                        targetWorkoutID
                    )
                    XCTAssertEqual(defaults.string(forKey: "appearance"), AppAppearance.light.rawValue)
                    XCTAssertEqual(defaults.string(forKey: "appLogo"), AppLogo.classic.rawValue)
                    XCTAssertEqual(defaults.bool(forKey: "reduceTransitions"), false)
                    XCTAssertEqual(defaults.bool(forKey: "notificationsEnabled"), true)
                    XCTAssertEqual(defaults.double(forKey: "reminderTime"), 900)
                    throw NSError(domain: "RestoreFailureInjection", code: 1)
                }
            )
        )

        let recovered = try BackupManager.shared.makeBackup(context: context)
        let expectedSnapshotData = try normalizedBackup(originalSnapshot)
        XCTAssertEqual(try normalizedBackup(recovered), expectedSnapshotData)
        let recoveredWorkouts = try context.fetch(FetchDescriptor<CompletedWorkout>())
            .sorted { $0.date < $1.date }
        XCTAssertEqual(recoveredWorkouts.count, 2)
        XCTAssertEqual(recoveredWorkouts.map(\.id), expectedIDs.map(\.0))
        for workout in recoveredWorkouts {
            XCTAssertEqual(workout.exercises.count, 2)
            for exercise in workout.exercises {
                XCTAssertEqual(exercise.workout?.id, workout.id)
                XCTAssertEqual(exercise.sets.count, 3)
                XCTAssertTrue(exercise.sets.allSatisfy { $0.exercise?.id == exercise.id })
            }
        }
        let firstExercise = try XCTUnwrap(
            recoveredWorkouts.first?.exercises.sorted { $0.displayOrder < $1.displayOrder }.first
        )
        XCTAssertEqual(firstExercise.id, expectedIDs[0].1)
        let firstExerciseSets = firstExercise.sets.sorted { $0.setNumber < $1.setNumber }
        XCTAssertEqual(firstExerciseSets.map(\.id), expectedIDs[0].2)
        XCTAssertEqual(firstExerciseSets.map(\.weight), [41, 42, 43])
        XCTAssertEqual(firstExerciseSets.map(\.reps), [11, 10, 9])
        XCTAssertEqual(try context.fetch(FetchDescriptor<MovieEntry>()).first?.title, "Saved movie")
        XCTAssertEqual(try context.fetch(FetchDescriptor<FavoriteRecipe>()).first?.recipeID, "saved-recipe")
        XCTAssertEqual(defaults.string(forKey: "appearance"), AppAppearance.dark.rawValue)
        XCTAssertEqual(defaults.string(forKey: "appLogo"), AppLogo.mono.rawValue)
        XCTAssertEqual(defaults.bool(forKey: "reduceTransitions"), true)
        XCTAssertEqual(defaults.bool(forKey: "notificationsEnabled"), false)
        XCTAssertEqual(defaults.double(forKey: "reminderTime"), 315)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Program>()).first?.workouts.first?.exercises.first?.name, "Template move")
    }

    private func normalizedBackup(_ backup: NexoraBackup) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(backup)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object.removeValue(forKey: "checksum")
        object.removeValue(forKey: "exportDate")
        object.removeValue(forKey: "appVersion")
        object.removeValue(forKey: "appBuild")
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    func testInvalidBackupDoesNotDeleteExistingData() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let workout = CompletedWorkout(programName: "Existing", workoutName: "Session")
        let exercise = CompletedExercise(exerciseName: "Press", displayOrder: 0)
        exercise.workout = workout
        let set = CompletedSet(weight: 50, reps: 8, setNumber: 1)
        set.exercise = exercise
        context.insert(workout)
        try context.save()
        BackupIdentityRegistry.shared.markOperational()
        try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: context)

        var invalid = NexoraBackup(appVersion: "1", appBuild: "1")
        invalid.checksum = "invalid"

        XCTAssertThrowsError(try BackupManager.shared.restore(from: invalid, context: context))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CompletedWorkout>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CompletedExercise>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CompletedSet>()), 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).first?.id, workout.id)
    }

    func testNativeRegistrationPreservesProvenanceAndLogicalKey() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let program = Program(name: "Test")

        try BackupIdentityRegistry.shared.insertNative(program, into: context)
        try context.save()

        let records = try context.fetch(FetchDescriptor<BackupIdentityRecord>())
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.modelType, BackupIdentityModelType.program.rawValue)
        XCTAssertEqual(records.first?.objectUUID, program.id)
        XCTAssertEqual(records.first?.origin, .native)
        XCTAssertEqual(records.first?.evidence, .registeredAppCreation)
        XCTAssertEqual(records.first?.registryKey, "program|\(program.id.uuidString.lowercased())")
    }

    func testPreexistingObjectIsUnclassifiedAfterBootstrap() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let program = Program(name: "Legacy")
        context.insert(program)
        try context.save()

        try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: context)
        try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: context)
        let report = try BackupIdentityRegistry.shared.validate(context: context)

        XCTAssertTrue(report.isValid)
        let record = try XCTUnwrap(try context.fetch(FetchDescriptor<BackupIdentityRecord>()).first)
        XCTAssertEqual(record.origin, .unclassified)
        XCTAssertEqual(record.evidence, .preRegistryObject)
        XCTAssertEqual(try context.fetch(FetchDescriptor<BackupIdentityRecord>()).count, 1)
    }

    func testValidationDetectsMissingAndOrphanRecords() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let program = Program(name: "Untracked")
        context.insert(program)
        context.insert(BackupIdentityRecord(
            modelType: .movieEntry,
            objectUUID: UUID(),
            origin: .historical,
            evidence: .sourceUUID
        ))
        try context.save()

        let report = try BackupIdentityRegistry.shared.validate(context: context)
        XCTAssertTrue(report.issues.contains { $0.kind == .missingRecord && $0.objectUUID == program.id })
        XCTAssertTrue(report.issues.contains { $0.kind == .orphanRecord && $0.modelType == BackupIdentityModelType.movieEntry.rawValue })
    }

    func testValidationDetectsDuplicateLogicalKeys() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let program = Program(name: "Duplicate")
        try BackupIdentityRegistry.shared.insertNative(program, into: context)
        try context.save()

        XCTAssertThrowsError(
            try BackupIdentityRegistry.shared.insertNative(program, into: context)
        )
    }

    func testDeletionRemovesRegistryRecord() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let program = Program(name: "Delete")
        try BackupIdentityRegistry.shared.insertNative(program, into: context)
        try context.save()

        try BackupIdentityRegistry.shared.deleteTracked(program, from: context)
        try context.save()

        let report = try BackupIdentityRegistry.shared.validate(context: context)
        XCTAssertTrue(report.isValid)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BackupIdentityRecord>()).isEmpty)
    }

    func testSnapshotRoundTripPreservesProvenance() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let program = Program(name: "Snapshot")
        try BackupIdentityRegistry.shared.insertNative(program, into: context)
        try context.save()

        let snapshot = try BackupIdentityRegistry.shared.snapshot(context: context)
        try BackupIdentityRegistry.shared.deleteAllRecordsIfAvailable(in: context)
        try context.save()
        try BackupIdentityRegistry.shared.replaceAllRecords(with: snapshot, in: context)
        try context.save()

        let record = try XCTUnwrap(try context.fetch(FetchDescriptor<BackupIdentityRecord>()).first)
        XCTAssertEqual(record.origin, .native)
        XCTAssertEqual(record.evidence, .registeredAppCreation)
        XCTAssertEqual(record.objectUUID, program.id)
    }

    func testAdditiveSchemaMigrationPreservesExistingBusinessObjects() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nexora-identity-migration-\(UUID().uuidString).store")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + "-shm"))
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + "-wal"))
        }

        let legacySchema = Schema([
            Program.self,
            WorkoutTemplate.self,
            ExerciseTemplate.self,
            CompletedWorkout.self,
            CompletedExercise.self,
            CompletedSet.self,
            MovieEntry.self,
            SeriesEntry.self,
            AnimeEntry.self,
            GameEntry.self,
            ProjectEntry.self,
            LearningEntry.self,
            FavoriteRecipe.self
        ])
        let legacyConfiguration = ModelConfiguration(schema: legacySchema, url: url)
        let legacyContainer = try ModelContainer(for: legacySchema, configurations: [legacyConfiguration])
        let legacyProgram = Program(name: "Avant registre")
        legacyContainer.mainContext.insert(legacyProgram)
        try legacyContainer.mainContext.save()

        let currentSchema = Schema([
            Program.self,
            WorkoutTemplate.self,
            ExerciseTemplate.self,
            CompletedWorkout.self,
            CompletedExercise.self,
            CompletedSet.self,
            MovieEntry.self,
            SeriesEntry.self,
            AnimeEntry.self,
            GameEntry.self,
            ProjectEntry.self,
            LearningEntry.self,
            FavoriteRecipe.self,
            BackupIdentityRecord.self
        ])
        let currentConfiguration = ModelConfiguration(schema: currentSchema, url: url)
        let currentContainer = try ModelContainer(for: currentSchema, configurations: [currentConfiguration])
        let migratedProgram = try XCTUnwrap(try currentContainer.mainContext.fetch(FetchDescriptor<Program>()).first)
        XCTAssertEqual(migratedProgram.id, legacyProgram.id)
        XCTAssertTrue(try currentContainer.mainContext.fetch(FetchDescriptor<BackupIdentityRecord>()).isEmpty)
    }

    func testLegacyMigrationMarksGeneratedUUIDsAsSynthetic() throws {
        let historical = NexoraBackup(
            version: 4,
            exportDate: Date(timeIntervalSince1970: 1_700_000_000),
            appVersion: "1.0",
            appBuild: "4",
            programs: [BackupProgram(id: nil, name: "Legacy", createdAt: Date(timeIntervalSince1970: 1_700_000_001), workouts: [])]
        )

        let result = try BackupManager.validateAndMigrateBackup(historical, allowEmpty: false)
        XCTAssertEqual(result.sourceVersion, 4)
        XCTAssertEqual(result.syntheticIdentityKeys.count, 1)
        XCTAssertTrue(result.syntheticIdentityKeys.contains { $0.hasPrefix("program|") })
        XCTAssertEqual(result.syntheticDerivationHashes.count, 1)
        XCTAssertTrue(result.syntheticDerivationHashes.values.first?.isEmpty == false)

        let container = try makeContainer()
        BackupIdentityRegistry.shared.markOperational()
        try BackupManager.shared.insert(
            result.backup,
            sourceVersion: result.sourceVersion,
            provenance: result.restoreProvenance,
            into: container.mainContext
        )
        try container.mainContext.save()
        let record = try XCTUnwrap(try container.mainContext.fetch(FetchDescriptor<BackupIdentityRecord>()).first)
        XCTAssertEqual(record.origin, .synthetic)
        XCTAssertEqual(record.evidence, .migrationDerivation)
        XCTAssertNotNil(record.derivationKeyHash)
    }

    func testRecoverySnapshotPreservesSyntheticDerivationMetadata() throws {
        let historical = NexoraBackup(
            version: 4,
            exportDate: Date(timeIntervalSince1970: 1_700_000_000),
            appVersion: "1.0",
            appBuild: "4",
            programs: [BackupProgram(id: nil, name: "Legacy", createdAt: Date(timeIntervalSince1970: 1_700_000_001), workouts: [])]
        )
        let validated = try BackupManager.validateAndMigrateBackup(historical, allowEmpty: false)
        let container = try makeContainer()
        BackupIdentityRegistry.shared.markOperational()
        try BackupManager.shared.insert(
            validated.backup,
            sourceVersion: validated.sourceVersion,
            provenance: validated.restoreProvenance,
            into: container.mainContext
        )
        try container.mainContext.save()

        let records = try BackupIdentityRegistry.shared.snapshot(context: container.mainContext)
        let snapshot = try BackupRecoverySnapshot(backup: validated.backup, identityRecords: records)
        let decoded = try JSONDecoder().decode(
            BackupRecoverySnapshot.self,
            from: JSONEncoder().encode(snapshot)
        ).verified()

        XCTAssertEqual(decoded.identityRecords.first?.originRaw, BackupIdentityOrigin.synthetic.rawValue)
        XCTAssertEqual(decoded.identityRecords.first?.evidenceRaw, BackupIdentityEvidence.migrationDerivation.rawValue)
        XCTAssertEqual(decoded.identityRecords.first?.derivationKeyHash, records.first?.derivationKeyHash)
        XCTAssertEqual(decoded.identityRecords.first?.sourceVersion, 4)
    }

    func testExplicitUUIDWithoutDocumentedProvenanceIsUnclassified() throws {
        let id = UUID()
        let backup = NexoraBackup(
            appVersion: "1.0",
            appBuild: "5",
            programs: [BackupProgram(
                id: id,
                name: "Sans preuve",
                createdAt: Date(),
                workouts: []
            )]
        )
        let validated = try BackupManager.validateAndMigrateBackup(backup, allowEmpty: false)
        let key = "program|\(id.uuidString.lowercased())"
        XCTAssertTrue(validated.restoreProvenance.unclassifiedIdentityKeys.contains(key))

        let container = try makeContainer()
        BackupIdentityRegistry.shared.markOperational()
        try BackupManager.shared.insert(
            validated.backup,
            sourceVersion: validated.sourceVersion,
            provenance: validated.restoreProvenance,
            into: container.mainContext
        )
        try container.mainContext.save()
        let record = try XCTUnwrap(try container.mainContext.fetch(FetchDescriptor<BackupIdentityRecord>()).first)
        XCTAssertEqual(record.origin, .unclassified)
        XCTAssertEqual(record.evidence, .backupWithoutProvenance)
    }

    func testCreationFailsWhenRegistryModelIsUnavailable() throws {
        let schema = Schema([Program.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = container.mainContext
        let program = Program(name: "No registry")

        XCTAssertThrowsError(try BackupIdentityRegistry.shared.insertNative(program, into: context))
        XCTAssertTrue(try context.fetch(FetchDescriptor<Program>()).isEmpty)
    }

    func testDeletionFailsBeforeRemovingBusinessObjectWhenRegistryIsMissing() throws {
        let schema = Schema([Program.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = container.mainContext
        let program = Program(name: "Protected")
        context.insert(program)
        try context.save()

        XCTAssertThrowsError(try BackupIdentityRegistry.shared.deleteTracked(program, from: context))
        XCTAssertEqual(try context.fetch(FetchDescriptor<Program>()).count, 1)
    }

    func testUnclassifiedObjectsCanBeExportedAfterBootstrap() throws {
        let container = try makeContainer()
        let context = container.mainContext
        context.insert(Program(name: "Legacy"))
        try context.save()
        try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: context)
        BackupIdentityRegistry.shared.markOperational()

        XCTAssertNoThrow(try BackupManager.shared.makeBackup(context: context))
    }

    func testExportFailsWhenARegistryRecordIsMissing() throws {
        let container = try makeContainer()
        let context = container.mainContext
        context.insert(Program(name: "Untracked"))
        try context.save()

        XCTAssertThrowsError(try BackupManager.shared.makeBackup(context: context))
    }

    func testCascadeDeletionRemovesChildRecords() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let program = Program(name: "Cascade")
        let workout = WorkoutTemplate(name: "Workout")
        let exercise = ExerciseTemplate(name: "Exercise")
        workout.program = program
        exercise.workout = workout

        try BackupIdentityRegistry.shared.registerNativeMetadata(for: exercise, in: context)
        try BackupIdentityRegistry.shared.registerNativeMetadata(for: workout, in: context)
        try BackupIdentityRegistry.shared.insertNative(program, into: context)
        try context.save()

        try BackupIdentityRegistry.shared.deleteTracked(program, from: context)
        try context.save()

        XCTAssertTrue(try context.fetch(FetchDescriptor<Program>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<WorkoutTemplate>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<ExerciseTemplate>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BackupIdentityRecord>()).isEmpty)
    }

    func testExportRejectsOrphanWorkoutTemplate() throws {
        let container = try makeContainer()
        let context = container.mainContext
        BackupIdentityRegistry.shared.markOperational()
        try BackupIdentityRegistry.shared.insertNative(WorkoutTemplate(name: "Orphelin"), into: context)
        try context.save()

        XCTAssertThrowsError(try BackupManager.shared.makeBackup(context: context)) { error in
            guard case BackupError.invalidRelation = error else {
                return XCTFail("Erreur inattendue : \(error)")
            }
        }
    }

    func testExportRejectsOrphanExerciseTemplate() throws {
        let container = try makeContainer()
        let context = container.mainContext
        BackupIdentityRegistry.shared.markOperational()
        try BackupIdentityRegistry.shared.insertNative(ExerciseTemplate(name: "Orphelin"), into: context)
        try context.save()

        XCTAssertThrowsError(try BackupManager.shared.makeBackup(context: context)) { error in
            guard case BackupError.invalidRelation = error else {
                return XCTFail("Erreur inattendue : \(error)")
            }
        }
    }

    func testExportRejectsOrphanCompletedExercise() throws {
        let container = try makeContainer()
        let context = container.mainContext
        BackupIdentityRegistry.shared.markOperational()
        try BackupIdentityRegistry.shared.insertNative(CompletedExercise(exerciseName: "Orphelin"), into: context)
        try context.save()

        XCTAssertThrowsError(try BackupManager.shared.makeBackup(context: context)) { error in
            guard case BackupError.invalidRelation = error else {
                return XCTFail("Erreur inattendue : \(error)")
            }
        }
    }

    func testExportRejectsOrphanCompletedSet() throws {
        let container = try makeContainer()
        let context = container.mainContext
        BackupIdentityRegistry.shared.markOperational()
        try BackupIdentityRegistry.shared.insertNative(
            CompletedSet(weight: 10, reps: 5, setNumber: 1),
            into: context
        )
        try context.save()

        XCTAssertThrowsError(try BackupManager.shared.makeBackup(context: context)) { error in
            guard case BackupError.invalidRelation = error else {
                return XCTFail("Erreur inattendue : \(error)")
            }
        }
    }

    func testExportPreservesEveryRepresentableUUIDExactlyOnce() throws {
        let container = try makeContainer()
        let context = container.mainContext
        BackupIdentityRegistry.shared.markOperational()

        let program = Program(name: "Programme")
        let workout = WorkoutTemplate(name: "Séance")
        workout.program = program
        let exercise = ExerciseTemplate(name: "Exercice")
        exercise.workout = workout
        try BackupIdentityRegistry.shared.registerNativeMetadata(for: exercise, in: context)
        try BackupIdentityRegistry.shared.registerNativeMetadata(for: workout, in: context)
        try BackupIdentityRegistry.shared.insertNative(program, into: context)
        try context.save()

        let backup = try BackupManager.shared.makeBackup(context: context)
        XCTAssertEqual(backup.programs.count, 1)
        XCTAssertEqual(backup.programs.flatMap { $0.workouts }.count, 1)
        XCTAssertEqual(backup.programs.flatMap { $0.workouts.flatMap { $0.exercises } }.count, 1)
        XCTAssertEqual(Set(backup.programs.compactMap(\.id)), Set([program.id]))
        XCTAssertEqual(Set(backup.programs.flatMap { $0.workouts.compactMap(\.id) }), Set([workout.id]))
        XCTAssertEqual(
            Set(backup.programs.flatMap { $0.workouts.flatMap { $0.exercises.compactMap(\.id) } }),
            Set([exercise.id])
        )
    }

    func testRecoverySnapshotDiskRoundTripPreservesIdentityMetadata() throws {
        let container = try makeContainer()
        let context = container.mainContext
        BackupIdentityRegistry.shared.markOperational()
        let program = Program(name: "Snapshot")
        try BackupIdentityRegistry.shared.insertNative(program, into: context)
        try context.save()

        let backup = try BackupManager.shared.makeBackup(context: context)
        let records = try BackupIdentityRegistry.shared.snapshot(context: context)
        let snapshot = try BackupRecoverySnapshot(backup: backup, identityRecords: records)
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nexora-recovery-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(snapshot).write(to: url, options: .atomic)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(BackupRecoverySnapshot.self, from: Data(contentsOf: url)).verified()

        XCTAssertEqual(decoded.identityRecords.count, records.count)
        XCTAssertEqual(decoded.identityRecords.first?.registryKey, records.first?.registryKey)
        XCTAssertEqual(
            decoded.identityRecords.first?.createdAt.timeIntervalSince1970 ?? 0,
            records.first?.createdAt.timeIntervalSince1970 ?? 0,
            accuracy: 1
        )
        XCTAssertEqual(decoded.identityRecords.first?.originRaw, BackupIdentityOrigin.native.rawValue)
        XCTAssertEqual(decoded.identityRecords.first?.evidenceRaw, BackupIdentityEvidence.registeredAppCreation.rawValue)
        XCTAssertEqual(decoded.identityRecords.first?.objectUUID, program.id)
    }

    func testReplaceAllRecordsRejectsInvalidSnapshotWithoutDestroyingCurrentRegistry() throws {
        let container = try makeContainer()
        let context = container.mainContext
        BackupIdentityRegistry.shared.markOperational()
        let program = Program(name: "Conservé")
        try BackupIdentityRegistry.shared.insertNative(program, into: context)
        try context.save()

        let invalid = BackupIdentitySnapshotEntry(
            registryKey: "unknown|\(program.id.uuidString.lowercased())",
            modelType: "unknown",
            objectUUID: program.id,
            originRaw: BackupIdentityOrigin.native.rawValue,
            evidenceRaw: BackupIdentityEvidence.registeredAppCreation.rawValue,
            sourceVersion: nil,
            derivationKeyHash: nil,
            createdAt: Date()
        )

        XCTAssertThrowsError(
            try BackupIdentityRegistry.shared.replaceAllRecords(with: [invalid], in: context)
        )
        let records = try context.fetch(FetchDescriptor<BackupIdentityRecord>())
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.objectUUID, program.id)
        XCTAssertEqual(records.first?.origin, .native)
    }

    func testReplaceAllRecordsRejectsDuplicateSnapshotWithoutDestroyingCurrentRegistry() throws {
        let container = try makeContainer()
        let context = container.mainContext
        BackupIdentityRegistry.shared.markOperational()
        let program = Program(name: "Conservé")
        try BackupIdentityRegistry.shared.insertNative(program, into: context)
        try context.save()
        let current = try BackupIdentityRegistry.shared.snapshot(context: context)

        XCTAssertThrowsError(
            try BackupIdentityRegistry.shared.replaceAllRecords(with: current + current, in: context)
        )
        XCTAssertEqual(try context.fetch(FetchDescriptor<BackupIdentityRecord>()).count, 1)
    }

    func testRecoverySnapshotRejectsIncompleteOrOrphanRegistryBeforeUse() throws {
        let backup = NexoraBackup(
            appVersion: "1.0",
            appBuild: "5",
            programs: [BackupProgram(id: UUID(), name: "Objet", createdAt: Date(), workouts: [])]
        )
        let incomplete = try BackupRecoverySnapshot(backup: backup, identityRecords: [])
        XCTAssertThrowsError(try incomplete.verified())

        let orphanID = UUID()
        let orphan = BackupIdentitySnapshotEntry(
            registryKey: "program|\(orphanID.uuidString.lowercased())",
            modelType: BackupIdentityModelType.program.rawValue,
            objectUUID: orphanID,
            originRaw: BackupIdentityOrigin.unclassified.rawValue,
            evidenceRaw: BackupIdentityEvidence.backupWithoutProvenance.rawValue,
            sourceVersion: 5,
            derivationKeyHash: nil,
            createdAt: Date()
        )
        let orphanSnapshot = try BackupRecoverySnapshot(backup: NexoraBackup(appVersion: "1", appBuild: "5"), identityRecords: [orphan])
        XCTAssertThrowsError(try orphanSnapshot.verified())
    }

    func testRecoverySnapshotRejectsBothChecksumForms() throws {
        let backup = NexoraBackup(appVersion: "1.0", appBuild: "5")
        let records: [BackupIdentitySnapshotEntry] = []
        let snapshot = try BackupRecoverySnapshot(backup: backup, identityRecords: records)

        var badBackup = backup
        badBackup.checksum = String(repeating: "0", count: 64)
        let badBackupSnapshot = try BackupRecoverySnapshot(backup: badBackup, identityRecords: records)
        XCTAssertThrowsError(try badBackupSnapshot.verified())

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: encoder.encode(snapshot)) as? [String: Any]
        )
        object["checksum"] = String(repeating: "0", count: 64)
        let tamperedData = try JSONSerialization.data(withJSONObject: object)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let tampered = try decoder.decode(BackupRecoverySnapshot.self, from: tamperedData)
        XCTAssertThrowsError(try tampered.verified())
    }

    func testReplaceAllRecordsRejectsMalformedSyntheticMetadata() throws {
        let container = try makeContainer()
        let context = container.mainContext
        BackupIdentityRegistry.shared.markOperational()
        let program = Program(name: "Conservé")
        try BackupIdentityRegistry.shared.insertNative(program, into: context)
        try context.save()

        let key = "program|\(program.id.uuidString.lowercased())"
        let invalid = BackupIdentitySnapshotEntry(
            registryKey: key,
            modelType: BackupIdentityModelType.program.rawValue,
            objectUUID: program.id,
            originRaw: BackupIdentityOrigin.synthetic.rawValue,
            evidenceRaw: BackupIdentityEvidence.migrationDerivation.rawValue,
            sourceVersion: 5,
            derivationKeyHash: "not-a-sha256",
            createdAt: Date()
        )
        XCTAssertThrowsError(
            try BackupIdentityRegistry.shared.replaceAllRecords(with: [invalid], in: context)
        )
        XCTAssertEqual(try context.fetch(FetchDescriptor<BackupIdentityRecord>()).count, 1)
    }

    func testRecoveryJournalVerifiesPreparedAndCommittedPhases() throws {
        let backup = NexoraBackup(appVersion: "1.0", appBuild: "5")
        let snapshot = try BackupRecoverySnapshot(backup: backup, identityRecords: [])
        let prepared = try BackupRecoveryJournal(snapshot: snapshot, phase: .prepared)
        let committed = try BackupRecoveryJournal(snapshot: snapshot, phase: .committed)

        XCTAssertEqual(try prepared.verified().phase, .prepared)
        XCTAssertEqual(try committed.verified().phase, .committed)
    }
}
