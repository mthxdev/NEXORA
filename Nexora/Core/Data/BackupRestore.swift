import Foundation
import SwiftData

struct BackupRestoreProvenance {
    let syntheticIdentityKeys: Set<String>
    let derivationKeyHashes: [String: String]
    let unclassifiedIdentityKeys: Set<String>

    static let none = BackupRestoreProvenance(
        syntheticIdentityKeys: [],
        derivationKeyHashes: [:],
        unclassifiedIdentityKeys: []
    )

    /// A JSON backup does not document whether an explicit UUID was native,
    /// historical, or synthetic. Only migration-generated UUIDs have explicit
    /// derivation metadata; every other identity remains unclassified.
    static func withoutDocumentedProvenance(
        backup: NexoraBackup,
        syntheticIdentityKeys: Set<String>,
        derivationKeyHashes: [String: String]
    ) -> BackupRestoreProvenance {
        var allKeys = Set<String>()
        func add(_ type: BackupIdentityModelType, _ id: UUID?) {
            if let id {
                allKeys.insert("\(type.rawValue)|\(id.uuidString.lowercased())")
            }
        }
        for program in backup.programs {
            add(.program, program.id)
            for workout in program.workouts {
                add(.workoutTemplate, workout.id)
                for exercise in workout.exercises { add(.exerciseTemplate, exercise.id) }
            }
        }
        for workout in backup.workouts {
            add(.completedWorkout, workout.id)
            for exercise in workout.exercises {
                add(.completedExercise, exercise.id)
                for set in exercise.sets { add(.completedSet, set.id) }
            }
        }
        for movie in backup.movies { add(.movieEntry, movie.id) }
        for serie in backup.series { add(.seriesEntry, serie.id) }
        for anime in backup.animes { add(.animeEntry, anime.id) }
        for game in backup.games { add(.gameEntry, game.id) }
        for project in backup.projects { add(.projectEntry, project.id) }
        for learning in backup.learnings { add(.learningEntry, learning.id) }
        for favorite in backup.favorites { add(.favoriteRecipe, favorite.id) }

        return BackupRestoreProvenance(
            syntheticIdentityKeys: syntheticIdentityKeys,
            derivationKeyHashes: derivationKeyHashes,
            unclassifiedIdentityKeys: allKeys.subtracting(syntheticIdentityKeys)
        )
    }
}

// MARK: - Insertion des données restaurées

@MainActor
extension BackupManager {
    func insert(
        _ backup: NexoraBackup,
        sourceVersion: Int? = nil,
        provenance: BackupRestoreProvenance,
        into context: ModelContext
    ) throws {
        let provenanceVersion = sourceVersion ?? backup.version
        try insertPrograms(backup.programs, sourceVersion: provenanceVersion, provenance: provenance, into: context)
        try insertWorkouts(backup.workouts, sourceVersion: provenanceVersion, provenance: provenance, into: context)
        try insertLogBook(backup, sourceVersion: provenanceVersion, provenance: provenance, into: context)
        try insertFavorites(backup.favorites, sourceVersion: provenanceVersion, provenance: provenance, into: context)
    }

