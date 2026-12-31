import Foundation
import SwiftData
import XCTest
@testable import Nexora

@MainActor
final class WorkoutActiveDurationStoreTests: XCTestCase {
    private enum FileAccessFailure: Error {
        case injectedRead
        case injectedAtomicReplace
    }

    private final class FaultInjectingFileAccess: WorkoutActiveDurationFileAccess {
        var failNextReads = 0
        private(set) var replacementAttempts = 0
        private var failedReplacementAttempts: Set<Int> = []

        func failNextReplacements(_ count: Int) {
            failedReplacementAttempts.formUnion(
                (replacementAttempts + 1)...(replacementAttempts + count)
            )
        }

        func read(from url: URL) throws -> Data {
            if failNextReads > 0 {
                failNextReads -= 1
                throw FileAccessFailure.injectedRead
            }
            return try Data(contentsOf: url)
        }

        func replaceAtomically(at url: URL, with data: Data) throws {
            replacementAttempts += 1
            if failedReplacementAttempts.remove(replacementAttempts) != nil {
                throw FileAccessFailure.injectedAtomicReplace
            }
            try data.write(to: url, options: .atomic)
        }
    }

    private func makeStore(
        in directory: URL,
        fileAccess: (any WorkoutActiveDurationFileAccess)? = nil
    ) throws -> FileWorkoutActiveDurationStore {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return FileWorkoutActiveDurationStore(
            fileURL: directory.appendingPathComponent("workout-active-durations.json"),
            fileAccess: fileAccess
        )
    }

