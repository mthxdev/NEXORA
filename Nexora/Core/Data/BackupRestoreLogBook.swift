import Foundation
import SwiftData

// MARK: - LogBook

@MainActor
extension BackupManager {
    func insertLogBook(_ backup: NexoraBackup, sourceVersion: Int, provenance: BackupRestoreProvenance, into context: ModelContext) throws {
        for bm in backup.movies {
            guard let status = MediaStatus(rawValue: bm.status) else {
                throw BackupError.unknownEnum("movie status")
            }
            let entry = MovieEntry(
                title: bm.title,
                description: bm.description,
                status: status,
                dateWatched: bm.dateWatched,
                personalRating: bm.personalRating,
                personalComment: bm.personalComment,
                isFavorite: bm.isFavorite,
                externalID: bm.externalID,
                posterURL: bm.posterURL,
                releaseYear: bm.releaseYear
            )
            if let id = bm.id { entry.id = id }
            if let date = bm.dateAdded { entry.dateAdded = date }
            let key = "movieEntry|\(entry.id.uuidString.lowercased())"
            try BackupIdentityRegistry.shared.registerRestored(entry, hadExplicitUUID: bm.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
            context.insert(entry)
        }

        for bs in backup.series {
            guard let status = SeriesStatus(rawValue: bs.status) else {
                throw BackupError.unknownEnum("series status")
            }
            let entry = SeriesEntry(
                title: bs.title,
                description: bs.description,
                status: status,
                currentSeason: bs.currentSeason,
                currentEpisode: bs.currentEpisode,
                totalSeasons: bs.totalSeasons,
                totalEpisodes: bs.totalEpisodes,
                dateCompleted: bs.dateCompleted,
                personalRating: bs.personalRating,
                personalComment: bs.personalComment,
                isFavorite: bs.isFavorite,
                externalID: bs.externalID,
                posterURL: bs.posterURL,
                firstAirYear: bs.firstAirYear
            )
            if let id = bs.id { entry.id = id }
            if let date = bs.dateAdded { entry.dateAdded = date }
            let key = "seriesEntry|\(entry.id.uuidString.lowercased())"
            try BackupIdentityRegistry.shared.registerRestored(entry, hadExplicitUUID: bs.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
            context.insert(entry)
        }

        for ba in backup.animes {
            guard let status = SeriesStatus(rawValue: ba.status) else {
                throw BackupError.unknownEnum("anime status")
            }
            let entry = AnimeEntry(
                title: ba.title,
                description: ba.description,
                status: status,
                currentSeason: ba.currentSeason,
                currentEpisode: ba.currentEpisode,
                totalSeasons: ba.totalSeasons,
                totalEpisodes: ba.totalEpisodes,
                dateCompleted: ba.dateCompleted,
                personalRating: ba.personalRating,
                personalComment: ba.personalComment,
                isFavorite: ba.isFavorite,
                externalID: ba.externalID,
                posterURL: ba.posterURL,
                firstAirYear: ba.firstAirYear,
                isMovie: ba.isMovie
            )
            if let id = ba.id { entry.id = id }
            if let date = ba.dateAdded { entry.dateAdded = date }
            let key = "animeEntry|\(entry.id.uuidString.lowercased())"
            try BackupIdentityRegistry.shared.registerRestored(entry, hadExplicitUUID: ba.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
            context.insert(entry)
        }

        for bg in backup.games {
            guard let status = MediaStatus(rawValue: bg.status) else {
                throw BackupError.unknownEnum("game status")
            }
            let entry = GameEntry(
                title: bg.title,
                description: bg.description,
                platform: bg.platform,
                status: status,
                dateCompleted: bg.dateCompleted,
                personalRating: bg.personalRating,
                personalComment: bg.personalComment,
                isFavorite: bg.isFavorite,
                externalID: bg.externalID,
                coverURL: bg.coverURL,
                releaseYear: bg.releaseYear,
                playtimeHours: bg.playtimeHours
            )
            if let id = bg.id { entry.id = id }
            if let date = bg.dateAdded { entry.dateAdded = date }
            let key = "gameEntry|\(entry.id.uuidString.lowercased())"
            try BackupIdentityRegistry.shared.registerRestored(entry, hadExplicitUUID: bg.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
            context.insert(entry)
        }

        for bp in backup.projects {
            guard let status = ProjectStatus(rawValue: bp.status) else {
                throw BackupError.unknownEnum("project status")
            }
            guard let priority = Priority(rawValue: bp.priority) else {
                throw BackupError.unknownEnum("project priority")
            }
            let entry = ProjectEntry(
                name: bp.name,
                description: bp.description,
                status: status,
                priority: priority,
                goal: bp.goal,
                nextStep: bp.nextStep,
                notes: bp.notes,
                isFavorite: bp.isFavorite
            )
            if let id = bp.id { entry.id = id }
            if let date = bp.dateCreated { entry.dateCreated = date }
            if let date = bp.dateModified { entry.dateModified = date }
            entry.dateCompleted = bp.dateCompleted
            let key = "projectEntry|\(entry.id.uuidString.lowercased())"
            try BackupIdentityRegistry.shared.registerRestored(entry, hadExplicitUUID: bp.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
            context.insert(entry)
        }

        for bl in backup.learnings {
            guard let status = LearningStatus(rawValue: bl.status) else {
                throw BackupError.unknownEnum("learning status")
            }
            let entry = LearningEntry(
                name: bl.name,
                description: bl.description,
                status: status,
                dateStarted: bl.dateStarted,
                dateCompleted: bl.dateCompleted,
                goal: bl.goal,
                notes: bl.notes,
                resources: bl.resources,
                isFavorite: bl.isFavorite
            )
            if let id = bl.id { entry.id = id }
            if let date = bl.dateLastUpdated { entry.dateLastUpdated = date }
            let key = "learningEntry|\(entry.id.uuidString.lowercased())"
            try BackupIdentityRegistry.shared.registerRestored(entry, hadExplicitUUID: bl.id != nil, isSyntheticUUID: provenance.syntheticIdentityKeys.contains(key), isUnclassifiedUUID: provenance.unclassifiedIdentityKeys.contains(key), sourceVersion: sourceVersion, derivationKeyHash: provenance.derivationKeyHashes[key], in: context)
            context.insert(entry)
        }
    }
}
