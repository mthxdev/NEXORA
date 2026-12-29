import Combine
import Foundation
import SwiftData

enum WorkoutSessionState: String, Equatable, Hashable {
    case idle
    case preparing
    case running
    case paused
    case resuming
    case finishing
    case finished
    case failed
}

enum WorkoutSessionSnapshotPhase: String, Codable, Equatable {
    case preparing
    case running
    case paused
    case finishing
}

struct WorkoutSessionSnapshot: Codable, Equatable {
    static let currentVersion = 1

    let version: Int
    let workoutID: UUID
    let phase: WorkoutSessionSnapshotPhase
    let activeDurationSeconds: TimeInterval
    let pausedDurationSeconds: TimeInterval
    let savedAt: Date

    init(
        version: Int = Self.currentVersion,
        workoutID: UUID,
        phase: WorkoutSessionSnapshotPhase,
        activeDurationSeconds: TimeInterval,
        pausedDurationSeconds: TimeInterval,
        savedAt: Date
    ) {
        self.version = version
        self.workoutID = workoutID
        self.phase = phase
        self.activeDurationSeconds = activeDurationSeconds
        self.pausedDurationSeconds = pausedDurationSeconds
        self.savedAt = savedAt
    }

    func validate() throws {
        guard version == Self.currentVersion else {
            throw WorkoutSessionManagerError.unsupportedSnapshotVersion(version)
        }
        guard activeDurationSeconds.isFinite, activeDurationSeconds >= 0,
              pausedDurationSeconds.isFinite, pausedDurationSeconds >= 0,
              savedAt.timeIntervalSince1970.isFinite else {
            throw WorkoutSessionManagerError.invalidSnapshot
        }
    }
}

@MainActor
protocol WorkoutSessionSnapshotStore: AnyObject {
    func load() throws -> WorkoutSessionSnapshot?
    func save(_ snapshot: WorkoutSessionSnapshot) throws
    func remove() throws
}

@MainActor
final class FileWorkoutSessionSnapshotStore: WorkoutSessionSnapshotStore {
    let fileURL: URL

    init(
        fileURL: URL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
            .appendingPathComponent("Nexora", isDirectory: true)
            .appendingPathComponent("workout-session.json", isDirectory: false)
    ) {
        self.fileURL = fileURL
    }

    func load() throws -> WorkoutSessionSnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(WorkoutSessionSnapshot.self, from: data)
        try snapshot.validate()
        return snapshot
    }

    func save(_ snapshot: WorkoutSessionSnapshot) throws {
        try snapshot.validate()
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(snapshot).write(to: fileURL, options: .atomic)
    }

    func remove() throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.removeItem(at: fileURL)
    }
}

enum WorkoutSessionManagerError: Error, LocalizedError {
    case invalidTransition(from: WorkoutSessionState, to: WorkoutSessionState)
    case noActiveWorkout
    case anotherWorkoutIsActive
    case unsupportedSnapshotVersion(Int)
    case invalidSnapshot

    var errorDescription: String? {
        switch self {
        case .invalidTransition(let from, let to):
            return "Transition de séance invalide : \(from.rawValue) → \(to.rawValue)."
        case .noActiveWorkout:
            return "Aucune séance active à modifier."
        case .anotherWorkoutIsActive:
            return "Une autre séance est déjà ouverte."
        case .unsupportedSnapshotVersion(let version):
            return "Version de snapshot de séance non prise en charge : \(version)."
        case .invalidSnapshot:
            return "Le snapshot de séance contient des durées ou une date invalides."
        }
    }
}

@MainActor
final class WorkoutSessionManager: ObservableObject {
    @Published private(set) var state: WorkoutSessionState = .idle
    @Published private(set) var activeWorkout: CompletedWorkout?
    @Published private(set) var lastError: String?

    private let snapshotStore: any WorkoutSessionSnapshotStore
    private let activeDurationStore: any WorkoutActiveDurationStore
    private let monotonicNow: () -> TimeInterval
    private let wallClockNow: () -> Date

    private var accumulatedActiveSeconds: TimeInterval = 0
    private var accumulatedPausedSeconds: TimeInterval = 0
    private var runningBeganAt: TimeInterval?
    private var pausedBeganAt: TimeInterval?

