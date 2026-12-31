import Foundation
import CryptoKit

/// Résultat d'une validation/migration sans toucher à SwiftData.
struct ValidatedNexoraBackup {
    let backup: NexoraBackup
    let sourceVersion: Int
    /// Logical registry keys whose UUID was synthesized while migrating the
    /// historical payload. This metadata is internal and is not encoded into
    /// the existing JSON format.
    let syntheticIdentityKeys: Set<String>
    let syntheticDerivationHashes: [String: String]

    var restoreProvenance: BackupRestoreProvenance {
        BackupRestoreProvenance.withoutDocumentedProvenance(
            backup: backup,
            syntheticIdentityKeys: syntheticIdentityKeys,
            derivationKeyHashes: syntheticDerivationHashes
        )
    }
}

extension BackupManager {
    /// Valide le graphe exporté et migre explicitement les formats antérieurs
    /// vers le schéma courant. Cette fonction ne modifie jamais le contexte.
    nonisolated static func validateAndMigrateBackup(
        _ backup: NexoraBackup,
        allowEmpty: Bool
    ) throws -> ValidatedNexoraBackup {
        guard backup.version >= 0,
              backup.version <= NexoraBackup.currentVersion else {
            throw BackupError.unsupportedVersion(backup.version)
        }
        if !allowEmpty && backup.objectCount == 0 {
            throw BackupError.emptyBackup
        }
        if backup.version >= NexoraBackup.currentVersion {
            // Distinguer une donnée non représentable (NaN/Infinity) d'un
            // simple checksum absent, notamment pour les sauvegardes créées
            // en mémoire avant encodage.
            try requireFinite(backup)
            guard backup.checksum != nil else { throw BackupError.checksumMismatch }
            guard backup.verifyChecksum() else { throw BackupError.checksumMismatch }
        } else if backup.checksum != nil, !backup.verifyChecksum() {
            // Un ancien format peut ne pas avoir de checksum ; lorsqu'il en
            // fournit un, ne pas l'ignorer.
            throw BackupError.checksumMismatch
        }

        let sourceVersion = backup.version
        let migrated = try migrate(backup)
        try validateCurrent(migrated, allowEmpty: allowEmpty)
        let syntheticHashes = syntheticDerivationHashes(in: backup, migrated: migrated)
        return ValidatedNexoraBackup(
            backup: migrated,
            sourceVersion: sourceVersion,
            syntheticIdentityKeys: Set(syntheticHashes.keys),
            syntheticDerivationHashes: syntheticHashes
        )
    }

