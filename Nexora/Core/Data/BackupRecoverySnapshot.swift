import Foundation
import CryptoKit

/// Format interne utilisé uniquement pour les snapshots de sécurité.
/// Il ne modifie pas le JSON d'export courant (NexoraBackup).
struct BackupRecoverySnapshot: Codable {
    static let currentVersion = 1

    let formatVersion: Int
    let createdAt: Date
    let backup: NexoraBackup
    let identityRecords: [BackupIdentitySnapshotEntry]
    let checksum: String

    init(
        backup: NexoraBackup,
        identityRecords: [BackupIdentitySnapshotEntry],
        createdAt: Date = Date()
    ) throws {
        self.formatVersion = Self.currentVersion
        self.createdAt = createdAt
        self.backup = backup
        self.identityRecords = identityRecords
        self.checksum = try Self.computeChecksum(
            formatVersion: Self.currentVersion,
            createdAt: createdAt,
            backup: backup,
            identityRecords: identityRecords
        )
    }

    func verified() throws -> BackupRecoverySnapshot {
        guard formatVersion == Self.currentVersion else {
            throw BackupError.verificationFailed("version du snapshot interne inconnue")
        }
        guard backup.version == NexoraBackup.currentVersion else {
            throw BackupError.verificationFailed("la sauvegarde incluse n'est pas au format courant")
        }
        do {
            _ = try BackupManager.validateAndMigrateBackup(backup, allowEmpty: true)
        } catch {
            throw BackupError.verificationFailed("graphe du snapshot invalide : \(error.localizedDescription)")
        }
        guard createdAt.timeIntervalSinceReferenceDate.isFinite else {
            throw BackupError.verificationFailed("date du snapshot interne invalide")
        }
        guard backup.verifyChecksum() else {
            throw BackupError.verificationFailed("checksum de la sauvegarde du snapshot invalide")
        }
        let expected = try Self.computeChecksum(
            formatVersion: formatVersion,
            createdAt: createdAt,
            backup: backup,
            identityRecords: identityRecords
        )
        guard expected == checksum else {
            throw BackupError.verificationFailed("checksum du snapshot interne invalide")
        }
        var logicalKeys = Set<String>()
        for entry in identityRecords {
            guard let type = BackupIdentityModelType(rawValue: entry.modelType),
                  let origin = BackupIdentityOrigin(rawValue: entry.originRaw),
                  let evidence = BackupIdentityEvidence(rawValue: entry.evidenceRaw) else {
                throw BackupError.verificationFailed("métadonnée de provenance inconnue dans le snapshot")
            }
            let key = "\(type.rawValue)|\(entry.objectUUID.uuidString.lowercased())"
            guard entry.registryKey == key, logicalKeys.insert(key).inserted else {
                throw BackupError.verificationFailed("identité dupliquée dans le snapshot : \(key)")
            }
            let validEvidence: Bool = switch (origin, evidence) {
            case (.historical, .sourceUUID),
                 (.synthetic, .migrationDerivation),
                 (.native, .registeredAppCreation),
                 (.unclassified, .preRegistryObject),
                 (.unclassified, .backupWithoutProvenance):
                true
            default:
                false
            }
            guard validEvidence else {
                throw BackupError.verificationFailed("provenance incohérente dans le snapshot : \(key)")
            }
            if let sourceVersion = entry.sourceVersion {
                guard (0...NexoraBackup.currentVersion).contains(sourceVersion) else {
                    throw BackupError.verificationFailed("version source invalide dans le snapshot : \(key)")
                }
            }
            if origin == .synthetic {
                guard let sourceVersion = entry.sourceVersion,
                      (0...4).contains(sourceVersion),
                      let hash = entry.derivationKeyHash,
                      Self.isSHA256Hex(hash) else {
                    throw BackupError.verificationFailed("hash de dérivation absent dans le snapshot : \(key)")
                }
            } else if entry.derivationKeyHash != nil {
                throw BackupError.verificationFailed("hash de dérivation inattendu dans le snapshot : \(key)")
            }
        }
        let expectedKeys = try Self.identityKeys(in: backup)
        let actualKeys = Set(identityRecords.map(\.registryKey))
        guard expectedKeys == actualKeys else {
            throw BackupError.verificationFailed(
                "le registre du snapshot ne correspond pas exactement aux objets du backup"
            )
        }
        return self
    }

    var restoreProvenance: BackupRestoreProvenance {
        var syntheticKeys = Set<String>()
        var hashes: [String: String] = [:]
        for entry in identityRecords
        where entry.originRaw == BackupIdentityOrigin.synthetic.rawValue {
            syntheticKeys.insert(entry.registryKey)
            if let hash = entry.derivationKeyHash {
                hashes[entry.registryKey] = hash
            }
        }
        return BackupRestoreProvenance.withoutDocumentedProvenance(
            backup: backup,
            syntheticIdentityKeys: syntheticKeys,
            derivationKeyHashes: hashes
        )
    }

    private static func computeChecksum(
        formatVersion: Int,
        createdAt: Date,
        backup: NexoraBackup,
        identityRecords: [BackupIdentitySnapshotEntry]
    ) throws -> String {
        struct Payload: Codable {
            let formatVersion: Int
            let createdAt: Date
            let backup: NexoraBackup
            let identityRecords: [BackupIdentitySnapshotEntry]
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Payload(
            formatVersion: formatVersion,
            createdAt: createdAt,
            backup: backup,
            identityRecords: identityRecords
        ))
        return SHA256.hexDigest(data)
    }

    private static func identityKeys(in backup: NexoraBackup) throws -> Set<String> {
        var keys = Set<String>()
        func add(_ type: BackupIdentityModelType, _ id: UUID?) throws {
            guard let id else {
                throw BackupError.verificationFailed("UUID absent dans le snapshot")
            }
            let key = "\(type.rawValue)|\(id.uuidString.lowercased())"
            guard keys.insert(key).inserted else {
                throw BackupError.verificationFailed("UUID dupliqué dans le snapshot : \(key)")
            }
        }
        for program in backup.programs {
            try add(.program, program.id)
            for workout in program.workouts {
                try add(.workoutTemplate, workout.id)
                for exercise in workout.exercises { try add(.exerciseTemplate, exercise.id) }
            }
        }
        for workout in backup.workouts {
            try add(.completedWorkout, workout.id)
            for exercise in workout.exercises {
                try add(.completedExercise, exercise.id)
                for set in exercise.sets { try add(.completedSet, set.id) }
            }
        }
        for movie in backup.movies { try add(.movieEntry, movie.id) }
        for serie in backup.series { try add(.seriesEntry, serie.id) }
        for anime in backup.animes { try add(.animeEntry, anime.id) }
        for game in backup.games { try add(.gameEntry, game.id) }
        for project in backup.projects { try add(.projectEntry, project.id) }
        for learning in backup.learnings { try add(.learningEntry, learning.id) }
        for favorite in backup.favorites { try add(.favoriteRecipe, favorite.id) }
        return keys
    }

    private static func isSHA256Hex(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        return value.unicodeScalars.allSatisfy { hex.contains($0) }
    }
}

private extension SHA256 {
    static func hexDigest(_ data: Data) -> String {
        hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