    init(
        snapshotStore: (any WorkoutSessionSnapshotStore)? = nil,
        activeDurationStore: (any WorkoutActiveDurationStore)? = nil,
        monotonicNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        wallClockNow: @escaping () -> Date = { Date() }
    ) {
        self.snapshotStore = snapshotStore ?? FileWorkoutSessionSnapshotStore()
        self.activeDurationStore = activeDurationStore ?? FileWorkoutActiveDurationStore.shared
        self.monotonicNow = monotonicNow
        self.wallClockNow = wallClockNow
    }

    var activeDurationSeconds: TimeInterval {
        let runningSeconds: TimeInterval
        if state == .running || state == .resuming {
            runningSeconds = elapsed(since: runningBeganAt)
        } else {
            runningSeconds = 0
        }
        return accumulatedActiveSeconds + runningSeconds
    }

    var pausedDurationSeconds: TimeInterval {
        guard state == .paused else { return accumulatedPausedSeconds }
        return accumulatedPausedSeconds + elapsed(since: pausedBeganAt)
    }

    /// Restores only from SwiftData's stable workout ID. Process downtime is always paused time.
    func recover(context: ModelContext) {
        resetInMemorySession()
        lastError = nil

        let snapshot: WorkoutSessionSnapshot?
        do {
            snapshot = try snapshotStore.load()
            try snapshot?.validate()
        } catch {
            lastError = error.localizedDescription
            recoverUnfinishedWorkout(in: context, persistSnapshot: false)
            return
        }

        do {
            let workouts = try context.fetch(FetchDescriptor<CompletedWorkout>())
            if let snapshot,
               let workout = workouts.first(where: { $0.id == snapshot.workoutID }) {
                if workout.finishedAt != nil {
                    do {
                        try activeDurationStore.save(snapshot.activeDurationSeconds, for: workout.id)
                        try snapshotStore.remove()
                    } catch {
                        lastError = error.localizedDescription
                    }
                    if let unfinished = mostRecentUnfinishedWorkout(in: workouts) {
                        restorePaused(unfinished, activeSeconds: 0, pausedSeconds: 0, persistSnapshot: true)
                    } else {
                        activeWorkout = workout
                        accumulatedActiveSeconds = snapshot.activeDurationSeconds
                        accumulatedPausedSeconds = snapshot.pausedDurationSeconds
                        try? transition(to: .finished)
                    }
                    return
                }

                let downtime = max(0, wallClockNow().timeIntervalSince(snapshot.savedAt))
                restorePaused(
                    workout,
                    activeSeconds: snapshot.activeDurationSeconds,
                    pausedSeconds: snapshot.pausedDurationSeconds + downtime,
                    persistSnapshot: true
                )
                return
            }

            // An ID without a matching SwiftData row is an orphan; never delete workout data.
            if snapshot != nil {
                try? snapshotStore.remove()
            }
            recoverUnfinishedWorkout(in: context, persistSnapshot: true, workouts: workouts)
        } catch {
            lastError = error.localizedDescription
            try? transition(to: .failed)
        }
    }