    private nonisolated static func syntheticDerivationHashes(in original: NexoraBackup, migrated: NexoraBackup) -> [String: String] {
        guard original.version < NexoraBackup.currentVersion else { return [:] }
        let namespace = original.exportDate.timeIntervalSinceReferenceDate.description
        var hashes: [String: String] = [:]
        // Hash stable de la même entrée que la dérivation UUID v5-like :
        // version de namespace, date d'export et chemin logique historique.
        func hash(_ path: String) -> String {
            let digest = SHA256.hash(data: Data("NexoraLegacy/\(namespace)/\(path)".utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        func add(_ type: BackupIdentityModelType, _ originalID: UUID?, _ migratedID: UUID?, _ path: String) {
            guard originalID == nil, let migratedID else { return }
            hashes["\(type.rawValue)|\(migratedID.uuidString.lowercased())"] = hash(path)
        }
        for (index, program) in original.programs.enumerated() where index < migrated.programs.count {
            let migratedProgram = migrated.programs[index]
            add(.program, program.id, migratedProgram.id, "programs[\(index)]")
            for (workoutIndex, workout) in program.workouts.enumerated() where workoutIndex < migratedProgram.workouts.count {
                let migratedWorkout = migratedProgram.workouts[workoutIndex]
                add(.workoutTemplate, workout.id, migratedWorkout.id, "programs[\(index)].workouts[\(workoutIndex)]")
                for (exerciseIndex, exercise) in workout.exercises.enumerated() where exerciseIndex < migratedWorkout.exercises.count {
                    add(.exerciseTemplate, exercise.id, migratedWorkout.exercises[exerciseIndex].id, "programs[\(index)].workouts[\(workoutIndex)].exercises[\(exerciseIndex)]")
                }
            }
        }
        for (index, workout) in original.workouts.enumerated() where index < migrated.workouts.count {
            let migratedWorkout = migrated.workouts[index]
            add(.completedWorkout, workout.id, migratedWorkout.id, "workouts[\(index)]")
            for (exerciseIndex, exercise) in workout.exercises.enumerated() where exerciseIndex < migratedWorkout.exercises.count {
                let migratedExercise = migratedWorkout.exercises[exerciseIndex]
                add(.completedExercise, exercise.id, migratedExercise.id, "workouts[\(index)].exercises[\(exerciseIndex)]")
                for (setIndex, set) in exercise.sets.enumerated() where setIndex < migratedExercise.sets.count {
                    add(.completedSet, set.id, migratedExercise.sets[setIndex].id, "workouts[\(index)].exercises[\(exerciseIndex)].sets[\(setIndex)]")
                }
            }
        }
        func addCollection<T>(_ values: [T], _ migratedValues: [T], _ type: BackupIdentityModelType, _ collection: String, _ id: (T) -> UUID?) {
            for (index, value) in values.enumerated() where index < migratedValues.count {
                add(type, id(value), id(migratedValues[index]), "\(collection)[\(index)]")
            }
        }
        addCollection(original.movies, migrated.movies, .movieEntry, "movies") { $0.id }
        addCollection(original.series, migrated.series, .seriesEntry, "series") { $0.id }
        addCollection(original.animes, migrated.animes, .animeEntry, "animes") { $0.id }
        addCollection(original.games, migrated.games, .gameEntry, "games") { $0.id }
        addCollection(original.projects, migrated.projects, .projectEntry, "projects") { $0.id }
        addCollection(original.learnings, migrated.learnings, .learningEntry, "learnings") { $0.id }
        addCollection(original.favorites, migrated.favorites, .favoriteRecipe, "favorites") { $0.id }
        return hashes
    }

    private nonisolated static func migrate(_ backup: NexoraBackup) throws -> NexoraBackup {
        // Les quatre formats historiques sont traités par la même migration
        // de graphe : les champs absents sont reconstruits de façon
        // déterministe, jamais avec UUID() aléatoire.
        let legacy: Bool
        if backup.version == NexoraBackup.currentVersion {
            legacy = false
        } else if (0...4).contains(backup.version) {
            legacy = true
        } else {
            throw BackupError.unsupportedVersion(backup.version)
        }
        let namespace = backup.exportDate.timeIntervalSinceReferenceDate.description

        func id(_ value: UUID?, _ path: String) throws -> UUID {
            if let value { return value }
            guard legacy else { throw BackupError.missingRequiredField(path + ".id") }
            return deterministicUUID(namespace: namespace, path: path)
        }

        let programs = try backup.programs.enumerated().map { index, program in
            let programID = try id(program.id, "programs[\(index)]")
            let workouts = try program.workouts.enumerated().map { workoutIndex, workout in
                let workoutID = try id(workout.id, "programs[\(index)].workouts[\(workoutIndex)]")
                let exercises = try workout.exercises.enumerated().map { exerciseIndex, exercise in
                    BackupExerciseTemplate(
                        id: try id(exercise.id, "programs[\(index)].workouts[\(workoutIndex)].exercises[\(exerciseIndex)]"),
                        name: exercise.name,
                        targetSets: exercise.targetSets,
                        targetReps: exercise.targetReps,
                        displayOrder: exercise.displayOrder
                    )
                }
                return BackupWorkoutTemplate(
                    id: workoutID,
                    name: workout.name,
                    displayOrder: workout.displayOrder,
                    exercises: exercises
                )
            }
            return BackupProgram(id: programID, name: program.name, createdAt: program.createdAt, workouts: workouts)
        }

        let workouts = try backup.workouts.enumerated().map { index, workout in
            let workoutID = try id(workout.id, "workouts[\(index)]")
            let exercises = try workout.exercises.enumerated().map { exerciseIndex, exercise in
                let exerciseID = try id(exercise.id, "workouts[\(index)].exercises[\(exerciseIndex)]")
                let sets = try exercise.sets.enumerated().map { setIndex, set in
                    BackupSet(
                        id: try id(set.id, "workouts[\(index)].exercises[\(exerciseIndex)].sets[\(setIndex)]"),
                        weight: set.weight,
                        reps: set.reps,
                        setNumber: set.setNumber
                    )
                }
                return BackupExercise(
                    id: exerciseID,
                    exerciseName: exercise.exerciseName,
                    displayOrder: exercise.displayOrder,
                    sets: sets
                )
            }
            if let activeDuration = workout.activeDurationSeconds,
               (!activeDuration.isFinite || activeDuration < 0) {
                throw BackupError.invalidValue("durée active de workout")
            }
            return BackupWorkout(
                id: workoutID,
                date: workout.date,
                startedAt: workout.startedAt,
                finishedAt: workout.finishedAt,
                programName: workout.programName,
                workoutName: workout.workoutName,
                exercises: exercises,
                activeDurationSeconds: workout.activeDurationSeconds
            )
        }

        let movies = try backup.movies.enumerated().map { index, value in
            var value = value
            value.id = try id(value.id, "movies[\(index)]")
            return value
        }
        let series = try backup.series.enumerated().map { index, value in
            var value = value
            value.id = try id(value.id, "series[\(index)]")
            return value
        }
        let animes = try backup.animes.enumerated().map { index, value in
            var value = value
            value.id = try id(value.id, "animes[\(index)]")
            return value
        }
        let games = try backup.games.enumerated().map { index, value in
            var value = value
            value.id = try id(value.id, "games[\(index)]")
            return value
        }
        let projects = try backup.projects.enumerated().map { index, value in
            var value = value
            value.id = try id(value.id, "projects[\(index)]")
            return value
        }
        let learnings = try backup.learnings.enumerated().map { index, value in
            var value = value
            value.id = try id(value.id, "learnings[\(index)]")
            return value
        }
        let favorites = try backup.favorites.enumerated().map { index, value in
            var value = value
            value.id = try id(value.id, "favorites[\(index)]")
            return value
        }

        return NexoraBackup(
            version: NexoraBackup.currentVersion,
            exportDate: backup.exportDate,
            appVersion: backup.appVersion,
            appBuild: backup.appBuild,
            programs: programs,
            workouts: workouts,
            movies: movies,
            series: series,
            animes: animes,
            games: games,
            projects: projects,
            learnings: learnings,
            favorites: favorites,
            settings: backup.settings
        )
    }

    private nonisolated static func deterministicUUID(namespace: String, path: String) -> UUID {
        let digest = SHA256.hash(data: Data("NexoraLegacy/\(namespace)/\(path)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5],
            bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private nonisolated static func validateCurrent(
        _ backup: NexoraBackup,
        allowEmpty: Bool
    ) throws {
        if !allowEmpty && backup.objectCount == 0 { throw BackupError.emptyBackup }
        try requiredText(backup.appVersion, "appVersion")
        try requiredText(backup.appBuild, "appBuild")
        try validDate(backup.exportDate, "exportDate")
        try requireFinite(backup)

        // Les relations SwiftData sont représentées par la hiérarchie JSON
        // (programme → séances modèles → exercices, séance → exercices →
        // séries) : une référence étrangère orpheline ne peut donc pas être
        // introduite sans sortir de ce graphe.
        var programs = Set<UUID>()
        var programWorkoutTemplates = Set<UUID>()
        var programExerciseTemplates = Set<UUID>()
        for (index, program) in backup.programs.enumerated() {
            let programID = try requiredID(program.id, "programs[\(index)].id")
            try insertUnique(programID, into: &programs, label: "programs")
            try requiredText(program.name, "programs[\(index)].name")
            try validDate(program.createdAt, "programs[\(index)].createdAt")

            var workouts = Set<UUID>()
            for (workoutIndex, workout) in program.workouts.enumerated() {
                let workoutID = try requiredID(workout.id, "programs[\(index)].workouts[\(workoutIndex)].id")
                try insertUnique(workoutID, into: &workouts, label: "program workout templates")
                try insertUnique(workoutID, into: &programWorkoutTemplates, label: "program workout templates")
                try requiredText(workout.name, "program workout name")
                try nonNegative(workout.displayOrder, "program workout displayOrder")

                var exercises = Set<UUID>()
                for (exerciseIndex, exercise) in workout.exercises.enumerated() {
                    let exerciseID = try requiredID(exercise.id, "program exercise id")
                    try insertUnique(exerciseID, into: &exercises, label: "program exercise templates")
                    try insertUnique(exerciseID, into: &programExerciseTemplates, label: "program exercise templates")
                    try requiredText(exercise.name, "program exercise name")
                    guard exercise.targetSets > 0 else {
                        throw BackupError.invalidValue("targetSets doit être positif")
                    }
                    try nonNegative(exercise.displayOrder, "program exercise displayOrder")
                    guard !exercise.targetReps.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw BackupError.missingRequiredField("targetReps")
                    }
                    _ = exerciseIndex
                }
            }
        }

        var workoutIDs = Set<UUID>()
        var completedExerciseIDs = Set<UUID>()
        var completedSetIDs = Set<UUID>()
        for (index, workout) in backup.workouts.enumerated() {
            let workoutID = try requiredID(workout.id, "workouts[\(index)].id")
            try insertUnique(workoutID, into: &workoutIDs, label: "completed workouts")
            try validDate(workout.date, "completed workout date")
            try validDate(workout.startedAt, "completed workout startedAt")
            if let finishedAt = workout.finishedAt {
                try validDate(finishedAt, "completed workout finishedAt")
                guard finishedAt >= workout.startedAt else {
                    throw BackupError.invalidDate("finishedAt est antérieure à startedAt")
                }
            }
            try requiredText(workout.programName, "completed workout programName")
            try requiredText(workout.workoutName, "completed workout workoutName")

            var exerciseIDs = Set<UUID>()
            for (exerciseIndex, exercise) in workout.exercises.enumerated() {
                let exerciseID = try requiredID(exercise.id, "completed exercise id")
                try insertUnique(exerciseID, into: &exerciseIDs, label: "completed exercises")
                try insertUnique(exerciseID, into: &completedExerciseIDs, label: "completed exercises")
                try requiredText(exercise.exerciseName, "completed exercise name")
                try nonNegative(exercise.displayOrder, "completed exercise displayOrder")
                var setIDs = Set<UUID>()
                var setNumbers = Set<Int>()
                for set in exercise.sets {
                    let setID = try requiredID(set.id, "completed set id")
                    try insertUnique(setID, into: &setIDs, label: "completed sets")
                    try insertUnique(setID, into: &completedSetIDs, label: "completed sets")
                    try insertUnique(set.setNumber, into: &setNumbers, label: "setNumber")
                    guard set.setNumber > 0, set.reps >= 0, set.weight >= 0, set.weight.isFinite else {
                        throw BackupError.invalidValue("série avec poids/répétitions/numéro invalide")
                    }
                }
                _ = exerciseIndex
            }
        }

        try validateMovies(backup.movies)
        try validateSeries(backup.series)
        try validateAnimes(backup.animes)
        try validateGames(backup.games)
        try validateProjects(backup.projects)
        try validateLearnings(backup.learnings)

        var favoriteIDs = Set<UUID>()
        for favorite in backup.favorites {
            try insertUnique(try requiredID(favorite.id, "favorite id"), into: &favoriteIDs, label: "favorites")
            // Le catalogue Recipe est statique et n'est pas une entité
            // SwiftData : recipeID est donc une clé opaque, vérifiable ici
            // uniquement comme chaîne non vide.
            try requiredText(favorite.recipeID, "favorite recipeID")
            _ = try requiredDate(favorite.dateAdded, "favorite dateAdded")
        }
        try validateSettings(backup.settings)
    }

    private nonisolated static func validateMovies(_ values: [BackupMovie]) throws {
        var ids = Set<UUID>()
        for value in values {
            try insertUnique(try requiredID(value.id, "movie id"), into: &ids, label: "movies")
            try requiredText(value.title, "movie title")
            try enumValue(MediaStatus(rawValue: value.status), "movie status")
            try optionalRating(value.personalRating)
            let dateAdded = try requiredDate(value.dateAdded, "movie dateAdded")
            if let date = value.dateWatched {
                try validDate(date, "movie dateWatched")
                guard date >= dateAdded else { throw BackupError.invalidDate("movie dateWatched") }
            }
            try validYear(value.releaseYear, "movie releaseYear")
        }
    }

    private nonisolated static func validateSeries(_ values: [BackupSerie]) throws {
        var ids = Set<UUID>()
        for value in values {
            try insertUnique(try requiredID(value.id, "series id"), into: &ids, label: "series")
            try requiredText(value.title, "series title")
            try enumValue(SeriesStatus(rawValue: value.status), "series status")
            try validateProgress(currentSeason: value.currentSeason, currentEpisode: value.currentEpisode, totalSeasons: value.totalSeasons, totalEpisodes: value.totalEpisodes)
            try optionalRating(value.personalRating)
            let dateAdded = try requiredDate(value.dateAdded, "series dateAdded")
            if let date = value.dateCompleted {
                try validDate(date, "series dateCompleted")
                guard date >= dateAdded else { throw BackupError.invalidDate("series dateCompleted") }
            }
            try validYear(value.firstAirYear, "series firstAirYear")
        }
    }

    private nonisolated static func validateAnimes(_ values: [BackupAnime]) throws {
        var ids = Set<UUID>()
        for value in values {
            try insertUnique(try requiredID(value.id, "anime id"), into: &ids, label: "animes")
            try requiredText(value.title, "anime title")
            try enumValue(SeriesStatus(rawValue: value.status), "anime status")
            try validateProgress(currentSeason: value.currentSeason, currentEpisode: value.currentEpisode, totalSeasons: value.totalSeasons, totalEpisodes: value.totalEpisodes)
            try optionalRating(value.personalRating)
            let dateAdded = try requiredDate(value.dateAdded, "anime dateAdded")
            if let date = value.dateCompleted {
                try validDate(date, "anime dateCompleted")
                guard date >= dateAdded else { throw BackupError.invalidDate("anime dateCompleted") }
            }
            try validYear(value.firstAirYear, "anime firstAirYear")
        }
    }

    private nonisolated static func validateGames(_ values: [BackupGame]) throws {
        var ids = Set<UUID>()
        for value in values {
            try insertUnique(try requiredID(value.id, "game id"), into: &ids, label: "games")
            try requiredText(value.title, "game title")
            try enumValue(MediaStatus(rawValue: value.status), "game status")
            try optionalRating(value.personalRating)
            if let hours = value.playtimeHours, hours.isFinite, hours >= 0 {} else if value.playtimeHours != nil {
                throw BackupError.invalidValue("playtimeHours invalide")
            }
            let dateAdded = try requiredDate(value.dateAdded, "game dateAdded")
            if let date = value.dateCompleted {
                try validDate(date, "game dateCompleted")
                guard date >= dateAdded else { throw BackupError.invalidDate("game dateCompleted") }
            }
            try validYear(value.releaseYear, "game releaseYear")
        }
    }

    private nonisolated static func validateProjects(_ values: [BackupProject]) throws {
        var ids = Set<UUID>()
        for value in values {
            try insertUnique(try requiredID(value.id, "project id"), into: &ids, label: "projects")
            try requiredText(value.name, "project name")
            try enumValue(ProjectStatus(rawValue: value.status), "project status")
            try enumValue(Priority(rawValue: value.priority), "project priority")
            let created = try requiredDate(value.dateCreated, "project dateCreated")
            let modified = try requiredDate(value.dateModified, "project dateModified")
            guard modified >= created else { throw BackupError.invalidDate("project dateModified") }
            if let completed = value.dateCompleted {
                try validDate(completed, "project dateCompleted")
                guard completed >= created else { throw BackupError.invalidDate("project dateCompleted") }
            }
        }
    }

    private nonisolated static func validateLearnings(_ values: [BackupLearning]) throws {
        var ids = Set<UUID>()
        for value in values {
            try insertUnique(try requiredID(value.id, "learning id"), into: &ids, label: "learnings")
            try requiredText(value.name, "learning name")
            try enumValue(LearningStatus(rawValue: value.status), "learning status")
            let updated = try requiredDate(value.dateLastUpdated, "learning dateLastUpdated")
            if let started = value.dateStarted {
                try validDate(started, "learning dateStarted")
                guard started <= updated else { throw BackupError.invalidDate("learning dateStarted") }
            }
            if let completed = value.dateCompleted {
                try validDate(completed, "learning dateCompleted")
                guard completed <= updated else { throw BackupError.invalidDate("learning dateCompleted") }
            }
        }
    }

    private nonisolated static func validateSettings(_ settings: BackupSettings?) throws {
        guard let settings else { return }
        if let appearance = settings.appearance, AppAppearance(rawValue: appearance) == nil {
            throw BackupError.unknownEnum("appearance")
        }
        if let appLogo = settings.appLogo, AppLogo(rawValue: appLogo) == nil {
            throw BackupError.unknownEnum("appLogo")
        }
        if let seconds = settings.reminderTimeSeconds, (!seconds.isFinite || seconds < 0 || seconds >= 86_400) {
            throw BackupError.invalidValue("reminderTime")
        }
    }

    private nonisolated static func validateProgress(
        currentSeason: Int,
        currentEpisode: Int,
        totalSeasons: Int?,
        totalEpisodes: Int?
    ) throws {
        guard currentSeason >= 1, currentEpisode >= 0 else {
            throw BackupError.invalidValue("progression négative")
        }
        if let totalSeasons {
            guard totalSeasons > 0, currentSeason <= totalSeasons else {
                throw BackupError.invalidValue("totalSeasons")
            }
        }
        if let totalEpisodes {
            guard totalEpisodes > 0, currentEpisode <= totalEpisodes else {
                throw BackupError.invalidValue("totalEpisodes")
            }
        }
    }

    private nonisolated static func requireFinite(_ backup: NexoraBackup) throws {
        for workout in backup.workouts {
            for exercise in workout.exercises {
                for set in exercise.sets where !set.weight.isFinite {
                    throw BackupError.invalidValue("poids non fini")
                }
            }
        }
        for game in backup.games {
            if let hours = game.playtimeHours, !hours.isFinite { throw BackupError.invalidValue("playtimeHours non fini") }
        }
        if let seconds = backup.settings?.reminderTimeSeconds, !seconds.isFinite {
            throw BackupError.invalidValue("reminderTime non fini")
        }
    }

    private nonisolated static func requiredID(_ value: UUID?, _ label: String) throws -> UUID {
        guard let value else { throw BackupError.missingRequiredField(label) }
        return value
    }

    private nonisolated static func requiredText(_ value: String, _ label: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BackupError.missingRequiredField(label)
        }
    }

    private nonisolated static func nonNegative(_ value: Int, _ label: String) throws {
        guard value >= 0 else { throw BackupError.invalidValue(label) }
    }

    private nonisolated static func validDate(_ value: Date, _ label: String) throws {
        guard value.timeIntervalSinceReferenceDate.isFinite else { throw BackupError.invalidDate(label) }
    }

    private nonisolated static func requiredDate(_ value: Date?, _ label: String) throws -> Date {
        guard let value else { throw BackupError.missingRequiredField(label) }
        try validDate(value, label)
        return value
    }

    private nonisolated static func validYear(_ value: Int?, _ label: String) throws {
        if let value, !(0...3_000).contains(value) {
            throw BackupError.invalidValue(label)
        }
    }

    private nonisolated static func optionalRating(_ value: Int?) throws {
        if let value, !(0...10).contains(value) { throw BackupError.invalidValue("personalRating") }
    }

    private nonisolated static func enumValue<T>(_ value: T?, _ label: String) throws {
        guard value != nil else { throw BackupError.unknownEnum(label) }
    }

    private nonisolated static func insertUnique<T: Hashable>(
        _ value: T,
        into set: inout Set<T>,
        label: String
    ) throws {
        guard set.insert(value).inserted else {
            throw BackupError.duplicateIdentifier(label)
        }
    }
}
