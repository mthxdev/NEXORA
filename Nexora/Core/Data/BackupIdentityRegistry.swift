import Foundation
import SwiftData

private func reportIdentityRegistryError(_ message: String) {
    DebugLog.shared.append(message)
    print("BackupIdentityRegistry: \(message)")
}

enum BackupIdentityOrigin: String, Codable, CaseIterable {
    case historical
    case synthetic
    case native
    case unclassified
}

enum BackupIdentityEvidence: String, Codable, CaseIterable {
    case sourceUUID
    case migrationDerivation
    case registeredAppCreation
    case preRegistryObject
    case backupWithoutProvenance
}

enum BackupIdentityModelType: String, CaseIterable, Codable {
    case program
    case workoutTemplate
    case exerciseTemplate
    case completedWorkout
    case completedExercise
    case completedSet
    case movieEntry
    case seriesEntry
    case animeEntry
    case gameEntry
    case projectEntry
    case learningEntry
    case favoriteRecipe
}

@Model
final class BackupIdentityRecord {
    /// Stable logical key. The UUID of this registry row is deliberately not
    /// used to identify the business object.
    @Attribute(.unique) var registryKey: String
    var modelType: String
    var objectUUID: UUID
    var originRaw: String
    var evidenceRaw: String
    var sourceVersion: Int?
    var derivationKeyHash: String?
    var createdAt: Date

    init(
        modelType: BackupIdentityModelType,
        objectUUID: UUID,
        origin: BackupIdentityOrigin,
        evidence: BackupIdentityEvidence,
        sourceVersion: Int? = nil,
        derivationKeyHash: String? = nil,
        createdAt: Date = Date()
    ) {
        self.registryKey = "\(modelType.rawValue)|\(objectUUID.uuidString.lowercased())"
        self.modelType = modelType.rawValue
        self.objectUUID = objectUUID
        self.originRaw = origin.rawValue
        self.evidenceRaw = evidence.rawValue
        self.sourceVersion = sourceVersion
        self.derivationKeyHash = derivationKeyHash
        self.createdAt = createdAt
    }

    var origin: BackupIdentityOrigin? { BackupIdentityOrigin(rawValue: originRaw) }
    var evidence: BackupIdentityEvidence? { BackupIdentityEvidence(rawValue: evidenceRaw) }
}

struct BackupIdentityIssue: Identifiable, Equatable {
    enum Kind: String, Equatable {
        case missingRecord
        case orphanRecord
        case duplicateLogicalKey
        case invalidMetadata
    }

    let id = UUID()
    let kind: Kind
    let modelType: String
    let objectUUID: UUID
    let detail: String
}

struct BackupIdentityValidationReport: Equatable {
    let issues: [BackupIdentityIssue]
    var isValid: Bool { issues.isEmpty }
}

struct BackupIdentitySnapshotEntry: Codable, Equatable {
    let registryKey: String
    let modelType: String
    let objectUUID: UUID
    let originRaw: String
    let evidenceRaw: String
    let sourceVersion: Int?
    let derivationKeyHash: String?
    let createdAt: Date
}

enum BackupIdentityRegistryError: LocalizedError {
    case unavailable
    case inconsistent(Int)
    case unknownModel
    case duplicate(String)
    case missingRecord(String)
    case orphanRecord(String)
    case invalidMetadata(String)
    case initializationFailed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Le modèle SwiftData BackupIdentityRecord n'est pas présent dans le conteneur."
        case .inconsistent(let count):
            return "Le registre de provenance contient \(count) incohérence(s) et doit être vérifié avant toute sauvegarde."
        case .unknownModel:
            return "Le type de modèle n'est pas pris en charge par le registre de provenance."
        case .duplicate(let key):
            return "Une identité existe déjà pour la clé logique \(key)."
        case .missingRecord(let key):
            return "Le registre de provenance est absent pour \(key)."
        case .orphanRecord(let key):
            return "Le registre de provenance est orphelin pour \(key)."
        case .invalidMetadata(let detail):
            return "Les métadonnées de provenance sont invalides : \(detail)"
        case .initializationFailed(let detail):
            return "Le registre de provenance n'est pas opérationnel : \(detail)"
        }
    }
}

/// Central registry for UUID provenance. This type deliberately does not
/// modify backup JSON; it only tracks the SwiftData store.
@MainActor
final class BackupIdentityRegistry {
    static let shared = BackupIdentityRegistry()

