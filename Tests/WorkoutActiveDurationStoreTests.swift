import Foundation
import SwiftData
import XCTest
@testable import Nexora

@MainActor
final class WorkoutActiveDurationStoreTests: XCTestCase {
    private func makeStore(in directory: URL) throws -> FileWorkoutActiveDurationStore {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return FileWorkoutActiveDurationStore(
            fileURL: directory.appendingPathComponent("workout-active-durations.json")
        )
    }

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
