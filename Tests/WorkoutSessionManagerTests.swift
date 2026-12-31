import XCTest
import SwiftData
@testable import Nexora

@MainActor
final class WorkoutSessionManagerTests: XCTestCase {
    private final class TestClock {
        var monotonic: TimeInterval = 10
        var wall = Date(timeIntervalSince1970: 1_700_000_000)

        func advance(_ seconds: TimeInterval) {
            monotonic += seconds
            wall = wall.addingTimeInterval(seconds)
        }
    }

    private final class MemorySnapshotStore: WorkoutSessionSnapshotStore {
        var snapshot: WorkoutSessionSnapshot?
        var saveCount = 0
        var failNextSave = false

        func load() throws -> WorkoutSessionSnapshot? { snapshot }

        func save(_ snapshot: WorkoutSessionSnapshot) throws {
            saveCount += 1
            if failNextSave {
                failNextSave = false
                throw SnapshotStoreTestError.writeFailed
            }
            self.snapshot = snapshot
        }

        func remove() throws { snapshot = nil }
    }

    private final class MemoryActiveDurationStore: WorkoutActiveDurationStore {
        var durations: [UUID: TimeInterval] = [:]
        var failNextSave = false

        func duration(for workoutID: UUID) throws -> TimeInterval? {
            durations[workoutID]
        }

        func save(_ duration: TimeInterval?, for workoutID: UUID) throws {
            if failNextSave {
                failNextSave = false
                throw SnapshotStoreTestError.writeFailed
            }
            if let duration {
                durations[workoutID] = duration
            } else {
                durations.removeValue(forKey: workoutID)
            }
        }
        func replaceAll(_ replacement: [UUID: TimeInterval]) throws {
            if failNextSave {
                failNextSave = false
                throw SnapshotStoreTestError.writeFailed
            }
            durations = replacement
        }
    }

    private enum SnapshotStoreTestError: Error {
        case writeFailed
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
        let container = try ModelContainer(for: schema, configurations: [configuration])
        BackupIdentityRegistry.shared.markOperational()
        return container
    }

    private func makeTemplate(in context: ModelContext) throws -> WorkoutTemplate {
        let program = Program(name: "Force")
        let workout = WorkoutTemplate(name: "Haut du corps")
        workout.program = program
        let exercise = ExerciseTemplate(name: "Développé", targetSets: 2, targetReps: "8", displayOrder: 0)
        exercise.workout = workout
        context.insert(program)
        try context.save()
        return workout
    }

    private func makeManager(
        store: MemorySnapshotStore,
        activeDurationStore: MemoryActiveDurationStore? = nil,
        clock: TestClock
    ) -> WorkoutSessionManager {
        WorkoutSessionManager(
            snapshotStore: store,
            activeDurationStore: activeDurationStore ?? MemoryActiveDurationStore(),
            monotonicNow: { clock.monotonic },
            wallClockNow: { clock.wall }
        )
    }

    private func insertFinishedWorkout(
        in context: ModelContext,
        exerciseName: String = "Développé",
        weight: Double = 80,
        reps: Int = 8
    ) throws -> CompletedWorkout {
        let workout = CompletedWorkout(programName: "Force", workoutName: "Ancienne séance")
        workout.date = Date(timeIntervalSince1970: 1_600_000_000)
        workout.finishedAt = workout.date.addingTimeInterval(3600)
        let exercise = CompletedExercise(exerciseName: exerciseName, displayOrder: 0)
        exercise.workout = workout
        let set = CompletedSet(weight: weight, reps: reps, setNumber: 1)
        set.exercise = exercise
        context.insert(workout)
        try context.save()
        return workout
    }

    func testStartIsIdempotentAndCarriesForwardSets() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let template = try makeTemplate(in: context)
        _ = try insertFinishedWorkout(in: context)
        let store = MemorySnapshotStore()
        let manager = makeManager(store: store, clock: TestClock())