    enum State {
        case unverified
        case operational
        case failed(String)
    }

    private(set) var state: State = .unverified

    private init() {}

    func report(_ error: Error) {
        reportIdentityRegistryError(error.localizedDescription)
    }

    func markOperational() {
        state = .operational
    }

    func markFailed(_ error: Error) {
        state = .failed(error.localizedDescription)
        report(error)
    }

    func ensureOperational() throws {
        if case .failed(let detail) = state {
            throw BackupIdentityRegistryError.initializationFailed(detail)
        }
    }

    // MARK: Object descriptors

    static func descriptor(for object: Any) -> (type: BackupIdentityModelType, id: UUID)? {
        switch object {
        case let value as Program: return (.program, value.id)
        case let value as WorkoutTemplate: return (.workoutTemplate, value.id)
        case let value as ExerciseTemplate: return (.exerciseTemplate, value.id)
        case let value as CompletedWorkout: return (.completedWorkout, value.id)
        case let value as CompletedExercise: return (.completedExercise, value.id)
        case let value as CompletedSet: return (.completedSet, value.id)
        case let value as MovieEntry: return (.movieEntry, value.id)
        case let value as SeriesEntry: return (.seriesEntry, value.id)
        case let value as AnimeEntry: return (.animeEntry, value.id)
        case let value as GameEntry: return (.gameEntry, value.id)
        case let value as ProjectEntry: return (.projectEntry, value.id)
        case let value as LearningEntry: return (.learningEntry, value.id)
        case let value as FavoriteRecipe: return (.favoriteRecipe, value.id)
        default: return nil
        }
    }

    private static func key(for descriptor: (type: BackupIdentityModelType, id: UUID)) -> String {
        "\(descriptor.type.rawValue)|\(descriptor.id.uuidString.lowercased())"
    }

    // MARK: Registration

    /// Registers an application-created object. Existing objects are never
    /// upgraded to native by this method; bootstrap must classify those first.
    func insertNative(_ object: Any, into context: ModelContext) throws {
        try ensureOperational()
        guard let descriptor = Self.descriptor(for: object) else {
            throw BackupIdentityRegistryError.unknownModel
        }
        try ensureRegistryAvailable(in: context)
        if try find(descriptor: descriptor, in: context) != nil {
            throw BackupIdentityRegistryError.duplicate(Self.key(for: descriptor))
        }
        let record = BackupIdentityRecord(
            modelType: descriptor.type,
            objectUUID: descriptor.id,
            origin: .native,
            evidence: .registeredAppCreation
        )
        context.insert(record)
        switch object {
        case let value as Program: context.insert(value)
        case let value as WorkoutTemplate: context.insert(value)
        case let value as ExerciseTemplate: context.insert(value)
        case let value as CompletedWorkout: context.insert(value)
        case let value as CompletedExercise: context.insert(value)
        case let value as CompletedSet: context.insert(value)
        case let value as MovieEntry: context.insert(value)
        case let value as SeriesEntry: context.insert(value)
        case let value as AnimeEntry: context.insert(value)
        case let value as GameEntry: context.insert(value)
        case let value as ProjectEntry: context.insert(value)
        case let value as LearningEntry: context.insert(value)
        case let value as FavoriteRecipe: context.insert(value)
        default:
            context.delete(record)
            throw BackupIdentityRegistryError.unknownModel
        }
    }

    /// Registers an object that was inserted indirectly through a SwiftData
    /// relationship (for example a child appended to a cascade relationship).
    func registerNativeMetadata(for object: Any, in context: ModelContext) throws {
        try ensureOperational()
        guard let descriptor = Self.descriptor(for: object) else {
            throw BackupIdentityRegistryError.unknownModel
        }
        try ensureRegistryAvailable(in: context)
        if try find(descriptor: descriptor, in: context) != nil {
            throw BackupIdentityRegistryError.duplicate(Self.key(for: descriptor))
        }
        context.insert(BackupIdentityRecord(
            modelType: descriptor.type,
            objectUUID: descriptor.id,
            origin: .native,
            evidence: .registeredAppCreation
        ))
    }