    /// Starts once, or adopts the existing unfinished record instead of creating a duplicate.
    @discardableResult
    func start(from template: WorkoutTemplate, in context: ModelContext) throws -> CompletedWorkout {
        if let activeWorkout, activeWorkout.finishedAt == nil,
           state == .running || state == .paused || state == .resuming {
            return activeWorkout
        }

        try ensureNoUnfinishedSessionOtherThanCurrent(in: context)
        let existing = try mostRecentUnfinishedWorkout(in: context)
        if let existing {
            restorePaused(existing, activeSeconds: 0, pausedSeconds: 0, persistSnapshot: true)
            return existing
        }

        if context.hasChanges { try context.save() }
        try transition(to: .preparing)

        let workout = CompletedWorkout(
            programName: template.program?.name ?? "Sans programme",
            workoutName: template.name
        )
        do {
            try saveSnapshot(for: workout, phase: .preparing, activeSeconds: 0, pausedSeconds: 0)
        } catch {
            lastError = error.localizedDescription
            try? transition(to: .failed)
            throw error
        }

        do {
            let completedExercises = try makeCompletedExercises(from: template, in: context)
            try context.transaction {
                try BackupIdentityRegistry.shared.insertNative(workout, into: context)
                for exercise in completedExercises {
                    exercise.workout = workout
                    try BackupIdentityRegistry.shared.insertNative(exercise, into: context)
                    for set in exercise.sets {
                        set.exercise = exercise
                        try BackupIdentityRegistry.shared.insertNative(set, into: context)
                    }
                }
            }
        } catch {
            try? snapshotStore.remove()
            lastError = error.localizedDescription
            try? transition(to: .failed)
            throw error
        }

        activeWorkout = workout
        accumulatedActiveSeconds = 0
        accumulatedPausedSeconds = 0
        runningBeganAt = monotonicNow()
        pausedBeganAt = nil

        do {
            try saveSnapshot(for: workout, phase: .running, activeSeconds: 0, pausedSeconds: 0)
            try transition(to: .running)
        } catch {
            accumulatedActiveSeconds = 0
            runningBeganAt = nil
            pausedBeganAt = monotonicNow()
            try? transition(to: .paused)
            lastError = error.localizedDescription
            return workout
        }
        lastError = nil
        return workout
    }

    /// Adopts an unfinished SwiftData row supplied by an existing navigation route.
    @discardableResult
    func adopt(_ workout: CompletedWorkout, in context: ModelContext) throws -> CompletedWorkout {
        if activeWorkout?.id == workout.id { return workout }
        if let activeWorkout, activeWorkout.finishedAt == nil, activeWorkout.id != workout.id {
            throw WorkoutSessionManagerError.anotherWorkoutIsActive
        }
        if workout.finishedAt != nil {
            activeWorkout = workout
            accumulatedActiveSeconds = 0
            accumulatedPausedSeconds = 0
            runningBeganAt = nil
            pausedBeganAt = nil
            try transition(to: .finished)
            return workout
        }
        guard try mostRecentUnfinishedWorkout(in: context)?.id == workout.id else {
            throw WorkoutSessionManagerError.noActiveWorkout
        }
        restorePaused(workout, activeSeconds: 0, pausedSeconds: 0, persistSnapshot: true)
        return workout
    }

    func pause() throws {
        guard state != .paused else { return }
        guard state == .running, let workout = activeWorkout else {
            throw WorkoutSessionManagerError.invalidTransition(from: state, to: .paused)
        }
        let activeSeconds = activeDurationSeconds
        let pausedSeconds = accumulatedPausedSeconds
        try saveSnapshot(for: workout, phase: .paused, activeSeconds: activeSeconds, pausedSeconds: pausedSeconds)
        accumulatedActiveSeconds = activeSeconds
        runningBeganAt = nil
        pausedBeganAt = monotonicNow()
        try transition(to: .paused)
        lastError = nil
    }

    func resume() throws {
        guard state != .running else { return }
        guard state == .paused, let workout = activeWorkout else {
            throw WorkoutSessionManagerError.invalidTransition(from: state, to: .resuming)
        }
        let activeSeconds = activeDurationSeconds
        let pausedSeconds = pausedDurationSeconds
        try transition(to: .resuming)
        do {
            try saveSnapshot(
                for: workout,
                phase: .running,
                activeSeconds: activeSeconds,
                pausedSeconds: pausedSeconds
            )
        } catch {
            try? transition(to: .paused)
            lastError = error.localizedDescription
            throw error
        }
        accumulatedActiveSeconds = activeSeconds
        accumulatedPausedSeconds = pausedSeconds
        runningBeganAt = monotonicNow()
        pausedBeganAt = nil
        try transition(to: .running)
        lastError = nil
    }

    /// Persists edited exercises and a monotonic elapsed-time checkpoint.
    func saveProgress(in context: ModelContext) throws {
        guard let workout = activeWorkout, state == .running || state == .paused else {
            throw WorkoutSessionManagerError.noActiveWorkout
        }
        try BackupIdentityRegistry.shared.ensureOperational()
        if context.hasChanges { try context.save() }
        let phase: WorkoutSessionSnapshotPhase = state == .paused ? .paused : .running
        do {
            try saveSnapshot(
                for: workout,
                phase: phase,
                activeSeconds: activeDurationSeconds,
                pausedSeconds: pausedDurationSeconds
            )
        } catch {
            lastError = error.localizedDescription
            throw error
        }
        lastError = nil
    }