    private func insertPrograms(_ programs: [BackupProgram], sourceVersion: Int, provenance: BackupRestoreProvenance, into context: ModelContext) throws {
        for bp in programs {
            let program = Program(name: bp.name)
            if let id = bp.id { program.id = id }
            program.createdAt = bp.createdAt
            let key = "program|\(program.id.uuidString.lowercased())"
            try BackupIdentityRegistry.shared.registerRestored(program, hadExplicitUUID: bp.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
            context.insert(program)

            for bw in bp.workouts {
                let workout = WorkoutTemplate(name: bw.name, displayOrder: bw.displayOrder)
                if let id = bw.id { workout.id = id }
                workout.program = program
                let key = "workoutTemplate|\(workout.id.uuidString.lowercased())"
                try BackupIdentityRegistry.shared.registerRestored(workout, hadExplicitUUID: bw.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
                context.insert(workout)

                for be in bw.exercises {
                    let exercise = ExerciseTemplate(
                        name: be.name,
                        targetSets: be.targetSets,
                        targetReps: be.targetReps,
                        displayOrder: be.displayOrder
                    )
                    if let id = be.id { exercise.id = id }
                    exercise.workout = workout
                    let key = "exerciseTemplate|\(exercise.id.uuidString.lowercased())"
                    try BackupIdentityRegistry.shared.registerRestored(exercise, hadExplicitUUID: be.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
                    context.insert(exercise)
                }
            }
        }
    }

    private func insertWorkouts(_ workouts: [BackupWorkout], sourceVersion: Int, provenance: BackupRestoreProvenance, into context: ModelContext) throws {
        for bw in workouts {
            let workout = CompletedWorkout(programName: bw.programName, workoutName: bw.workoutName)
            if let id = bw.id { workout.id = id }
            workout.date = bw.date
            workout.startedAt = bw.startedAt
            workout.finishedAt = bw.finishedAt
            let key = "completedWorkout|\(workout.id.uuidString.lowercased())"
            try BackupIdentityRegistry.shared.registerRestored(workout, hadExplicitUUID: bw.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
            context.insert(workout)

            for be in bw.exercises {
                let exercise = CompletedExercise(exerciseName: be.exerciseName, displayOrder: be.displayOrder)
                if let id = be.id { exercise.id = id }
                exercise.workout = workout
                let key = "completedExercise|\(exercise.id.uuidString.lowercased())"
                try BackupIdentityRegistry.shared.registerRestored(exercise, hadExplicitUUID: be.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
                context.insert(exercise)

                for bs in be.sets {
                    let set = CompletedSet(weight: bs.weight, reps: bs.reps, setNumber: bs.setNumber)
                    if let id = bs.id { set.id = id }
                    set.exercise = exercise
                    let key = "completedSet|\(set.id.uuidString.lowercased())"
                    try BackupIdentityRegistry.shared.registerRestored(set, hadExplicitUUID: bs.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
                    context.insert(set)
                }
            }
        }
    }

    func replaceActiveDurations(from backup: NexoraBackup) throws {
        var durations: [UUID: TimeInterval] = [:]
        for workout in backup.workouts {
            guard let workoutID = workout.id else {
                throw BackupError.missingRequiredField("UUID de workout")
            }
            if let duration = workout.activeDurationSeconds {
                durations[workoutID] = duration
            }
        }
        try activeDurationStore.replaceAll(durations)
    }

    private func insertFavorites(_ favorites: [BackupFavorite], sourceVersion: Int, provenance: BackupRestoreProvenance, into context: ModelContext) throws {
        for bf in favorites {
            let favorite = FavoriteRecipe(recipeID: bf.recipeID)
            if let id = bf.id { favorite.id = id }
            if let date = bf.dateAdded { favorite.dateAdded = date }
            let key = "favoriteRecipe|\(favorite.id.uuidString.lowercased())"
            try BackupIdentityRegistry.shared.registerRestored(favorite, hadExplicitUUID: bf.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
            context.insert(favorite)
        }
    }

    func applySettings(_ settings: BackupSettings?) throws {
        guard let settings else { return }
        let defaults = UserDefaults.standard
        if let appearance = settings.appearance {
            guard AppAppearance(rawValue: appearance) != nil else {
                throw BackupError.unknownEnum("appearance")
            }
            defaults.set(appearance, forKey: "appearance")
        }
        if let appLogo = settings.appLogo {
            guard AppLogo(rawValue: appLogo) != nil else {
                throw BackupError.unknownEnum("appLogo")
            }
            defaults.set(appLogo, forKey: "appLogo")
        }
        if let reduceTransitions = settings.reduceTransitions {
            defaults.set(reduceTransitions, forKey: "reduceTransitions")
        }
        if let enabled = settings.notificationsEnabled {
            defaults.set(enabled, forKey: "notificationsEnabled")
        }
        if let seconds = settings.reminderTimeSeconds {
            defaults.set(seconds, forKey: "reminderTime")
        }
    }
}