    /// Registers an imported object without inventing provenance. An explicit
    /// UUID is historical only when the caller has documented that provenance.
    func registerRestored(
        _ object: Any,
        hadExplicitUUID: Bool,
        isSyntheticUUID: Bool = false,
        isUnclassifiedUUID: Bool = false,
        sourceVersion: Int?,
        derivationKeyHash: String? = nil,
        in context: ModelContext
    ) throws {
        try ensureOperational()
        guard let descriptor = Self.descriptor(for: object) else {
            throw BackupIdentityRegistryError.unknownModel
        }
        try ensureRegistryAvailable(in: context)
        if let existing = try find(descriptor: descriptor, in: context) {
            let expectedOrigin = isSyntheticUUID
                ? BackupIdentityOrigin.synthetic
                : (isUnclassifiedUUID || !hadExplicitUUID ? .unclassified : .historical)
            let expectedEvidence = isSyntheticUUID
                ? BackupIdentityEvidence.migrationDerivation
                : (isUnclassifiedUUID || !hadExplicitUUID ? .backupWithoutProvenance : .sourceUUID)
            guard existing.originRaw == expectedOrigin.rawValue,
                  existing.evidenceRaw == expectedEvidence.rawValue,
                  existing.derivationKeyHash == derivationKeyHash else {
                throw BackupIdentityRegistryError.invalidMetadata(Self.key(for: descriptor))
            }
            return
        }
        context.insert(BackupIdentityRecord(
            modelType: descriptor.type,
            objectUUID: descriptor.id,
            origin: isSyntheticUUID
                ? .synthetic
                : (isUnclassifiedUUID || !hadExplicitUUID ? .unclassified : .historical),
            evidence: isSyntheticUUID
                ? .migrationDerivation
                : (isUnclassifiedUUID || !hadExplicitUUID ? .backupWithoutProvenance : .sourceUUID),
            sourceVersion: sourceVersion,
            derivationKeyHash: derivationKeyHash
        ))
    }

    /// Removes the registry rows for an object and all known cascade children,
    /// then deletes the object itself. It does not save the context.
    func deleteTracked(_ object: Any, from context: ModelContext) throws {
        try ensureOperational()
        guard let descriptor = Self.descriptor(for: object) else {
            throw BackupIdentityRegistryError.unknownModel
        }
        try ensureRegistryAvailable(in: context)
        let objects = [object] + descendants(of: object)
        var records: [BackupIdentityRecord] = []
        for child in objects {
            guard let childDescriptor = Self.descriptor(for: child),
                  let record = try find(descriptor: childDescriptor, in: context) else {
                throw BackupIdentityRegistryError.missingRecord(Self.key(for: descriptor))
            }
            records.append(record)
        }
        for record in records { context.delete(record) }
        switch object {
        case let value as Program: context.delete(value)
        case let value as WorkoutTemplate: context.delete(value)
        case let value as ExerciseTemplate: context.delete(value)
        case let value as CompletedWorkout: context.delete(value)
        case let value as CompletedExercise: context.delete(value)
        case let value as CompletedSet: context.delete(value)
        case let value as MovieEntry: context.delete(value)
        case let value as SeriesEntry: context.delete(value)
        case let value as AnimeEntry: context.delete(value)
        case let value as GameEntry: context.delete(value)
        case let value as ProjectEntry: context.delete(value)
        case let value as LearningEntry: context.delete(value)
        case let value as FavoriteRecipe: context.delete(value)
        default: throw BackupIdentityRegistryError.unknownModel
        }
    }

    /// Used by legacy restore/test containers that do not yet include the
    /// additive registry entity. Production containers always include it.
    func deleteAllRecordsIfAvailable(in context: ModelContext) throws {
        guard registryAvailable(in: context) else { return }
        for record in try context.fetch(FetchDescriptor<BackupIdentityRecord>()) {
            context.delete(record)
        }
    }

    func snapshot(context: ModelContext) throws -> [BackupIdentitySnapshotEntry] {
        try context.fetch(FetchDescriptor<BackupIdentityRecord>()).map {
            BackupIdentitySnapshotEntry(
                registryKey: $0.registryKey,
                modelType: $0.modelType,
                objectUUID: $0.objectUUID,
                originRaw: $0.originRaw,
                evidenceRaw: $0.evidenceRaw,
                sourceVersion: $0.sourceVersion,
                derivationKeyHash: $0.derivationKeyHash,
                createdAt: $0.createdAt
            )
        }
    }