    /// Finalization is idempotent and commits the finished marker before removing recovery state.
    func finish(in context: ModelContext) throws {
        guard let workout = activeWorkout else { throw WorkoutSessionManagerError.noActiveWorkout }
        if state == .finished || workout.finishedAt != nil {
            try? transition(to: .finished)
            try? snapshotStore.remove()
            return
        }
        guard state == .running || state == .paused else {
            throw WorkoutSessionManagerError.invalidTransition(from: state, to: .finishing)
        }

        try BackupIdentityRegistry.shared.ensureOperational()
        if context.hasChanges { try context.save() }
        let activeSeconds = activeDurationSeconds
        let pausedSeconds = pausedDurationSeconds
        let previousState = state
        try saveSnapshot(
            for: workout,
            phase: .finishing,
            activeSeconds: activeSeconds,
            pausedSeconds: pausedSeconds
        )
        try transition(to: .finishing)
        let previousFinishedAt = workout.finishedAt
        workout.finishedAt = wallClockNow()
        do {
            try activeDurationStore.save(activeSeconds, for: workout.id)
            try context.save()
        } catch {
            context.rollback()
            workout.finishedAt = previousFinishedAt
            try? transition(to: previousState)
            try? saveSnapshot(
                for: workout,
                phase: previousState == .paused ? .paused : .running,
                activeSeconds: activeSeconds,
                pausedSeconds: pausedSeconds
            )
            lastError = error.localizedDescription
            throw error
        }

        accumulatedActiveSeconds = activeSeconds
        accumulatedPausedSeconds = pausedSeconds
        runningBeganAt = nil
        pausedBeganAt = nil
        try transition(to: .finished)
        try? snapshotStore.remove()
        lastError = nil
    }

    /// Cancels and removes only the active workout and its tracked children.
    func cancel(in context: ModelContext) throws {
        guard let workout = activeWorkout else { return }
        guard workout.finishedAt == nil, state != .finished else {
            throw WorkoutSessionManagerError.invalidTransition(from: state, to: .idle)
        }
        try BackupIdentityRegistry.shared.ensureOperational()
        if context.hasChanges { try context.save() }
        try context.transaction {
            try BackupIdentityRegistry.shared.deleteTracked(workout, from: context)
        }
        activeWorkout = nil
        accumulatedActiveSeconds = 0
        accumulatedPausedSeconds = 0
        runningBeganAt = nil
        pausedBeganAt = nil
        try transition(to: .idle)
        try? snapshotStore.remove()
        lastError = nil
    }

    private func makeCompletedExercises(
        from template: WorkoutTemplate,
        in context: ModelContext
    ) throws -> [CompletedExercise] {
        let previousWorkouts = try context.fetch(
            FetchDescriptor<CompletedWorkout>(sortBy: [SortDescriptor(\.date, order: .reverse)])
        )
        let priorFinishedWorkouts = previousWorkouts.filter { $0.finishedAt != nil }
        return template.exercises
            .sorted { $0.displayOrder < $1.displayOrder }
            .enumerated()
            .map { index, exerciseTemplate in
                let exercise = CompletedExercise(
                    exerciseName: exerciseTemplate.name,
                    displayOrder: index
                )
                let previousExercise = priorFinishedWorkouts
                    .lazy
                    .compactMap { workout in
                        workout.exercises.first { $0.exerciseName == exerciseTemplate.name }
                    }
                    .first
                if exerciseTemplate.targetSets > 0 {
                    for setNumber in 1...exerciseTemplate.targetSets {
                        let previousSet = previousExercise?.sets.first { $0.setNumber == setNumber }
                        let set = CompletedSet(
                            weight: previousSet?.weight ?? 0,
                            reps: previousSet?.reps ?? 0,
                            setNumber: setNumber
                        )
                        set.exercise = exercise
                    }
                }
                return exercise
            }
    }