        let first = try manager.start(from: template, in: context)
        let second = try manager.start(from: template, in: context)

        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(manager.state, .running)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).count, 2)
        let exercise = try XCTUnwrap(first.exercises.first)
        XCTAssertEqual(exercise.sets.count, 2)
        XCTAssertEqual(exercise.sets.first(where: { $0.setNumber == 1 })?.weight, 80)
        XCTAssertEqual(exercise.sets.first(where: { $0.setNumber == 1 })?.reps, 8)
    }

    func testPauseResumeAndActiveDurationExcludePausedTime() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let template = try makeTemplate(in: context)
        let store = MemorySnapshotStore()
        let clock = TestClock()
        let manager = makeManager(store: store, clock: clock)
        let workout = try manager.start(from: template, in: context)

        clock.advance(5)
        try manager.pause()
        try manager.pause()
        XCTAssertEqual(manager.state, .paused)
        XCTAssertEqual(manager.activeDurationSeconds, 5, accuracy: 0.001)

        clock.advance(100)
        XCTAssertEqual(manager.activeDurationSeconds, 5, accuracy: 0.001)
        XCTAssertEqual(manager.pausedDurationSeconds, 100, accuracy: 0.001)
        try manager.resume()
        try manager.resume()
        clock.advance(7)
        XCTAssertEqual(manager.activeDurationSeconds, 12, accuracy: 0.001)
        try manager.pause()
        clock.advance(60)
        try manager.resume()
        clock.advance(3)
        XCTAssertEqual(manager.activeDurationSeconds, 15, accuracy: 0.001)
        try manager.saveProgress(in: context)

        let set = try XCTUnwrap(workout.exercises.first?.sets.first)
        set.weight = 95
        set.reps = 6
        try manager.saveProgress(in: context)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).count, 1)
        XCTAssertEqual(workout.exercises.first?.sets.first?.weight, 95)
        XCTAssertEqual(workout.exercises.first?.sets.first?.reps, 6)
        XCTAssertEqual(store.snapshot?.phase, .running)
    }

    func testCancelRemovesOnlyTheUnfinishedWorkout() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let template = try makeTemplate(in: context)
        let finished = try insertFinishedWorkout(in: context)
        let store = MemorySnapshotStore()
        let manager = makeManager(store: store, clock: TestClock())
        let active = try manager.start(from: template, in: context)

        try manager.cancel(in: context)

        XCTAssertEqual(manager.state, .idle)
        XCTAssertNil(manager.activeWorkout)
        XCTAssertNil(store.snapshot)
        let remaining = try context.fetch(FetchDescriptor<CompletedWorkout>())
        XCTAssertEqual(remaining.map(\.id), [finished.id])
        XCTAssertFalse(remaining.contains(where: { $0.id == active.id }))
    }

    func testFinishIsIdempotentAndLeavesSessionFinished() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let template = try makeTemplate(in: context)
        let store = MemorySnapshotStore()
        let activeDurations = MemoryActiveDurationStore()
        let clock = TestClock()
        let manager = makeManager(store: store, activeDurationStore: activeDurations, clock: clock)
        let workout = try manager.start(from: template, in: context)
        clock.advance(9)

        try manager.finish(in: context)
        try manager.finish(in: context)

        XCTAssertEqual(manager.state, .finished)
        XCTAssertNotNil(workout.finishedAt)
        XCTAssertEqual(manager.activeDurationSeconds, 9, accuracy: 0.001)
        XCTAssertEqual(try activeDurations.duration(for: workout.id), 9)
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).count, 1)
    }

    func testRecoveryAfterUnexpectedClosureRestoresPausedSessionWithoutCountingDowntime() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let template = try makeTemplate(in: context)
        let store = MemorySnapshotStore()
        let firstClock = TestClock()
        let firstManager = makeManager(store: store, clock: firstClock)
        let workout = try firstManager.start(from: template, in: context)
        firstClock.advance(4)
        try firstManager.saveProgress(in: context)

        let recoveryClock = TestClock()
        recoveryClock.monotonic = 900
        recoveryClock.wall = firstClock.wall.addingTimeInterval(30)
        let recovered = makeManager(store: store, clock: recoveryClock)
        recovered.recover(context: context)

        XCTAssertEqual(recovered.activeWorkout?.id, workout.id)
        XCTAssertEqual(recovered.state, .paused)
        XCTAssertEqual(recovered.activeDurationSeconds, 4, accuracy: 0.001)
        XCTAssertEqual(recovered.pausedDurationSeconds, 30, accuracy: 0.001)
        try recovered.resume()
        recoveryClock.advance(6)
        XCTAssertEqual(recovered.activeDurationSeconds, 10, accuracy: 0.001)
    }

    func testRecoveryOfFinishedWorkoutDoesNotCreateAnotherSession() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let template = try makeTemplate(in: context)
        let store = MemorySnapshotStore()
        let clock = TestClock()
        let firstManager = makeManager(store: store, clock: clock)
        let workout = try firstManager.start(from: template, in: context)
        clock.advance(11)
        try firstManager.finish(in: context)
        store.snapshot = WorkoutSessionSnapshot(
            workoutID: workout.id,
            phase: .finishing,
            activeDurationSeconds: 11,
            pausedDurationSeconds: 0,
            savedAt: clock.wall
        )

        let activeDurations = MemoryActiveDurationStore()
        let recovered = makeManager(store: store, activeDurationStore: activeDurations, clock: clock)
        recovered.recover(context: context)

        XCTAssertEqual(recovered.state, .finished)
        XCTAssertEqual(recovered.activeWorkout?.id, workout.id)
        XCTAssertEqual(try activeDurations.duration(for: workout.id), 11)
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).count, 1)
    }

    func testOrphanSnapshotIsDiscardedWithoutDeletingWorkoutData() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let workout = try insertFinishedWorkout(in: context)
        let store = MemorySnapshotStore()
        store.snapshot = WorkoutSessionSnapshot(
            workoutID: UUID(),
            phase: .paused,
            activeDurationSeconds: 2,
            pausedDurationSeconds: 1,
            savedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let manager = makeManager(store: store, clock: TestClock())

        manager.recover(context: context)

        XCTAssertEqual(manager.state, .idle)
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).map(\.id), [workout.id])
    }

    func testConcurrentProgressSavesRemainSerializedAndDurable() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let template = try makeTemplate(in: context)
        let store = MemorySnapshotStore()
        let manager = makeManager(store: store, clock: TestClock())
        _ = try manager.start(from: template, in: context)

        let saves = (0..<20).map { _ in
            Task { @MainActor in try manager.saveProgress(in: context) }
        }
        for save in saves { try await save.value }

        XCTAssertEqual(store.saveCount, 22)
        XCTAssertEqual(store.snapshot?.phase, .running)
    }

    func testRecoveryAdoptsLegacyUnfinishedWorkoutWithoutDuplicatingIt() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let template = try makeTemplate(in: context)
        let legacyWorkout = CompletedWorkout(programName: "Force", workoutName: "Séance legacy")
        context.insert(legacyWorkout)
        try context.save()
        let store = MemorySnapshotStore()
        let manager = makeManager(store: store, clock: TestClock())

        manager.recover(context: context)
        let resumed = try manager.start(from: template, in: context)

        XCTAssertEqual(manager.state, .paused)
        XCTAssertEqual(resumed.id, legacyWorkout.id)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).count, 1)
    }

    func testFileSnapshotStoreRoundTripsVersionedSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileWorkoutSessionSnapshotStore(
            fileURL: directory.appendingPathComponent("active-session.json")
        )
        let snapshot = WorkoutSessionSnapshot(
            workoutID: UUID(),
            phase: .paused,
            activeDurationSeconds: 123.5,
            pausedDurationSeconds: 42,
            savedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        try store.save(snapshot)

        XCTAssertEqual(try store.load(), snapshot)
    }

    func testInvalidTransitionsAreRejected() throws {
        let store = MemorySnapshotStore()
        let manager = makeManager(store: store, clock: TestClock())

        XCTAssertThrowsError(try manager.pause())
        XCTAssertThrowsError(try manager.resume())
        XCTAssertThrowsError(try manager.finish(in: try makeContainer().mainContext))
        XCTAssertEqual(manager.state, .idle)
    }

    func testFinishSnapshotWriteFailureKeepsTheWorkoutOpen() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let template = try makeTemplate(in: context)
        let store = MemorySnapshotStore()
        let manager = makeManager(store: store, clock: TestClock())
        let workout = try manager.start(from: template, in: context)
        store.failNextSave = true

        XCTAssertThrowsError(try manager.finish(in: context))

        XCTAssertEqual(manager.state, .running)
        XCTAssertNil(workout.finishedAt)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CompletedWorkout>()).count, 1)
    }

    func testActiveDurationStoreFailureKeepsWorkoutOpenAndAllowsRetry() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let template = try makeTemplate(in: context)
        let activeDurations = MemoryActiveDurationStore()
        let manager = makeManager(
            store: MemorySnapshotStore(),
            activeDurationStore: activeDurations,
            clock: TestClock()
        )
        let workout = try manager.start(from: template, in: context)
        activeDurations.failNextSave = true

        XCTAssertThrowsError(try manager.finish(in: context))
        XCTAssertEqual(manager.state, .running)
        XCTAssertNil(workout.finishedAt)

        try manager.finish(in: context)
        XCTAssertNotNil(workout.finishedAt)
        XCTAssertNotNil(try activeDurations.duration(for: workout.id))
    }

    func testLegacyFinishedWorkoutDoesNotReceiveInventedActiveDuration() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let legacyWorkout = try insertFinishedWorkout(in: context)
        let activeDurations = MemoryActiveDurationStore()
        let manager = makeManager(
            store: MemorySnapshotStore(),
            activeDurationStore: activeDurations,
            clock: TestClock()
        )

        manager.recover(context: context)

        XCTAssertNil(try activeDurations.duration(for: legacyWorkout.id))
        XCTAssertEqual(manager.state, .idle)
    }

    func testFileActiveDurationStoreRoundTrips() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileWorkoutActiveDurationStore(
            fileURL: directory.appendingPathComponent("active-durations.json")
        )
        let workoutID = UUID()

        try store.save(321.5, for: workoutID)

        XCTAssertEqual(try store.duration(for: workoutID), 321.5)
    }

    func testSnapshotWriteFailureDoesNotPauseRunningSession() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let template = try makeTemplate(in: context)
        let store = MemorySnapshotStore()
        let manager = makeManager(store: store, clock: TestClock())
        _ = try manager.start(from: template, in: context)
        store.failNextSave = true

        XCTAssertThrowsError(try manager.pause())

        XCTAssertEqual(manager.state, .running)
    }
}