    func snapshotIfAvailable(context: ModelContext) throws -> [BackupIdentitySnapshotEntry]? {
        guard registryAvailable(in: context) else { return nil }
        return try snapshot(context: context)
    }

    /// Replaces all registry rows without altering business objects. This is
    /// used by restore rollback so provenance is not rewritten as historical.
    func replaceAllRecords(with snapshot: [BackupIdentitySnapshotEntry], in context: ModelContext) throws {
        guard registryAvailable(in: context) else { return }
        try validateSnapshotEntries(snapshot)

        // Validation is deliberately complete before touching the current
        // registry. A malformed recovery snapshot must never leave a partial
        // registry behind.
        for record in try context.fetch(FetchDescriptor<BackupIdentityRecord>()) {
            context.delete(record)
        }
        for entry in snapshot {
            guard let type = BackupIdentityModelType(rawValue: entry.modelType),
                  let origin = BackupIdentityOrigin(rawValue: entry.originRaw),
                  let evidence = BackupIdentityEvidence(rawValue: entry.evidenceRaw) else {
                throw BackupIdentityRegistryError.invalidMetadata(entry.registryKey)
            }
            let record = BackupIdentityRecord(
                modelType: type,
                objectUUID: entry.objectUUID,
                origin: origin,
                evidence: evidence,
                sourceVersion: entry.sourceVersion,
                derivationKeyHash: entry.derivationKeyHash,
                createdAt: entry.createdAt
            )
            record.registryKey = entry.registryKey
            context.insert(record)
        }
    }

    /// Validates a snapshot without changing the context. Used before writing
    /// a recovery file and before replacing persisted registry rows.
    func validateSnapshotEntries(_ snapshot: [BackupIdentitySnapshotEntry]) throws {
        var logicalKeys = Set<String>()
        var registryKeys = Set<String>()
        for entry in snapshot {
            guard let type = BackupIdentityModelType(rawValue: entry.modelType),
                  let origin = BackupIdentityOrigin(rawValue: entry.originRaw),
                  let evidence = BackupIdentityEvidence(rawValue: entry.evidenceRaw) else {
                throw BackupIdentityRegistryError.invalidMetadata(entry.registryKey)
            }

            let logicalKey = "\(type.rawValue)|\(entry.objectUUID.uuidString.lowercased())"
            guard entry.registryKey == logicalKey,
                  logicalKeys.insert(logicalKey).inserted,
                  registryKeys.insert(entry.registryKey).inserted else {
                throw BackupIdentityRegistryError.duplicate(logicalKey)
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
                throw BackupIdentityRegistryError.invalidMetadata("provenance/preuve incohérentes pour \(logicalKey)")
            }

            if origin == .synthetic && evidence == .migrationDerivation {
                guard let sourceVersion = entry.sourceVersion,
                      (0...4).contains(sourceVersion),
                      let hash = entry.derivationKeyHash,
                      Self.isSHA256Hex(hash) else {
                    throw BackupIdentityRegistryError.invalidMetadata("hash de dérivation absent pour \(logicalKey)")
                }
            } else {
                guard entry.derivationKeyHash == nil else {
                    throw BackupIdentityRegistryError.invalidMetadata("hash de dérivation inattendu pour \(logicalKey)")
                }
            }
            if let sourceVersion = entry.sourceVersion {
                guard (0...NexoraBackup.currentVersion).contains(sourceVersion) else {
                    throw BackupIdentityRegistryError.invalidMetadata("version source invalide pour \(logicalKey)")
                }
            }
        }
    }

    private static func isSHA256Hex(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        return value.unicodeScalars.allSatisfy { hex.contains($0) }
    }

    // MARK: Bootstrap and validation

    /// Classifies every object already present before this registry existed as
    /// unclassified. It is idempotent and never assigns native retroactively.
    func bootstrapExistingObjects(context: ModelContext) throws {
        guard registryAvailable(in: context) else {
            throw BackupIdentityRegistryError.unavailable
        }
        var existingRegistryKeys = Set(
            try context.fetch(FetchDescriptor<BackupIdentityRecord>()).map(\.registryKey)
        )
        var insertedRecords: [BackupIdentityRecord] = []
        for object in try allBusinessObjects(in: context) {
            if let descriptor = Self.descriptor(for: object) {
                let key = Self.key(for: descriptor)
                guard existingRegistryKeys.insert(key).inserted else { continue }
                let record = BackupIdentityRecord(
                    modelType: descriptor.type,
                    objectUUID: descriptor.id,
                    origin: .unclassified,
                    evidence: .preRegistryObject
                )
                context.insert(record)
                insertedRecords.append(record)
            }
        }
        guard !insertedRecords.isEmpty else { return }
        do {
            try context.save()
        } catch {
            // Ne pas appeler rollback() sur le contexte partagé : cela pourrait
            // annuler des mutations sans rapport. Les lignes préparées par le
            // bootstrap sont retirées du contexte afin qu'une nouvelle
            // tentative puisse repartir proprement.
            for record in insertedRecords {
                context.delete(record)
            }
            throw error
        }
    }