    private func ensureNoUnfinishedSessionOtherThanCurrent(in context: ModelContext) throws {
        guard let current = activeWorkout, current.finishedAt == nil else { return }
        let unfinished = try context.fetch(
            FetchDescriptor<CompletedWorkout>(predicate: #Predicate { $0.finishedAt == nil })
        )
        if unfinished.contains(where: { $0.id != current.id }) {
            throw WorkoutSessionManagerError.anotherWorkoutIsActive
        }
    }

    private func mostRecentUnfinishedWorkout(in context: ModelContext) throws -> CompletedWorkout? {
        let workouts = try context.fetch(
            FetchDescriptor<CompletedWorkout>(
                predicate: #Predicate { $0.finishedAt == nil },
                sortBy: [SortDescriptor(\.date, order: .reverse)]
            )
        )
        return workouts.first
    }

    private func mostRecentUnfinishedWorkout(in workouts: [CompletedWorkout]) -> CompletedWorkout? {
        workouts
            .filter { $0.finishedAt == nil }
            .sorted { $0.date > $1.date }
            .first
    }

    private func recoverUnfinishedWorkout(
        in context: ModelContext,
        persistSnapshot: Bool,
        workouts knownWorkouts: [CompletedWorkout]? = nil
    ) {
        do {
            let workouts: [CompletedWorkout]
            if let knownWorkouts {
                workouts = knownWorkouts
            } else {
                workouts = try context.fetch(FetchDescriptor<CompletedWorkout>())
            }
            guard let workout = mostRecentUnfinishedWorkout(in: workouts) else { return }
            restorePaused(workout, activeSeconds: 0, pausedSeconds: 0, persistSnapshot: persistSnapshot)
        } catch {
            lastError = error.localizedDescription
            try? transition(to: .failed)
        }
    }

    private func restorePaused(
        _ workout: CompletedWorkout,
        activeSeconds: TimeInterval,
        pausedSeconds: TimeInterval,
        persistSnapshot: Bool
    ) {
        activeWorkout = workout
        accumulatedActiveSeconds = activeSeconds
        accumulatedPausedSeconds = pausedSeconds
        runningBeganAt = nil
        pausedBeganAt = monotonicNow()
        do {
            try transition(to: .paused)
            if persistSnapshot {
                try saveSnapshot(
                    for: workout,
                    phase: .paused,
                    activeSeconds: activeSeconds,
                    pausedSeconds: pausedSeconds
                )
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func saveSnapshot(
        for workout: CompletedWorkout,
        phase: WorkoutSessionSnapshotPhase,
        activeSeconds: TimeInterval,
        pausedSeconds: TimeInterval
    ) throws {
        let snapshot = WorkoutSessionSnapshot(
            workoutID: workout.id,
            phase: phase,
            activeDurationSeconds: activeSeconds,
            pausedDurationSeconds: pausedSeconds,
            savedAt: wallClockNow()
        )
        try snapshotStore.save(snapshot)
    }

    private func transition(to next: WorkoutSessionState) throws {
        guard state != next else { return }
        let allowed: [WorkoutSessionState: Set<WorkoutSessionState>] = [
            .idle: [.preparing, .paused, .finished, .failed],
            .preparing: [.running, .paused, .idle, .failed],
            .running: [.paused, .finishing, .idle, .failed],
            .paused: [.resuming, .finishing, .idle, .failed],
            .resuming: [.running, .paused, .failed],
            .finishing: [.finished, .running, .paused, .failed],
            .finished: [.preparing, .paused, .idle, .failed],
            .failed: [.idle, .preparing, .paused, .finished]
        ]
        guard allowed[state, default: []].contains(next) else {
            throw WorkoutSessionManagerError.invalidTransition(from: state, to: next)
        }
        state = next
    }

    private func elapsed(since start: TimeInterval?) -> TimeInterval {
        guard let start else { return 0 }
        let value = monotonicNow() - start
        return value.isFinite ? max(0, value) : 0
    }

    private func resetInMemorySession() {
        activeWorkout = nil
        accumulatedActiveSeconds = 0
        accumulatedPausedSeconds = 0
        runningBeganAt = nil
        pausedBeganAt = nil
        state = .idle
    }
}