    private func readJournal(at url: URL) throws -> BackupRecoveryJournal {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BackupRecoveryJournal.self, from: Data(contentsOf: url))
    }

    private func makeContainer(at storeURL: URL? = nil) throws -> ModelContainer {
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
        let configuration: ModelConfiguration
        if let storeURL {
            configuration = ModelConfiguration(schema: schema, url: storeURL)
        } else {
            configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        }
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    func testIndependentDurationsPersistAcrossStoreInstances() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstID = UUID()
        let secondID = UUID()
        let store = try makeStore(in: directory)

        try store.save(125.5, for: firstID)
        try store.save(42, for: secondID)

        let reopened = try makeStore(in: directory)
        XCTAssertEqual(try reopened.duration(for: firstID), 125.5)
        XCTAssertEqual(try reopened.duration(for: secondID), 42)
    }

    func testMissingDurationIsNotInventedAndCanRemoveOneMapping() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let retainedID = UUID()
        let removedID = UUID()
        let store = try makeStore(in: directory)

        XCTAssertNil(try store.duration(for: removedID))
        try store.save(10, for: retainedID)
        try store.save(20, for: removedID)
        try store.save(nil, for: removedID)

        XCTAssertEqual(try store.duration(for: retainedID), 10)
        XCTAssertNil(try store.duration(for: removedID))
    }

    func testCorruptStoreIsPreservedAndWritesFailExplicitly() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try makeStore(in: directory)
        let original = Data("not json".utf8)
        try original.write(to: store.fileURL, options: .atomic)

        XCTAssertThrowsError(try store.duration(for: UUID()))
        XCTAssertThrowsError(try store.save(15, for: UUID()))
        XCTAssertEqual(try Data(contentsOf: store.fileURL), original)
    }

    func testInjectedReadAndAtomicReplaceFailuresPreserveLastValidData() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let access = FaultInjectingFileAccess()
        let store = try makeStore(in: directory, fileAccess: access)
        let workoutID = UUID()
        try store.save(30, for: workoutID)

        access.failNextReads = 1
        XCTAssertThrowsError(try store.duration(for: workoutID))
        access.failNextReplacements(1)
        XCTAssertThrowsError(try store.save(45, for: workoutID))
        XCTAssertEqual(try store.duration(for: workoutID), 30)
    }

    func testFailedRestoreAndRollbackKeepJournalUntilNextLaunchRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceStore = try makeStore(in: directory.appendingPathComponent("source"))
        let sourceManager = BackupManager(activeDurationStore: sourceStore)
        let source = try makeContainer()
        let firstID = UUID()
        let secondID = UUID()
        let first = CompletedWorkout(programName: "P", workoutName: "W1")
        first.id = firstID
        let second = CompletedWorkout(programName: "P", workoutName: "W2")
        second.id = secondID
        source.mainContext.insert(first)
        source.mainContext.insert(second)
        try BackupIdentityRegistry.shared.registerNativeMetadata(for: first, in: source.mainContext)
        try BackupIdentityRegistry.shared.registerNativeMetadata(for: second, in: source.mainContext)
        try source.mainContext.save()
        try sourceStore.save(125, for: firstID)
        try sourceStore.save(55, for: secondID)
        let backup = try sourceManager.makeBackup(context: source.mainContext)

        let destinationURL = directory.appendingPathComponent("destination.sqlite")
        var destinationContainer: ModelContainer? = try makeContainer(at: destinationURL)
        let access = FaultInjectingFileAccess()
        let destinationStore = try makeStore(
            in: directory.appendingPathComponent("destination-sidecar"),
            fileAccess: access
        )
        let manager = BackupManager(activeDurationStore: destinationStore)
        let journalURL = directory.appendingPathComponent("restore-journal.json")
        access.failNextReplacements(3)

        XCTAssertThrowsError(
            try manager.restore(
                from: backup,
                context: try XCTUnwrap(destinationContainer).mainContext,
                afterApplying: nil,
                fallbackURLOverride: journalURL,
                preRestoreSnapshotURLOverride: directory.appendingPathComponent("pre-restore.json")
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertEqual(try readJournal(at: journalURL).phase, .prepared)
        XCTAssertTrue(try XCTUnwrap(destinationContainer).mainContext.fetch(FetchDescriptor<CompletedWorkout>()).isEmpty)

        destinationContainer = try makeContainer(at: destinationURL)
        let reopenedStore = try makeStore(
            in: directory.appendingPathComponent("destination-sidecar"),
            fileAccess: access
        )
        let reopenedManager = BackupManager(activeDurationStore: reopenedStore)
        XCTAssertThrowsError(
            try reopenedManager.recoverFromFallback(
                context: try XCTUnwrap(destinationContainer).mainContext,
                journalURL: journalURL,
                afterApplying: { throw BackupManager.BackupRestoreInterruptionForTesting.afterAppliedState }
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertEqual(try readJournal(at: journalURL).phase, .prepared)

        destinationContainer = try makeContainer(at: destinationURL)
        let recoveredStore = try makeStore(
            in: directory.appendingPathComponent("destination-sidecar"),
            fileAccess: access
        )
        let recoveryManager = BackupManager(activeDurationStore: recoveredStore)
        XCTAssertEqual(
            try recoveryManager.recoverFromFallback(context: try XCTUnwrap(destinationContainer).mainContext, journalURL: journalURL),
            .recovered
        )
        XCTAssertTrue(try XCTUnwrap(destinationContainer).mainContext.fetch(FetchDescriptor<CompletedWorkout>()).isEmpty)
        XCTAssertNil(try recoveredStore.duration(for: firstID))
        XCTAssertNil(try recoveredStore.duration(for: secondID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertEqual(
            try recoveryManager.recoverFromFallback(context: try XCTUnwrap(destinationContainer).mainContext, journalURL: journalURL),
            .absent
        )
    }

    func testInterruptionAfterSidecarWriteRecoversOldStateAndCommittedJournalKeepsTarget() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceStore = try makeStore(in: directory.appendingPathComponent("source"))
        let sourceManager = BackupManager(activeDurationStore: sourceStore)
        let source = try makeContainer()
        let workoutID = UUID()
        let workout = CompletedWorkout(programName: "P", workoutName: "Target")
        workout.id = workoutID
        source.mainContext.insert(workout)
        try BackupIdentityRegistry.shared.registerNativeMetadata(for: workout, in: source.mainContext)
        try source.mainContext.save()
        try sourceStore.save(91, for: workoutID)
        let backup = try sourceManager.makeBackup(context: source.mainContext)

        let databaseURL = directory.appendingPathComponent("interruptions.sqlite")
        var container: ModelContainer? = try makeContainer(at: databaseURL)
        let access = FaultInjectingFileAccess()
        let sidecarDirectory = directory.appendingPathComponent("target-sidecar")
        let store = try makeStore(in: sidecarDirectory, fileAccess: access)
        let manager = BackupManager(activeDurationStore: store)
        let journalURL = directory.appendingPathComponent("interruptions-journal.json")
        let fallbackURL = journalURL

        XCTAssertThrowsError(
            try manager.restore(
                from: backup,
                context: try XCTUnwrap(container).mainContext,
                afterApplying: nil,
                fallbackURLOverride: fallbackURL,
                preRestoreSnapshotURLOverride: directory.appendingPathComponent("before-sidecar.json"),
                afterSidecarWriteBeforeSwiftDataCommit: {
                    XCTAssertEqual(try store.duration(for: workoutID), 91)
                    throw BackupManager.BackupRestoreInterruptionForTesting.afterSidecarWriteBeforeSwiftDataCommit
                }
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
        container = nil
        container = try makeContainer(at: databaseURL)
        let sidecarInterruptedManager = BackupManager(
            activeDurationStore: try makeStore(in: sidecarDirectory, fileAccess: access)
        )
        XCTAssertEqual(
            try sidecarInterruptedManager.recoverFromFallback(
                context: try XCTUnwrap(container).mainContext,
                journalURL: journalURL
            ),
            .recovered
        )
        XCTAssertTrue(try XCTUnwrap(container).mainContext.fetch(FetchDescriptor<CompletedWorkout>()).isEmpty)
        XCTAssertNil(try sidecarInterruptedManager.activeDurationStore.duration(for: workoutID))

        XCTAssertThrowsError(
            try manager.restore(
                from: backup,
                context: try XCTUnwrap(container).mainContext,
                afterApplying: {
                    XCTAssertEqual(
                        try XCTUnwrap(container).mainContext.fetchCount(FetchDescriptor<CompletedWorkout>()),
                        1
                    )
                    XCTAssertEqual(try store.duration(for: workoutID), 91)
                    throw BackupManager.BackupRestoreInterruptionForTesting.afterAppliedState
                },
                fallbackURLOverride: fallbackURL,
                preRestoreSnapshotURLOverride: directory.appendingPathComponent("before-target.json")
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
        container = nil

        container = try makeContainer(at: databaseURL)
        let afterApplyManager = BackupManager(
            activeDurationStore: try makeStore(in: sidecarDirectory, fileAccess: access)
        )
        XCTAssertEqual(
            try afterApplyManager.recoverFromFallback(context: try XCTUnwrap(container).mainContext, journalURL: journalURL),
            .recovered
        )
        XCTAssertTrue(try XCTUnwrap(container).mainContext.fetch(FetchDescriptor<CompletedWorkout>()).isEmpty)
        XCTAssertNil(try afterApplyManager.activeDurationStore.duration(for: workoutID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))

        XCTAssertThrowsError(
            try afterApplyManager.restore(
                from: backup,
                context: try XCTUnwrap(container).mainContext,
                afterApplying: nil,
                fallbackURLOverride: fallbackURL,
                preRestoreSnapshotURLOverride: directory.appendingPathComponent("before-committed.json"),
                beforeJournalRemoval: {
                    throw BackupManager.BackupRestoreInterruptionForTesting.beforeJournalRemoval
                }
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertEqual(try readJournal(at: journalURL).phase, .committed)
        container = nil
        container = try makeContainer(at: databaseURL)
        let committedManager = BackupManager(
            activeDurationStore: try makeStore(in: sidecarDirectory, fileAccess: access)
        )
        XCTAssertEqual(
            try committedManager.recoverFromFallback(context: try XCTUnwrap(container).mainContext, journalURL: journalURL),
            .recovered
        )
        XCTAssertEqual(try XCTUnwrap(container).mainContext.fetch(FetchDescriptor<CompletedWorkout>()).map(\.id), [workoutID])
        XCTAssertEqual(try committedManager.activeDurationStore.duration(for: workoutID), 91)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
    }

    func testInterruptionImmediatelyAfterJournalPreparationLeavesRecoverableJournal() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceStore = try makeStore(in: directory.appendingPathComponent("source"))
        let sourceManager = BackupManager(activeDurationStore: sourceStore)
        let source = try makeContainer()
        let workoutID = UUID()
        let workout = CompletedWorkout(programName: "P", workoutName: "Target")
        workout.id = workoutID
        source.mainContext.insert(workout)
        try BackupIdentityRegistry.shared.registerNativeMetadata(for: workout, in: source.mainContext)
        try source.mainContext.save()
        try sourceStore.save(77, for: workoutID)
        let backup = try sourceManager.makeBackup(context: source.mainContext)

        let destinationURL = directory.appendingPathComponent("prepared.sqlite")
        var container: ModelContainer? = try makeContainer(at: destinationURL)
        let sidecarDirectory = directory.appendingPathComponent("prepared-sidecar")
        let store = try makeStore(in: sidecarDirectory)
        let manager = BackupManager(activeDurationStore: store)
        let journalURL = directory.appendingPathComponent("prepared-journal.json")
        XCTAssertThrowsError(
            try manager.restore(
                from: backup,
                context: try XCTUnwrap(container).mainContext,
                afterApplying: nil,
                fallbackURLOverride: journalURL,
                preRestoreSnapshotURLOverride: directory.appendingPathComponent("prepared-snapshot.json"),
                afterJournalPrepared: {
                    throw BackupManager.BackupRestoreInterruptionForTesting.afterPreparedJournal
                }
            )
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalURL.path))
        XCTAssertEqual(try readJournal(at: journalURL).phase, .prepared)
        XCTAssertTrue(try XCTUnwrap(container).mainContext.fetch(FetchDescriptor<CompletedWorkout>()).isEmpty)
        container = nil

        container = try makeContainer(at: destinationURL)
        let recoveryManager = BackupManager(activeDurationStore: try makeStore(in: sidecarDirectory))
        XCTAssertEqual(
            try recoveryManager.recoverFromFallback(context: try XCTUnwrap(container).mainContext, journalURL: journalURL),
            .recovered
        )
        XCTAssertTrue(try XCTUnwrap(container).mainContext.fetch(FetchDescriptor<CompletedWorkout>()).isEmpty)
        XCTAssertNil(try recoveryManager.activeDurationStore.duration(for: workoutID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journalURL.path))
    }

    func testInvalidDurationDoesNotChangeExistingData() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workoutID = UUID()
        let store = try makeStore(in: directory)
        try store.save(30, for: workoutID)

        XCTAssertThrowsError(try store.save(.nan, for: workoutID))
        XCTAssertEqual(try store.duration(for: workoutID), 30)
    }

    func testRestoreDurationReplacementClearsStaleUUIDAndRepeatsSafely() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try makeStore(in: directory)
        let manager = BackupManager(activeDurationStore: store)
        let source = try makeContainer()
        let firstID = UUID()
        let secondID = UUID()
        let first = CompletedWorkout(programName: "P", workoutName: "W1")
        first.id = firstID
        let second = CompletedWorkout(programName: "P", workoutName: "W2")
        second.id = secondID
        source.mainContext.insert(first)
        source.mainContext.insert(second)
        try BackupIdentityRegistry.shared.registerNativeMetadata(for: first, in: source.mainContext)
        try BackupIdentityRegistry.shared.registerNativeMetadata(for: second, in: source.mainContext)
        try source.mainContext.save()
        try store.save(125, for: firstID)

        let backup = try manager.makeBackup(context: source.mainContext)
        XCTAssertEqual(backup.workouts.first(where: { $0.id == firstID })?.activeDurationSeconds, 125)
        XCTAssertNil(backup.workouts.first(where: { $0.id == secondID })?.activeDurationSeconds)

        try store.save(999, for: secondID)
        let destination = try makeContainer()
        let fallbackURL = directory.appendingPathComponent("restore-fallback.json")
        try manager.restore(
            from: backup,
            context: destination.mainContext,
            afterApplying: nil,
            fallbackURLOverride: fallbackURL,
            preRestoreSnapshotURLOverride: directory.appendingPathComponent("pre-restore.json")
        )

        XCTAssertEqual(try store.duration(for: firstID), 125)
        XCTAssertNil(try store.duration(for: secondID))
        try manager.restore(
            from: backup,
            context: destination.mainContext,
            afterApplying: nil,
            fallbackURLOverride: fallbackURL,
            preRestoreSnapshotURLOverride: directory.appendingPathComponent("pre-restore-again.json")
        )
        XCTAssertEqual(try store.duration(for: firstID), 125)
        XCTAssertNil(try store.duration(for: secondID))
        XCTAssertEqual(try destination.mainContext.fetchCount(FetchDescriptor<CompletedWorkout>()), 2)
    }

    func testBackupWorkoutDurationRoundTripsAndLegacyBackupDecodesWithoutDuration() throws {
        let workoutID = UUID()
        let current = BackupWorkout(
            id: workoutID,
            date: Date(timeIntervalSince1970: 100),
            startedAt: Date(timeIntervalSince1970: 90),
            finishedAt: Date(timeIntervalSince1970: 150),
            programName: "P",
            workoutName: "W",
            exercises: [],
            activeDurationSeconds: 47.25
        )
        let encoded = try JSONEncoder().encode(current)
        let decoded = try JSONDecoder().decode(BackupWorkout.self, from: encoded)
        XCTAssertEqual(decoded.id, workoutID)
        XCTAssertEqual(decoded.activeDurationSeconds, 47.25)

        let legacy = Data("""
        {"id":"\(workoutID.uuidString)","date":-978307100,"startedAt":-978307110,"finishedAt":-978307050,"programName":"P","workoutName":"W","exercises":[]}
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(BackupWorkout.self, from: legacy)
        XCTAssertNil(decodedLegacy.activeDurationSeconds)
    }
}