    func validate(context: ModelContext) throws -> BackupIdentityValidationReport {
        try ensureRegistryAvailable(in: context)
        let records = try context.fetch(FetchDescriptor<BackupIdentityRecord>())
        let businessObjects = try allBusinessObjects(in: context)
        var issues: [BackupIdentityIssue] = []
        var keys = Set<String>()
        let registryKeys = Set(records.map(\.registryKey))
        var objectKeys = Set<String>()
        var objectDescriptors: [(type: BackupIdentityModelType, id: UUID, key: String)] = []

        for object in businessObjects {
            guard let descriptor = Self.descriptor(for: object) else { continue }
            let key = Self.key(for: descriptor)
            if !objectKeys.insert(key).inserted {
                issues.append(.init(kind: .duplicateLogicalKey, modelType: descriptor.type.rawValue, objectUUID: descriptor.id, detail: key))
            }
            objectDescriptors.append((descriptor.type, descriptor.id, key))
        }

        for record in records {
            let key = "\(record.modelType)|\(record.objectUUID.uuidString.lowercased())"
            if !keys.insert(key).inserted {
                issues.append(.init(kind: .duplicateLogicalKey, modelType: record.modelType, objectUUID: record.objectUUID, detail: key))
            }
            if record.registryKey != key {
                issues.append(.init(kind: .invalidMetadata, modelType: record.modelType, objectUUID: record.objectUUID, detail: "registryKey=\(record.registryKey), attendu=\(key)"))
            }
            guard BackupIdentityModelType(rawValue: record.modelType) != nil,
                  let origin = BackupIdentityOrigin(rawValue: record.originRaw),
                  let evidence = BackupIdentityEvidence(rawValue: record.evidenceRaw) else {
                issues.append(.init(kind: .invalidMetadata, modelType: record.modelType, objectUUID: record.objectUUID, detail: record.registryKey))
                continue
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
            if !validEvidence {
                issues.append(.init(kind: .invalidMetadata, modelType: record.modelType, objectUUID: record.objectUUID, detail: "provenance/preuve incohérentes"))
            }
            if let sourceVersion = record.sourceVersion,
               !(0...NexoraBackup.currentVersion).contains(sourceVersion) {
                issues.append(.init(kind: .invalidMetadata, modelType: record.modelType, objectUUID: record.objectUUID, detail: "version source invalide"))
            }
            if origin == .synthetic && evidence == .migrationDerivation {
                if let sourceVersion = record.sourceVersion,
                   (0...4).contains(sourceVersion),
                   let hash = record.derivationKeyHash,
                   Self.isSHA256Hex(hash) {
                    // Valid synthetic metadata.
                } else {
                    issues.append(.init(kind: .invalidMetadata, modelType: record.modelType, objectUUID: record.objectUUID, detail: "hash/version de dérivation invalides"))
                }
            } else if record.derivationKeyHash != nil {
                issues.append(.init(kind: .invalidMetadata, modelType: record.modelType, objectUUID: record.objectUUID, detail: "hash de dérivation inattendu"))
            }
            if !objectKeys.contains(key) {
                issues.append(.init(kind: .orphanRecord, modelType: record.modelType, objectUUID: record.objectUUID, detail: record.registryKey))
            }
        }

        for descriptor in objectDescriptors where !registryKeys.contains(descriptor.key) {
            issues.append(.init(
                kind: .missingRecord,
                modelType: descriptor.type.rawValue,
                objectUUID: descriptor.id,
                detail: descriptor.type.rawValue
            ))
        }
        return BackupIdentityValidationReport(issues: issues)
    }

    // MARK: Internal helpers

    private func ensureRegistryAvailable(in context: ModelContext) throws {
        guard registryAvailable(in: context) else {
            throw BackupIdentityRegistryError.unavailable
        }
    }

    private func registryAvailable(in context: ModelContext) -> Bool {
        let entityName = String(describing: BackupIdentityRecord.self)
        guard context.container.schema.entities.contains(where: { $0.name == entityName }) else {
            reportIdentityRegistryError("Modèle BackupIdentityRecord absent du schéma SwiftData.")
            return false
        }
        do {
            var request = FetchDescriptor<BackupIdentityRecord>()
            request.fetchLimit = 1
            _ = try context.fetch(request)
            return true
        } catch {
            reportIdentityRegistryError("Modèle BackupIdentityRecord absent du conteneur : \(error.localizedDescription)")
            return false
        }
    }

    private func find(descriptor: (type: BackupIdentityModelType, id: UUID), in context: ModelContext) throws -> BackupIdentityRecord? {
        let key = "\(descriptor.type.rawValue)|\(descriptor.id.uuidString.lowercased())"
        var request = FetchDescriptor<BackupIdentityRecord>(predicate: #Predicate { $0.registryKey == key })
        request.fetchLimit = 2
        let matches = try context.fetch(request)
        if matches.count > 1 {
            throw BackupIdentityRegistryError.duplicate(key)
        }
        return matches.first
    }

    private func descendants(of object: Any) -> [Any] {
        if let program = object as? Program {
            var result: [Any] = []
            for workout in program.workouts {
                result.append(workout)
                result.append(contentsOf: descendants(of: workout))
            }
            return result
        }
        if let workout = object as? WorkoutTemplate {
            var result: [Any] = []
            for exercise in workout.exercises {
                result.append(exercise)
                result.append(contentsOf: descendants(of: exercise))
            }
            return result
        }
        if let workout = object as? CompletedWorkout {
            var result: [Any] = []
            for exercise in workout.exercises {
                result.append(exercise)
                result.append(contentsOf: descendants(of: exercise))
            }
            return result
        }
        if let exercise = object as? CompletedExercise {
            return exercise.sets
        }
        return []
    }

    private func allBusinessObjects(in context: ModelContext) throws -> [Any] {
        var objects: [Any] = []
        objects.append(contentsOf: try context.fetch(FetchDescriptor<Program>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<WorkoutTemplate>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<ExerciseTemplate>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<CompletedWorkout>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<CompletedExercise>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<CompletedSet>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<MovieEntry>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<SeriesEntry>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<AnimeEntry>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<GameEntry>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<ProjectEntry>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<LearningEntry>()).map { $0 as Any })
        objects.append(contentsOf: try context.fetch(FetchDescriptor<FavoriteRecipe>()).map { $0 as Any })
        return objects
    }

    private func contains(type: BackupIdentityModelType, id: UUID, in context: ModelContext) throws -> Bool {
        switch type {
        case .program: return try context.fetch(FetchDescriptor<Program>()).contains { $0.id == id }
        case .workoutTemplate: return try context.fetch(FetchDescriptor<WorkoutTemplate>()).contains { $0.id == id }
        case .exerciseTemplate: return try context.fetch(FetchDescriptor<ExerciseTemplate>()).contains { $0.id == id }
        case .completedWorkout: return try context.fetch(FetchDescriptor<CompletedWorkout>()).contains { $0.id == id }
        case .completedExercise: return try context.fetch(FetchDescriptor<CompletedExercise>()).contains { $0.id == id }
        case .completedSet: return try context.fetch(FetchDescriptor<CompletedSet>()).contains { $0.id == id }
        case .movieEntry: return try context.fetch(FetchDescriptor<MovieEntry>()).contains { $0.id == id }
        case .seriesEntry: return try context.fetch(FetchDescriptor<SeriesEntry>()).contains { $0.id == id }
        case .animeEntry: return try context.fetch(FetchDescriptor<AnimeEntry>()).contains { $0.id == id }
        case .gameEntry: return try context.fetch(FetchDescriptor<GameEntry>()).contains { $0.id == id }
        case .projectEntry: return try context.fetch(FetchDescriptor<ProjectEntry>()).contains { $0.id == id }
        case .learningEntry: return try context.fetch(FetchDescriptor<LearningEntry>()).contains { $0.id == id }
        case .favoriteRecipe: return try context.fetch(FetchDescriptor<FavoriteRecipe>()).contains { $0.id == id }
        }
    }
}
