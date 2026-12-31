import Foundation
import SwiftData

/// Résultat d'une restauration, destiné à l'interface.
struct RestoreReport {
    let programs: Int
    let workouts: Int
    let logBookEntries: Int
    let favorites: Int
    let sourceVersion: Int

    var total: Int { programs + workouts + logBookEntries + favorites }
}

enum BackupError: LocalizedError {
    case unreadableFile
    case invalidJSON(String)
    case unsupportedVersion(Int)
    case emptyBackup
    case saveFailed(String)
    case noBackupFolderSelected
    case securityScopeFailed
    case checksumMismatch
    case preRestoreSnapshotFailed
    case bookmarkInvalid
    case bookmarkCreationFailed(String)
    case folderUnavailable(String)
    case folderNotICloudDrive
    case folderNotWritable(String)
    case folderCreationFailed(String)
    case verificationFailed(String)
    case duplicateIdentifier(String)
    case invalidRelation(String)
    case invalidValue(String)
    case missingRequiredField(String)
    case unknownEnum(String)
    case invalidDate(String)

    var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "Le fichier n'a pas pu être ouvert."
        case .invalidJSON(let detail):
            return "Ce fichier n'est pas une sauvegarde Nexora valide (\(detail))."
        case .unsupportedVersion(let version):
            return "Cette sauvegarde utilise un format (version \(version)) que cette version de Nexora ne sait pas lire."
        case .emptyBackup:
            return "La sauvegarde ne contient aucune donnée à restaurer."
        case .saveFailed(let detail):
            return "Les données n'ont pas pu être enregistrées : \(detail)"
        case .noBackupFolderSelected:
            return "Aucun dossier de sauvegarde externe n'a été choisi. Allez dans Réglages > Sauvegarde pour en choisir un."
        case .securityScopeFailed:
            return "Impossible d'accéder au dossier de sauvegarde. Veuillez le sélectionner à nouveau dans les réglages."
        case .checksumMismatch:
            return "La sauvegarde est corrompue (somme de contrôle invalide). Le fichier a peut-être été modifié ou tronqué."
        case .preRestoreSnapshotFailed:
            return "Impossible de créer l'instantané de sécurité avant restauration."
        case .bookmarkInvalid:
            return "Le dossier de sauvegarde n'est plus accessible. Sélectionnez-le à nouveau dans les réglages."
        case .bookmarkCreationFailed(let detail):
            return "Impossible d'enregistrer l'autorisation d'accès au dossier : \(detail)"
        case .folderUnavailable(let detail):
            return "Le dossier de sauvegarde est introuvable ou invalide : \(detail)"
        case .folderNotICloudDrive:
            return "Ce dossier n'est pas dans iCloud Drive. Choisissez un dossier iCloud Drive pour que la sauvegarde survive à une désinstallation."
        case .folderNotWritable(let detail):
            return "Le dossier de sauvegarde n'est pas accessible en écriture : \(detail)"
        case .folderCreationFailed(let detail):
            return "Impossible de créer le sous-dossier Nexora : \(detail)"
        case .verificationFailed(let detail):
            return "La sauvegarde n'a pas pu être vérifiée après écriture : \(detail)"
        case .duplicateIdentifier(let detail):
            return "La sauvegarde contient un identifiant dupliqué : \(detail)"
        case .invalidRelation(let detail):
            return "La sauvegarde contient une relation invalide : \(detail)"
        case .invalidValue(let detail):
            return "La sauvegarde contient une valeur métier invalide : \(detail)"
        case .missingRequiredField(let detail):
            return "La sauvegarde ne contient pas le champ obligatoire : \(detail)"
        case .unknownEnum(let detail):
            return "La sauvegarde contient une valeur d'enum inconnue : \(detail)"
        case .invalidDate(let detail):
            return "La sauvegarde contient une date incohérente : \(detail)"
        }
    }
}

final class BackupManager {
    static let shared = BackupManager()

    private let injectedActiveDurationStore: (any WorkoutActiveDurationStore)?

    init(activeDurationStore: (any WorkoutActiveDurationStore)? = nil) {
        self.injectedActiveDurationStore = activeDurationStore
    }

    @MainActor
    var activeDurationStore: any WorkoutActiveDurationStore {
        injectedActiveDurationStore ?? FileWorkoutActiveDurationStore.shared
    }

    /// Nom du fichier écrit dans le dossier Documents.
    static let backupFileName = "Nexora_Sauvegarde.json"

    /// Fichier temporaire de secours écrit avant une restauration.
    /// Survit à un crash de l'application pendant la restauration.
    static let restoreFallbackFileName = ".Nexora_Restore_Fallback.json"

    /// Fichier d'instantané pré-restauration (accessible à l'utilisateur pour recovery manuel).
    static let preRestoreSnapshotFileName = "Nexora_PreRestore_Snapshot.json"

    /// Sous-dossier créé dans le dossier iCloud Drive choisi par l'utilisateur.
    static let externalBackupFolderName = "Nexora"

    /// Fichier de sauvegarde le plus récent, publié après vérification.
    static let latestExternalBackupFileName = "Nexora_Backup_Latest.json"

    /// Archives récupérables des versions précédentes de `Latest`.
    private static let latestPreviousFilePrefix = ".Nexora_Backup_Latest_Previous_"

    /// Préfixe des sauvegardes horodatées gérées par la rotation.
    static let externalBackupFilePrefix = "Nexora_Backup_"

    /// Manifeste local des fichiers externes produits par cette application.
    static let managedBackupManifestFileName = "Nexora_External_Backup_Manifest.json"

    /// Clé UserDefaults pour stocker le bookmark du dossier de sauvegarde externe.
    private static let backupFolderBookmarkKey = "externalBackupFolderBookmark"

    /// Clé UserDefaults pour le nom affiché du dossier sélectionné.
    private static let backupFolderDisplayNameKey = "externalBackupFolderDisplayName"

    /// Clés UserDefaults du dernier état de sauvegarde externe.
    private static let lastExternalBackupStatusKey = "lastExternalBackupStatus"
    private static let lastExternalBackupFailureKey = "lastExternalBackupFailure"
    private static let lastExternalBackupStatusPersistenceErrorKey = "lastExternalBackupStatusPersistenceError"

    /// Avertissements dynamiques recalculés à chaque vérification.
    private static let missingBackupWarning = "Le fichier de sauvegarde n'est plus visible dans le dossier."
    private static let backupVerificationWarningPrefix = "Le fichier de sauvegarde n'a pas pu être vérifié"
    private static let backupMismatchWarning = "Le fichier de sauvegarde ne correspond plus à l'état enregistré."
    private static let missingLatestWarning = "Le fichier Nexora_Backup_Latest.json n'est plus visible dans le dossier."
    private static let latestMismatchWarning = "Le fichier Nexora_Backup_Latest.json ne correspond pas à la dernière sauvegarde."
    private static let latestVerificationWarningPrefix = "Le fichier Nexora_Backup_Latest.json n'a pas pu être vérifié"

    /// Nombre maximum de sauvegardes horodatées à conserver (rotation).
    private static let maxExternalBackups = 10

    private static var bookmarkCreationOptions: URL.BookmarkCreationOptions {
        #if os(macOS)
        return [.minimalBookmark, .withSecurityScope]
        #else
        return [.minimalBookmark]
        #endif
    }

    private static var bookmarkResolutionOptions: URL.BookmarkResolutionOptions {
        #if os(macOS)
        return .withSecurityScope
        #else
        return []
        #endif
    }

    private enum ManifestReadResult {
        case absent
        case valid(ManagedBackupManifest)
        case invalid(String)
    }

    private struct CoordinatedDirectoryEntry {
        let url: URL
        let isRegularFile: Bool
        let modificationDate: Date
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    nonisolated private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - External Backup Folder Management

    /// Bookmark data for the external backup folder (stored in UserDefaults).
    @MainActor
    private var backupFolderBookmarkData: Data? {
        get { UserDefaults.standard.data(forKey: Self.backupFolderBookmarkKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.backupFolderBookmarkKey) }
    }

    /// Indique si un dossier a été configuré, sans garantir qu'il soit accessible.
    @MainActor
    var isExternalBackupFolderConfigured: Bool {
        backupFolderBookmarkData != nil
    }

    /// Ouvre le dossier sélectionné avec un security scope et prépare `Nexora/`.
    ///
    /// L'appelant doit impérativement appeler `stopAccessing()` sur le résultat.
    @MainActor
    private func openExternalBackupFolder(performWriteProbe: Bool) throws -> ScopedBackupFolder {
        guard let bookmarkData = backupFolderBookmarkData else {
            throw BackupError.noBackupFolderSelected
        }

        var isStale = false
        let selectedURL: URL
        do {
            // Le bookmark créé depuis le sélecteur de documents conserve le
            // security scope afin d'être utilisable après un redémarrage.
            selectedURL = try URL(
                resolvingBookmarkData: bookmarkData,
                options: Self.bookmarkResolutionOptions,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            throw BackupError.bookmarkInvalid
        }

        guard selectedURL.startAccessingSecurityScopedResource() else {
            throw BackupError.securityScopeFailed
        }

        do {
            if isStale {
                do {
                    let refreshedBookmark = try selectedURL.bookmarkData(
                        options: Self.bookmarkCreationOptions,
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    )
                    backupFolderBookmarkData = refreshedBookmark
                } catch {
                    throw BackupError.bookmarkCreationFailed(error.localizedDescription)
                }
            }

            try Self.validateExternalFolder(selectedURL)
            let targetURL = try Self.ensureNexoraFolder(in: selectedURL)

            if performWriteProbe {
                try Self.verifyWritableDirectory(targetURL)
            }

            return ScopedBackupFolder(
                selectedURL: selectedURL,
                targetURL: targetURL,
                didStartAccessing: true
            )
        } catch {
            selectedURL.stopAccessingSecurityScopedResource()
            throw error
        }
    }

    /// Vérifie l'état réel du dossier : configuré, accessible et iCloud.
    ///
    /// Cette vérification ouvre puis ferme systématiquement le security scope.
    @MainActor
    func checkExternalBackupFolder() -> BackupFolderStatus {
        guard isExternalBackupFolderConfigured else {
            return .notConfigured
        }

        var status = BackupFolderStatus(isConfigured: true)
        status.displayName = UserDefaults.standard.string(forKey: Self.backupFolderDisplayNameKey)

        do {
            let folder = try openExternalBackupFolder(performWriteProbe: true)
            defer { folder.stopAccessing() }

            status.isAccessible = true
            status.isICloudDrive = true
            status.displayName = Self.displayName(for: folder.selectedURL)
            UserDefaults.standard.set(status.displayName, forKey: Self.backupFolderDisplayNameKey)

            if folder.targetURL.standardizedFileURL == folder.selectedURL.standardizedFileURL {
                status.targetDisplayName = Self.displayName(for: folder.targetURL)
            } else {
                status.targetDisplayName = "\(Self.displayName(for: folder.selectedURL)) / \(folder.targetURL.lastPathComponent)"
            }
        } catch {
            status.errorMessage = Self.localizedMessage(for: error)
        }

        return status
    }

    /// Configure le dossier de sauvegarde externe à partir d'une URL choisie par l'utilisateur.
    ///
    /// Le dossier doit être dans iCloud Drive. Un dossier « Sur mon iPhone » est
    /// refusé : il ne protège pas contre une désinstallation.
    @MainActor
    func setExternalBackupFolder(_ url: URL) throws {
        guard url.startAccessingSecurityScopedResource() else {
            throw BackupError.securityScopeFailed
        }
        defer { url.stopAccessingSecurityScopedResource() }

        try Self.validateExternalFolder(url)
        let targetURL = try Self.ensureNexoraFolder(in: url)
        try Self.verifyWritableDirectory(targetURL)

        let bookmark: Data
        do {
            bookmark = try url.bookmarkData(
                options: Self.bookmarkCreationOptions,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            throw BackupError.bookmarkCreationFailed(error.localizedDescription)
        }

        // Valider immédiatement le bookmark avant de le conserver.
        var isStale = false
        do {
            _ = try URL(
                resolvingBookmarkData: bookmark,
                options: Self.bookmarkResolutionOptions,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            throw BackupError.bookmarkInvalid
        }
        guard !isStale else {
            throw BackupError.bookmarkInvalid
        }

        backupFolderBookmarkData = bookmark
        let defaults = UserDefaults.standard
        defaults.set(Self.displayName(for: url), forKey: Self.backupFolderDisplayNameKey)
        defaults.removeObject(forKey: Self.lastExternalBackupStatusKey)
        defaults.removeObject(forKey: Self.lastExternalBackupFailureKey)
        defaults.removeObject(forKey: Self.lastExternalBackupStatusPersistenceErrorKey)
        defaults.removeObject(forKey: "lastExternalBackupDate")
    }

    /// Supprime la référence au dossier de sauvegarde externe.
    ///
    /// Aucun fichier de sauvegarde n'est supprimé.
    @MainActor
    func clearExternalBackupFolder() {
        backupFolderBookmarkData = nil
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.backupFolderDisplayNameKey)
        defaults.removeObject(forKey: Self.lastExternalBackupStatusKey)
        defaults.removeObject(forKey: Self.lastExternalBackupFailureKey)
        defaults.removeObject(forKey: Self.lastExternalBackupStatusPersistenceErrorKey)
        defaults.removeObject(forKey: "lastExternalBackupDate")
    }

    // MARK: - Validation du dossier externe

    /// Vérifie que le dossier sélectionné est un vrai dossier iCloud Drive,
    /// extérieur au sandbox de l'application.
    static func validateExternalFolder(_ url: URL) throws {
        if let containerPath = appContainerPath() {
            let path = url.standardizedFileURL.path
            if path == containerPath || path.hasPrefix(containerPath + "/") {
                throw BackupError.folderUnavailable("Le dossier sélectionné est à l'intérieur de l'application.")
            }
        }

        let isDirectory: Bool
        do {
            isDirectory = try coordinatedRead(at: url) { coordinatedURL in
                var value: ObjCBool = false
                guard FileManager.default.fileExists(atPath: coordinatedURL.path, isDirectory: &value) else {
                    throw BackupError.folderUnavailable("Le dossier n'existe pas.")
                }
                return value.boolValue
            }
        } catch let error as BackupError {
            throw error
        } catch {
            throw BackupError.folderUnavailable(error.localizedDescription)
        }
        guard isDirectory else {
            throw BackupError.folderUnavailable("L'élément sélectionné n'est pas un dossier.")
        }
        guard isICloudDriveFolder(url) else {
            throw BackupError.folderNotICloudDrive
        }
    }

    /// Crée `Nexora/` dans le dossier sélectionné si nécessaire.
    ///
    /// Si l'utilisateur a déjà sélectionné un dossier nommé `Nexora`, il est
    /// utilisé directement pour éviter `Nexora/Nexora`.
    static func ensureNexoraFolder(in selectedURL: URL) throws -> URL {
        let targetURL: URL
        if selectedURL.lastPathComponent.caseInsensitiveCompare(externalBackupFolderName) == .orderedSame {
            targetURL = selectedURL
        } else {
            targetURL = selectedURL.appendingPathComponent(externalBackupFolderName, isDirectory: true)
        }

        let existingDirectory: Bool?
        do {
            existingDirectory = try coordinatedRead(at: targetURL) { coordinatedURL in
                var value: ObjCBool = false
                guard FileManager.default.fileExists(atPath: coordinatedURL.path, isDirectory: &value) else {
                    return nil
                }
                return value.boolValue
            }
        } catch {
            // Une URL absente est le cas normal avant la création de Nexora/.
            // Une erreur de fournisseur sera détectée par la création coordonnée.
            existingDirectory = nil
        }

        if let existingDirectory {
            guard existingDirectory else {
                throw BackupError.folderCreationFailed(
                    "Un fichier nommé \(externalBackupFolderName) existe déjà à cet emplacement."
                )
            }
        } else {
            do {
                try coordinatedWrite(at: selectedURL) { _ in
                    try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
                }
            } catch {
                throw BackupError.folderCreationFailed(error.localizedDescription)
            }
        }

        return targetURL
    }

    /// Vérifie réellement l'écriture et la relecture dans le dossier cible.
    static func verifyWritableDirectory(_ directoryURL: URL) throws {
        let probeURL = directoryURL.appendingPathComponent(".Nexora_Access_\(UUID().uuidString).tmp")
        let payload = Data("Nexora".utf8)

        do {
            try coordinatedWrite(at: probeURL) { coordinatedURL in
                try payload.write(to: coordinatedURL, options: .atomic)
            }
            let readBack = try coordinatedRead(at: probeURL) { coordinatedURL in
                try Data(contentsOf: coordinatedURL)
            }
            guard readBack == payload else {
                throw BackupError.folderNotWritable("La relecture du fichier de test a échoué.")
            }
            cleanupTemporaryFile(at: probeURL)
        } catch {
            cleanupTemporaryFile(at: probeURL)
            if let backupError = error as? BackupError {
                throw backupError
            }
            throw BackupError.folderNotWritable(error.localizedDescription)
        }
    }

    /// Détecte iCloud Drive en exigeant le chemin réel d'iCloud Drive.
    ///
    /// Le simple indicateur `isUbiquitousItem` ne suffit pas : il vaut aussi
    /// pour le conteneur iCloud privé d'une application. Le dossier choisi doit
    /// donc se trouver sous `Mobile Documents/com~apple~CloudDocs`.
    static func isICloudDriveFolder(_ url: URL) -> Bool {
        let components = url.standardizedFileURL.pathComponents
        guard let index = components.firstIndex(of: "Mobile Documents"),
              components.indices.contains(index + 1) else {
            return false
        }
        return components[index + 1] == "com~apple~CloudDocs"
    }

    /// Nom lisible du dossier, y compris pour la racine technique d'iCloud Drive.
    private static func displayName(for url: URL) -> String {
        let name = url.lastPathComponent
        if name.isEmpty || name == "com~apple~CloudDocs" {
            return "iCloud Drive"
        }
        return name
    }

    private static func appContainerPath() -> String? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .deletingLastPathComponent()
            .standardizedFileURL
            .path
    }

    /// Coordonne un accès en écriture dans un emplacement fourni par le
    /// sélecteur de documents. Les fournisseurs de fichiers (dont iCloud Drive)
    /// peuvent modifier ce contenu depuis un autre processus.
    private static func coordinatedWrite<T>(at url: URL, _ operation: (URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<T, Error>?

        coordinator.coordinate(writingItemAt: url, options: .forMerging, error: &coordinationError) { coordinatedURL in
            do {
                result = .success(try operation(coordinatedURL))
            } catch {
                result = .failure(error)
            }
        }

        if let result {
            return try result.get()
        }
        throw BackupError.folderNotWritable(
            coordinationError?.localizedDescription ?? "La coordination du fournisseur de fichiers a échoué."
        )
    }

    /// Coordonne une relecture du fichier afin que sa vérification ne se fasse
    /// pas pendant qu'un fournisseur de fichiers remplace son contenu.
    private static func coordinatedRead<T>(at url: URL, _ operation: (URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<T, Error>?

        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
            do {
                result = .success(try operation(coordinatedURL))
            } catch {
                result = .failure(error)
            }
        }

        if let result {
            return try result.get()
        }
        throw BackupError.unreadableFile
    }

    /// Nettoie un temporaire sans transformer un échec de nettoyage en échec
    /// d'une sauvegarde déjà vérifiée ; l'échec reste toutefois journalisé.
    private static func cleanupTemporaryFile(at url: URL) {
        do {
            try coordinatedWrite(at: url) { coordinatedURL in
                guard FileManager.default.fileExists(atPath: coordinatedURL.path) else { return }
                try FileManager.default.removeItem(at: coordinatedURL)
            }
        } catch {
            DebugLog.shared.append("Nettoyage temporaire impossible (\(url.lastPathComponent)) : \(error.localizedDescription)")
        }
    }

    /// Énumère un dossier externe dans une coordination de lecture unique.
    private static func coordinatedDirectoryEntries(at directoryURL: URL) throws -> [CoordinatedDirectoryEntry] {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<[CoordinatedDirectoryEntry], Error>?

        coordinator.coordinate(readingItemAt: directoryURL, options: [], error: &coordinationError) { coordinatedURL in
            do {
                let urls = try FileManager.default.contentsOfDirectory(
                    at: coordinatedURL,
                    includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                )
                let entries = try urls.map { url -> CoordinatedDirectoryEntry in
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
                    return CoordinatedDirectoryEntry(
                        url: url,
                        isRegularFile: values.isRegularFile == true,
                        modificationDate: values.contentModificationDate ?? .distantPast
                    )
                }
                result = .success(entries)
            } catch {
                result = .failure(error)
            }
        }

        if let result {
            return try result.get()
        }
        throw BackupError.folderUnavailable(
            coordinationError?.localizedDescription ?? "La lecture coordonnée du dossier a échoué."
        )
    }

    private static func directoryEntry(
        named name: String,
        in entries: [CoordinatedDirectoryEntry]
    ) -> CoordinatedDirectoryEntry? {
        entries.first { $0.url.lastPathComponent == name }
    }

    private static func manifestReadResult() -> ManifestReadResult {
        guard let url = try? documentsURL(fileName: managedBackupManifestFileName) else {
            return .invalid("URL du manifeste indisponible")
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .absent
        }

        do {
            let data = try Data(contentsOf: url)
            let manifest = try decoder.decode(ManagedBackupManifest.self, from: data)
            guard manifest.version == ManagedBackupManifest.currentVersion else {
                return .invalid("version de manifeste inconnue")
            }
            return .valid(manifest)
        } catch {
            return .invalid(error.localizedDescription)
        }
    }

    /// Publie le manifeste local après écriture et relecture du temporaire.
    /// Le manifeste existant n'est jamais supprimé avant que le nouveau soit
    /// entièrement encodé, relu et décodable.
    private static func persistManifest(_ manifest: ManagedBackupManifest) -> Result<Void, Error> {
        do {
            let url = try documentsURL(fileName: managedBackupManifestFileName)
            let temporaryURL = url.deletingLastPathComponent()
                .appendingPathComponent(".\(managedBackupManifestFileName)-\(UUID().uuidString).tmp")
            let data = try encoder.encode(manifest)
            try data.write(to: temporaryURL, options: .atomic)
            let readBack = try Data(contentsOf: temporaryURL)
            let decoded = try decoder.decode(ManagedBackupManifest.self, from: readBack)
            guard decoded == manifest else {
                throw BackupError.verificationFailed("le manifeste relu ne correspond pas au manifeste préparé.")
            }

            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temporaryURL)
            } else {
                try FileManager.default.moveItem(at: temporaryURL, to: url)
            }
            return .success(())
        } catch {
            if let url = try? documentsURL(fileName: managedBackupManifestFileName) {
                let temporaryPrefix = ".\(managedBackupManifestFileName)-"
                if let files = try? FileManager.default.contentsOfDirectory(
                    at: url.deletingLastPathComponent(),
                    includingPropertiesForKeys: nil,
                    options: []
                ) {
                    for file in files where file.lastPathComponent.hasPrefix(temporaryPrefix) {
                        do {
                            try FileManager.default.removeItem(at: file)
                        } catch {
                            DebugLog.shared.append("Nettoyage du manifeste temporaire impossible (\(file.lastPathComponent)) : \(error.localizedDescription)")
                        }
                    }
                }
            }
            return .failure(error)
        }
    }

    private static func manifestEntry(
        for backupURL: URL,
        directoryURL: URL,
        checksum: String,
        version: Int,
        createdAt: Date,
        fileSize: Int
    ) -> ManagedBackupManifestEntry {
        ManagedBackupManifestEntry(
            directoryPath: directoryURL.standardizedFileURL.path,
            fileName: backupURL.lastPathComponent,
            checksum: checksum,
            version: version,
            createdAt: createdAt,
            fileSize: fileSize
        )
    }

    private static func validateManifestEntry(
        _ entry: ManagedBackupManifestEntry,
        at directoryURL: URL
    ) throws -> NexoraBackup {
        guard entry.directoryPath == directoryURL.standardizedFileURL.path else {
            throw BackupError.verificationFailed("le fichier appartient à un autre dossier.")
        }
        let fileURL = directoryURL.appendingPathComponent(entry.fileName)
        let data = try coordinatedRead(at: fileURL) { coordinatedURL in
            try Data(contentsOf: coordinatedURL)
        }
        guard data.count == entry.fileSize else {
            throw BackupError.verificationFailed("la taille du fichier ne correspond pas au manifeste.")
        }
        let backup = try decodeBackup(from: data, allowEmpty: true)
        guard backup.version == entry.version,
              backup.checksum == entry.checksum,
              backup.verifyChecksum() else {
            throw BackupError.verificationFailed("le checksum ou la version ne correspond pas au manifeste.")
        }
        return backup
    }

    /// Coordonne un déplacement ou un remplacement sans laisser l'appelant
    /// utiliser une URL non coordonnée fournie par un File Provider.
    private static func coordinatedMove(from sourceURL: URL, to destinationURL: URL, replacing: Bool = false) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var operationError: Error?
        let destinationOptions: NSFileCoordinator.WritingOptions = replacing ? .forReplacing : .forMoving

        coordinator.coordinate(
            writingItemAt: sourceURL,
            options: .forMoving,
            writingItemAt: destinationURL,
            options: destinationOptions,
            error: &coordinationError
        ) { coordinatedSourceURL, coordinatedDestinationURL in
            do {
                if replacing {
                    _ = try FileManager.default.replaceItemAt(
                        coordinatedDestinationURL,
                        withItemAt: coordinatedSourceURL
                    )
                } else {
                    try FileManager.default.moveItem(at: coordinatedSourceURL, to: coordinatedDestinationURL)
                }
            } catch {
                operationError = error
            }
        }

        if let operationError {
            throw operationError
        }
        if let coordinationError {
            throw BackupError.folderNotWritable(coordinationError.localizedDescription)
        }
    }

    // MARK: - Export

    /// Construit la sauvegarde complète à partir du contexte SwiftData.
    /// Lève une erreur plutôt que de produire silencieusement un fichier partiel.
    @MainActor
    func makeBackup(context: ModelContext) throws -> NexoraBackup {
        try BackupIdentityRegistry.shared.ensureOperational()
        let identityReport = try BackupIdentityRegistry.shared.validate(context: context)
        guard identityReport.isValid else {
            throw BackupIdentityRegistryError.inconsistent(identityReport.issues.count)
        }

        let programs = try context.fetch(
            FetchDescriptor<Program>(sortBy: [SortDescriptor(\.createdAt, order: .forward)])
        )
        let workouts = try context.fetch(
            FetchDescriptor<CompletedWorkout>(sortBy: [SortDescriptor(\.date, order: .reverse)])
        )
        let movies = try context.fetch(FetchDescriptor<MovieEntry>())
        let series = try context.fetch(FetchDescriptor<SeriesEntry>())
        let animes = try context.fetch(FetchDescriptor<AnimeEntry>())
        let games = try context.fetch(FetchDescriptor<GameEntry>())
        let projects = try context.fetch(FetchDescriptor<ProjectEntry>())
        let learnings = try context.fetch(FetchDescriptor<LearningEntry>())
        let favorites = try context.fetch(FetchDescriptor<FavoriteRecipe>())

        let defaults = UserDefaults.standard

        let backup = NexoraBackup(
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0",
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0",
            programs: programs.map(Self.backupProgram(from:)),
            workouts: try workouts.map { workout in
                Self.backupWorkout(
                    from: workout,
                    activeDuration: try activeDurationStore.duration(for: workout.id)
                )
            },
            movies: movies.map(Self.backupMovie(from:)),
            series: series.map(Self.backupSerie(from:)),
            animes: animes.map(Self.backupAnime(from:)),
            games: games.map(Self.backupGame(from:)),
            projects: projects.map(Self.backupProjectEntry(from:)),
            learnings: learnings.map(Self.backupLearningEntry(from:)),
            favorites: favorites.map {
                BackupFavorite(id: $0.id, recipeID: $0.recipeID, dateAdded: $0.dateAdded)
            },
            settings: BackupSettings(
                appearance: defaults.string(forKey: "appearance"),
                appLogo: defaults.string(forKey: "appLogo"),
                reduceTransitions: defaults.object(forKey: "reduceTransitions") as? Bool,
                notificationsEnabled: defaults.object(forKey: "notificationsEnabled") as? Bool,
                reminderTimeSeconds: defaults.object(forKey: "reminderTime") as? Double
            )
        )

        // Le format JSON courant représente les enfants uniquement dans le
        // parent. Vérifier l'exhaustivité avant de publier quoi que ce soit,
        // plutôt que de perdre silencieusement un enfant indépendant.
        try validateExportCoverage(context: context, backup: backup)

        guard backup.checksum != nil else {
            throw BackupError.saveFailed(
                "les données n'ont pas pu être encodées de façon vérifiable (checksum indisponible)."
            )
        }
        // Valider aussi la sortie : une incohérence déjà présente dans
        // SwiftData ne doit jamais être publiée comme sauvegarde fiable.
        _ = try Self.validateAndMigrateBackup(backup, allowEmpty: true)
        return backup
    }

    /// Vérifie que le graphe SwiftData est entièrement représentable par le
    /// JSON courant et que chaque objet est sérialisé exactement une fois.
    /// Les relations nil sont autorisées par SwiftData, mais le format JSON
    /// actuel ne possède pas de collection plate pour les enfants orphelins :
    /// elles sont donc rejetées explicitement jusqu'au format v6.
    @MainActor
    private func validateExportCoverage(context: ModelContext, backup: NexoraBackup) throws {
        func ids(_ values: [UUID?], label: String) throws -> Set<UUID> {
            var result = Set<UUID>()
            for (index, value) in values.enumerated() {
                guard let value else {
                    throw BackupError.missingRequiredField("\(label)[\(index)].id")
                }
                guard result.insert(value).inserted else {
                    throw BackupError.duplicateIdentifier("\(label)[\(index)]")
                }
            }
            return result
        }

        func compare(_ expected: Set<UUID>, _ serialized: Set<UUID>, label: String) throws {
            guard expected == serialized else {
                throw BackupError.invalidRelation(
                    "l'export de \(label) ne correspond pas exactement aux objets SwiftData"
                )
            }
        }

        let programs = try context.fetch(FetchDescriptor<Program>())
        let templateWorkouts = try context.fetch(FetchDescriptor<WorkoutTemplate>())
        let templateExercises = try context.fetch(FetchDescriptor<ExerciseTemplate>())
        let completedWorkouts = try context.fetch(FetchDescriptor<CompletedWorkout>())
        let completedExercises = try context.fetch(FetchDescriptor<CompletedExercise>())
        let completedSets = try context.fetch(FetchDescriptor<CompletedSet>())
        let programIDs = Set(programs.map(\.id))
        let templateWorkoutIDs = Set(templateWorkouts.map(\.id))
        let completedWorkoutIDs = Set(completedWorkouts.map(\.id))
        let completedExerciseIDs = Set(completedExercises.map(\.id))

        for program in programs {
            for workout in program.workouts {
                guard workout.program?.id == program.id,
                      program.workouts.contains(where: { $0.id == workout.id }) else {
                    throw BackupError.invalidRelation("WorkoutTemplate \(workout.id) et Program \(program.id)")
                }
            }
        }
        for workout in templateWorkouts {
            guard let program = workout.program else {
                throw BackupError.invalidRelation(
                    "WorkoutTemplate \(workout.id) sans Program : le JSON courant ne peut pas préserver cet orphelin"
                )
            }
            guard programIDs.contains(program.id),
                  program.workouts.contains(where: { $0.id == workout.id }) else {
                throw BackupError.invalidRelation("inverse Program.workouts incohérent pour \(workout.id)")
            }
            for exercise in workout.exercises {
                guard exercise.workout?.id == workout.id else {
                    throw BackupError.invalidRelation("ExerciseTemplate \(exercise.id) et WorkoutTemplate \(workout.id)")
                }
            }
        }
        for exercise in templateExercises {
            guard let workout = exercise.workout else {
                throw BackupError.invalidRelation(
                    "ExerciseTemplate \(exercise.id) sans WorkoutTemplate : le JSON courant ne peut pas préserver cet orphelin"
                )
            }
            guard templateWorkoutIDs.contains(workout.id),
                  workout.exercises.contains(where: { $0.id == exercise.id }) else {
                throw BackupError.invalidRelation("inverse WorkoutTemplate.exercises incohérent pour \(exercise.id)")
            }
        }

        for workout in completedWorkouts {
            for exercise in workout.exercises {
                guard exercise.workout?.id == workout.id else {
                    throw BackupError.invalidRelation("CompletedExercise \(exercise.id) et CompletedWorkout \(workout.id)")
                }
            }
        }
        for exercise in completedExercises {
            guard let workout = exercise.workout else {
                throw BackupError.invalidRelation(
                    "CompletedExercise \(exercise.id) sans CompletedWorkout : le JSON courant ne peut pas préserver cet orphelin"
                )
            }
            guard completedWorkoutIDs.contains(workout.id),
                  workout.exercises.contains(where: { $0.id == exercise.id }) else {
                throw BackupError.invalidRelation("inverse CompletedWorkout.exercises incohérent pour \(exercise.id)")
            }
            for set in exercise.sets {
                guard set.exercise?.id == exercise.id else {
                    throw BackupError.invalidRelation("CompletedSet \(set.id) et CompletedExercise \(exercise.id)")
                }
            }
        }
        for set in completedSets {
            guard let exercise = set.exercise else {
                throw BackupError.invalidRelation(
                    "CompletedSet \(set.id) sans CompletedExercise : le JSON courant ne peut pas préserver cet orphelin"
                )
            }
            guard completedExerciseIDs.contains(exercise.id),
                  exercise.sets.contains(where: { $0.id == set.id }) else {
                throw BackupError.invalidRelation("inverse CompletedExercise.sets incohérent pour \(set.id)")
            }
        }

        let serializedProgramIDs = try ids(backup.programs.map(\.id), label: "programs")
        let serializedTemplateWorkoutIDs = try ids(
            backup.programs.flatMap { $0.workouts.map(\.id) },
            label: "programs.workouts"
        )
        let serializedTemplateExerciseIDs = try ids(
            backup.programs.flatMap { $0.workouts.flatMap { $0.exercises.map(\.id) } },
            label: "programs.workouts.exercises"
        )
        let serializedCompletedWorkoutIDs = try ids(backup.workouts.map(\.id), label: "workouts")
        let serializedCompletedExerciseIDs = try ids(
            backup.workouts.flatMap { $0.exercises.map(\.id) },
            label: "workouts.exercises"
        )
        let serializedCompletedSetIDs = try ids(
            backup.workouts.flatMap { $0.exercises.flatMap { $0.sets.map(\.id) } },
            label: "workouts.exercises.sets"
        )

        try compare(try ids(programs.map { Optional($0.id) }, label: "Program"), serializedProgramIDs, label: "Program")
        try compare(try ids(templateWorkouts.map { Optional($0.id) }, label: "WorkoutTemplate"), serializedTemplateWorkoutIDs, label: "WorkoutTemplate")
        try compare(try ids(templateExercises.map { Optional($0.id) }, label: "ExerciseTemplate"), serializedTemplateExerciseIDs, label: "ExerciseTemplate")
        try compare(try ids(completedWorkouts.map { Optional($0.id) }, label: "CompletedWorkout"), serializedCompletedWorkoutIDs, label: "CompletedWorkout")
        try compare(try ids(completedExercises.map { Optional($0.id) }, label: "CompletedExercise"), serializedCompletedExerciseIDs, label: "CompletedExercise")
        try compare(try ids(completedSets.map { Optional($0.id) }, label: "CompletedSet"), serializedCompletedSetIDs, label: "CompletedSet")

        let movies = try context.fetch(FetchDescriptor<MovieEntry>())
        let series = try context.fetch(FetchDescriptor<SeriesEntry>())
        let animes = try context.fetch(FetchDescriptor<AnimeEntry>())
        let games = try context.fetch(FetchDescriptor<GameEntry>())
        let projects = try context.fetch(FetchDescriptor<ProjectEntry>())
        let learnings = try context.fetch(FetchDescriptor<LearningEntry>())
        let favorites = try context.fetch(FetchDescriptor<FavoriteRecipe>())

        try compare(try ids(movies.map { Optional($0.id) }, label: "MovieEntry"), try ids(backup.movies.map(\.id), label: "movies"), label: "MovieEntry")
        try compare(try ids(series.map { Optional($0.id) }, label: "SeriesEntry"), try ids(backup.series.map(\.id), label: "series"), label: "SeriesEntry")
        try compare(try ids(animes.map { Optional($0.id) }, label: "AnimeEntry"), try ids(backup.animes.map(\.id), label: "animes"), label: "AnimeEntry")
        try compare(try ids(games.map { Optional($0.id) }, label: "GameEntry"), try ids(backup.games.map(\.id), label: "games"), label: "GameEntry")
        try compare(try ids(projects.map { Optional($0.id) }, label: "ProjectEntry"), try ids(backup.projects.map(\.id), label: "projects"), label: "ProjectEntry")
        try compare(try ids(learnings.map { Optional($0.id) }, label: "LearningEntry"), try ids(backup.learnings.map(\.id), label: "learnings"), label: "LearningEntry")
        try compare(try ids(favorites.map { Optional($0.id) }, label: "FavoriteRecipe"), try ids(backup.favorites.map(\.id), label: "favorites"), label: "FavoriteRecipe")
    }

    /// Encode et écrit la sauvegarde dans Documents. Retourne l'URL du fichier.
    @MainActor
    @discardableResult
    func writeBackup(context: ModelContext) throws -> URL {
        let backup = try makeBackup(context: context)
        guard backup.checksum != nil else {
            throw BackupError.saveFailed(
                "les données n'ont pas pu être encodées de façon vérifiable (checksum indisponible)."
            )
        }
        let data = try Self.encoder.encode(backup)
        let url = try Self.documentsURL(fileName: Self.backupFileName)
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Écrit une sauvegarde dans le dossier iCloud Drive choisi par l'utilisateur.
    ///
    /// Séquence : encodage → fichier temporaire → relecture/vérification →
    /// publication horodatée → vérification → `Latest` → rotation → état iCloud.
    /// Aucune ancienne sauvegarde n'est supprimée avant la validation complète.
    @MainActor
    @discardableResult
    func writeExternalBackup(context: ModelContext) throws -> ExternalBackupReport {
        do {
            let report = try performExternalBackupWrite(context: context)
            Self.storeSuccessfulStatus(report)
            return report
        } catch {
            Self.storeExternalBackupFailure(error)
            throw error
        }
    }

    @MainActor
    private func performExternalBackupWrite(context: ModelContext) throws -> ExternalBackupReport {
        let folder = try openExternalBackupFolder(performWriteProbe: false)
        defer { folder.stopAccessing() }

        let backup = try makeBackup(context: context)
        guard let expectedChecksum = backup.checksum else {
            throw BackupError.saveFailed(
                "les données n'ont pas pu être encodées de façon vérifiable (checksum indisponible)."
            )
        }

        let data: Data
        do {
            data = try Self.encoder.encode(backup)
        } catch {
            throw BackupError.saveFailed("encodage impossible (\(error.localizedDescription))")
        }

        let baseName = "\(Self.externalBackupFilePrefix)\(Self.fileTimestamp())"
        let temporaryURL = folder.targetURL.appendingPathComponent(
            ".\(baseName)-\(UUID().uuidString).tmp"
        )

        // 1. Écriture temporaire.
        do {
            try Self.coordinatedWrite(at: temporaryURL) { coordinatedURL in
                try data.write(to: coordinatedURL, options: .atomic)
            }
        } catch {
            Self.cleanupTemporaryFile(at: temporaryURL)
            throw BackupError.saveFailed("écriture temporaire impossible (\(error.localizedDescription))")
        }

        // 2. Relecture et vérification avant publication.
        let decoded: NexoraBackup
        do {
            let readBack = try Self.coordinatedRead(at: temporaryURL) { coordinatedURL in
                try Data(contentsOf: coordinatedURL)
            }
            decoded = try Self.decodeBackup(from: readBack, allowEmpty: true)
        } catch {
            Self.cleanupTemporaryFile(at: temporaryURL)
            throw BackupError.verificationFailed(error.localizedDescription)
        }

        guard decoded.checksum == expectedChecksum,
              decoded.version == backup.version,
              decoded.objectCount == backup.objectCount else {
            Self.cleanupTemporaryFile(at: temporaryURL)
            throw BackupError.verificationFailed("le contenu relu ne correspond pas à la sauvegarde préparée.")
        }

        // 3. Publication du fichier horodaté : déplacement du fichier vérifié,
        //    jamais un écrasement d'une sauvegarde existante.
        let finalURL = Self.uniqueFileURL(in: folder.targetURL, baseName: baseName)
        do {
            try Self.coordinatedMove(from: temporaryURL, to: finalURL)
        } catch {
            Self.cleanupTemporaryFile(at: temporaryURL)
            throw BackupError.saveFailed("publication du fichier horodaté impossible (\(error.localizedDescription))")
        }

        // 4. Nouvelle vérification du fichier publié.
        do {
            _ = try Self.verifyBackupFile(at: finalURL)
        } catch {
            throw BackupError.verificationFailed("le fichier publié n'a pas pu être relu (\(error.localizedDescription))")
        }

        // Le manifeste local est mis à jour uniquement après validation du
        // fichier publié. Un manifeste absent peut être initialisé ; un
        // manifeste invalide désactive toute suppression.
        let createdAt = Date()
        let newManifestEntry = Self.manifestEntry(
            for: finalURL,
            directoryURL: folder.targetURL,
            checksum: expectedChecksum,
            version: backup.version,
            createdAt: createdAt,
            fileSize: data.count
        )
        var manifestReadyForRotation = false
        var manifestWarnings: [String] = []
        switch Self.manifestReadResult() {
        case .absent:
            let manifest = ManagedBackupManifest(entries: [newManifestEntry])
            switch Self.persistManifest(manifest) {
            case .success:
                manifestReadyForRotation = true
            case .failure(let error):
                manifestWarnings.append("Le manifeste local n'a pas pu être publié : \(error.localizedDescription)")
            }
        case .valid(var manifest):
            manifest.entries.removeAll {
                $0.directoryPath == newManifestEntry.directoryPath && $0.fileName == newManifestEntry.fileName
            }
            manifest.entries.append(newManifestEntry)
            switch Self.persistManifest(manifest) {
            case .success:
                manifestReadyForRotation = true
            case .failure(let error):
                manifestWarnings.append("Le manifeste local n'a pas pu être mis à jour : \(error.localizedDescription)")
            }
        case .invalid(let detail):
            manifestWarnings.append("Le manifeste local est invalide (\(detail)) : aucune rotation destructive n'est autorisée.")
        }

        // 5. Mise à jour de Latest à partir des mêmes données vérifiées.
        var latestURL: URL?
        var warnings: [String] = manifestWarnings
        do {
            latestURL = try Self.publishLatestBackup(data: data, in: folder.targetURL)
        } catch {
            warnings.append(
                "Le fichier \(Self.latestExternalBackupFileName) n'a pas pu être mis à jour : \(error.localizedDescription)"
            )
        }

        // 6. État de synchronisation iCloud réel (jamais supposé).
        let syncState = Self.iCloudSyncState(for: finalURL)

        // 7. Rotation uniquement après validation complète de la nouvelle sauvegarde
        // et publication réussie du manifeste local.
        if manifestReadyForRotation {
            warnings.append(contentsOf: Self.rotateExternalBackups(in: folder.targetURL, keeping: finalURL))
        } else {
            warnings.append("Rotation désactivée : le manifeste local n'est pas vérifiable.")
        }

        return ExternalBackupReport(
            timestampedURL: finalURL,
            latestURL: latestURL,
            objectCount: backup.objectCount,
            checksum: expectedChecksum,
            verified: true,
            syncState: syncState,
            warnings: warnings
        )
    }

    /// Publie `Nexora_Backup_Latest.json` à partir d'un fichier temporaire vérifié.
    private static func publishLatestBackup(data: Data, in directoryURL: URL) throws -> URL {
        let latestURL = directoryURL.appendingPathComponent(latestExternalBackupFileName)
        let temporaryURL = directoryURL.appendingPathComponent(
            ".Nexora_Backup_Latest-\(UUID().uuidString).tmp"
        )

        do {
            try coordinatedWrite(at: temporaryURL) { coordinatedURL in
                try data.write(to: coordinatedURL, options: .atomic)
            }
            _ = try verifyBackupFile(at: temporaryURL)

            let entries = try coordinatedDirectoryEntries(at: directoryURL)
            if let latestEntry = directoryEntry(named: latestExternalBackupFileName, in: entries) {
                guard latestEntry.isRegularFile else {
                    throw BackupError.verificationFailed(
                        "un élément non-fichier nommé \(latestExternalBackupFileName) existe déjà et n'a pas été modifié."
                    )
                }

                // Conserver une copie récupérable de l'ancien Latest avant
                // tout remplacement. Le nom UUID évite d'écraser une archive
                // précédente et ces fichiers cachés ne participent jamais à la rotation.
                let previousURL = directoryURL.appendingPathComponent(
                    "\(latestPreviousFilePrefix)\(UUID().uuidString).json"
                )
                let previousData = try coordinatedRead(at: latestURL) { coordinatedURL in
                    try Data(contentsOf: coordinatedURL)
                }
                try coordinatedWrite(at: previousURL) { coordinatedURL in
                    try previousData.write(to: coordinatedURL, options: .atomic)
                }
                _ = try verifyBackupFile(at: previousURL)
                try coordinatedMove(from: temporaryURL, to: latestURL, replacing: true)
            } else {
                try coordinatedMove(from: temporaryURL, to: latestURL)
            }

            _ = try verifyBackupFile(at: latestURL)
            return latestURL
        } catch {
            cleanupTemporaryFile(at: temporaryURL)
            throw error
        }
    }

    /// Garde au maximum 10 sauvegardes horodatées, après validation de la nouvelle.
    ///
    /// Aucun fichier absent du manifeste local, ou dont le contenu ne correspond
    /// pas à ce manifeste, n'est supprimé.
    private static func rotateExternalBackups(in directoryURL: URL, keeping newBackupURL: URL) -> [String] {
        var warnings: [String] = []
        guard case .valid(let manifest) = manifestReadResult() else {
            return ["Rotation désactivée : le manifeste local est absent ou invalide."]
        }

        let entries = manifest.entries.filter {
            $0.directoryPath == directoryURL.standardizedFileURL.path
                && isManagedBackupFileName($0.fileName)
        }
        let directoryEntries: [CoordinatedDirectoryEntry]
        do {
            directoryEntries = try coordinatedDirectoryEntries(at: directoryURL)
        } catch {
            return ["La rotation des anciennes sauvegardes n'a pas pu être vérifiée : \(error.localizedDescription)"]
        }

        let newURL = newBackupURL.standardizedFileURL
        var validatedEntries: [(entry: ManagedBackupManifestEntry, url: URL)] = []
        for entry in entries {
            guard let directoryEntry = directoryEntry(named: entry.fileName, in: directoryEntries),
                  directoryEntry.isRegularFile else {
                warnings.append("Sauvegarde conservée : \(entry.fileName) est absente ou n'est pas un fichier.")
                continue
            }
            let fileURL = directoryURL.appendingPathComponent(entry.fileName)
            do {
                _ = try validateManifestEntry(entry, at: directoryURL)
                validatedEntries.append((entry, fileURL))
            } catch {
                warnings.append("Sauvegarde conservée : \(entry.fileName) n'est pas vérifiable (\(error.localizedDescription)).")
            }
        }

        // La nouvelle sauvegarde compte dans la limite de 10. Les fichiers
        // non validés ne comptent pas et ne sont jamais supprimés.
        let excess = validatedEntries.count - maxExternalBackups
        guard excess > 0 else { return warnings }

        let sorted = validatedEntries.sorted { lhs, rhs in
            if lhs.entry.createdAt == rhs.entry.createdAt {
                return lhs.entry.fileName > rhs.entry.fileName
            }
            return lhs.entry.createdAt > rhs.entry.createdAt
        }

        var removedNames: Set<String> = []
        for candidate in sorted.suffix(excess) {
            guard candidate.url.standardizedFileURL != newURL else { continue }
            do {
                try coordinatedWrite(at: candidate.url) { coordinatedURL in
                    try FileManager.default.removeItem(at: coordinatedURL)
                }
                removedNames.insert(candidate.entry.fileName)
            } catch {
                warnings.append(
                    "Ancienne sauvegarde non supprimée (\(candidate.entry.fileName)) : \(error.localizedDescription)"
                )
            }
        }

        if !removedNames.isEmpty {
            var updatedManifest = manifest
            updatedManifest.entries.removeAll {
                $0.directoryPath == directoryURL.standardizedFileURL.path
                    && removedNames.contains($0.fileName)
            }
            if case .failure(let error) = persistManifest(updatedManifest) {
                warnings.append("Le manifeste local n'a pas pu être mis à jour après rotation : \(error.localizedDescription)")
            }
        }

        return warnings
    }

    private static func uniqueFileURL(in directoryURL: URL, baseName: String) -> URL {
        // Un UUID évite le test-then-move non coordonné. Si un conflit
        // exceptionnel survient malgré tout, le déplacement coordonné échoue
        // sans écraser la destination existante.
        directoryURL.appendingPathComponent("\(baseName)-\(UUID().uuidString).json")
    }

    /// Reconnaît uniquement les fichiers réellement produits par Nexora.
    ///
    /// Cela empêche la rotation de supprimer un fichier utilisateur qui
    /// commencerait par `Nexora_Backup_` sans respecter le format horodaté.
    private static func isManagedBackupFileName(_ name: String) -> Bool {
        let pattern = #"^Nexora_Backup_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}-[A-Fa-f0-9-]+\.json$"#
        return name.range(of: pattern, options: .regularExpression) != nil
    }

    private static func fileTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: Date())
    }

    /// Lit les métadonnées iCloud réelles du fichier.
    ///
    /// `confirmed` n'est retourné que si le système déclare explicitement le
    /// fichier téléversé. Le succès de l'écriture locale ne suffit jamais.
    static func iCloudSyncState(for url: URL) -> ICloudSyncState {
        let values: URLResourceValues?
        do {
            values = try coordinatedRead(at: url) { coordinatedURL in
                try coordinatedURL.resourceValues(
                    forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey]
                )
            }
        } catch {
            values = nil
        }
        guard let values else {
            return .unknown
        }
        guard values.isUbiquitousItem == true else {
            return .unknown
        }
        return values.ubiquitousItemIsUploaded == true ? .confirmed : .pending
    }

    /// Sauvegarde externe déclenchée après une opération importante.
    @MainActor
    @discardableResult
    func performExternalBackup(context: ModelContext) throws -> ExternalBackupReport {
        try writeExternalBackup(context: context)
    }

    /// Sauvegarde automatique, appelée au lancement et après une séance.
    ///
    /// Si un dossier iCloud est configuré, la sauvegarde externe est tentée en
    /// priorité. Une copie locale non sécurisée reste écrite dans Documents pour
    /// l'export et le secours immédiat ; elle ne survit pas à une désinstallation.
    @MainActor
    @discardableResult
    func autoBackup(context: ModelContext) -> URL? {
        if isExternalBackupFolderConfigured {
            do {
                _ = try writeExternalBackup(context: context)
            } catch {
                print("BackupManager: sauvegarde externe automatique impossible — \(error)")
            }
        }

        do {
            let url = try writeBackup(context: context)
            UserDefaults.standard.set(Date(), forKey: "lastAutoBackupDate")
            return url
        } catch {
            print("BackupManager: copie locale automatique impossible — \(error)")
            return nil
        }
    }

    /// Sauvegarde externe déclenchée après une opération importante.
    @MainActor
    func backupAfterImportantOperation(context: ModelContext) {
        guard isExternalBackupFolderConfigured else { return }

        // Éviter les sauvegardes trop fréquentes (minimum 5 minutes).
        let lastDate = UserDefaults.standard.object(forKey: "lastExternalBackupDate") as? Date ?? .distantPast
        guard Date().timeIntervalSince(lastDate) > 300 else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try self.writeExternalBackup(context: context)
            } catch {
                print("BackupManager: sauvegarde externe différée impossible — \(error)")
            }
        }
    }

    /// Date de la dernière sauvegarde automatique réussie.
    nonisolated var lastAutoBackupDate: Date? {
        UserDefaults.standard.object(forKey: "lastAutoBackupDate") as? Date
    }

    /// Date de la dernière sauvegarde externe réussie.
    nonisolated var lastExternalBackupDate: Date? {
        UserDefaults.standard.object(forKey: "lastExternalBackupDate") as? Date
    }

    /// Dernière sauvegarde externe réussie (état persistant pour l'interface).
    nonisolated var lastExternalBackupStatus: ExternalBackupStatus? {
        guard let data = UserDefaults.standard.data(forKey: Self.lastExternalBackupStatusKey) else {
            return nil
        }
        return try? JSONDecoder().decode(ExternalBackupStatus.self, from: data)
    }

    /// Dernière tentative de sauvegarde externe échouée.
    nonisolated var lastExternalBackupFailure: ExternalBackupFailure? {
        guard let data = UserDefaults.standard.data(forKey: Self.lastExternalBackupFailureKey) else {
            return nil
        }
        return try? JSONDecoder().decode(ExternalBackupFailure.self, from: data)
    }

    /// Relit l'état réel de la dernière sauvegarde sans réécrire de fichier.
    ///
    /// Le fichier horodaté est réellement relu et vérifié. `Latest` est vérifié
    /// séparément. Les avertissements dynamiques sont recalculés pour ne pas
    /// conserver un ancien avertissement devenu faux.
    @MainActor
    func refreshExternalBackupSyncState() -> ExternalBackupStatus? {
        guard let status = lastExternalBackupStatus else { return nil }
        guard isExternalBackupFolderConfigured else { return status }

        do {
            let folder = try openExternalBackupFolder(performWriteProbe: false)
            defer { folder.stopAccessing() }

            var updated = status
            updated.warnings.removeAll { warning in
                warning == Self.missingBackupWarning
                    || warning == Self.backupMismatchWarning
                    || warning == Self.missingLatestWarning
                    || warning == Self.latestMismatchWarning
                    || warning.hasPrefix(Self.backupVerificationWarningPrefix)
                    || warning.hasPrefix(Self.latestVerificationWarningPrefix)
            }

            let fileURL = folder.targetURL.appendingPathComponent(status.fileName)
            let directoryEntries = try Self.coordinatedDirectoryEntries(at: folder.targetURL)
            if let fileEntry = Self.directoryEntry(named: status.fileName, in: directoryEntries),
               fileEntry.isRegularFile {
                do {
                    let decoded = try Self.verifyBackupFile(at: fileURL)
                    let sameChecksum = status.checksum != nil && decoded.checksum == status.checksum
                    if sameChecksum && decoded.objectCount == status.objectCount {
                        updated.verified = true
                        updated.verificationState = .verified
                        updated.lastVerifiedDate = Date()
                        updated.verificationError = nil
                    } else {
                        updated.verified = false
                        updated.verificationState = .failed
                        updated.verificationError = Self.backupMismatchWarning
                        updated.warnings.append(Self.backupMismatchWarning)
                    }
                } catch {
                    updated.verified = false
                    updated.verificationState = .failed
                    updated.verificationError = Self.localizedMessage(for: error)
                    updated.warnings.append(
                        "\(Self.backupVerificationWarningPrefix) : \(Self.localizedMessage(for: error))"
                    )
                }
                updated.syncState = Self.iCloudSyncState(for: fileURL)
            } else {
                updated.verified = false
                updated.verificationState = .failed
                updated.verificationError = Self.missingBackupWarning
                updated.syncState = .unknown
                updated.warnings.append(Self.missingBackupWarning)
            }

            if let latestName = updated.latestFileName {
                let latestURL = folder.targetURL.appendingPathComponent(latestName)
                if let latestEntry = Self.directoryEntry(named: latestName, in: directoryEntries),
                   latestEntry.isRegularFile {
                    do {
                        let latest = try Self.verifyBackupFile(at: latestURL)
                        if let expectedChecksum = status.checksum,
                           latest.checksum != expectedChecksum {
                            updated.latestFileName = nil
                            updated.warnings.append(Self.latestMismatchWarning)
                        }
                    } catch {
                        updated.latestFileName = nil
                        updated.warnings.append(
                            "\(Self.latestVerificationWarningPrefix) : \(Self.localizedMessage(for: error))"
                        )
                    }
                } else {
                    updated.latestFileName = nil
                    updated.warnings.append(Self.missingLatestWarning)
                }
            }

            Self.storeExternalBackupStatus(updated)
            return updated
        } catch {
            var unavailable = status
            unavailable.verified = false
            unavailable.verificationState = .unavailable
            unavailable.verificationError = Self.localizedMessage(for: error)
            unavailable.warnings.append(
                "Vérification actuelle impossible : \(Self.localizedMessage(for: error))"
            )
            Self.storeExternalBackupStatus(unavailable)
            return unavailable
        }
    }

    private static func storeSuccessfulStatus(_ report: ExternalBackupReport) {
        let status = ExternalBackupStatus(
            date: Date(),
            fileName: report.timestampedURL.lastPathComponent,
            latestFileName: report.latestURL?.lastPathComponent,
            objectCount: report.objectCount,
            checksum: report.checksum,
            verified: report.verified,
            syncState: report.syncState,
            warnings: report.warnings,
            verificationState: report.verified ? .verified : .failed,
            lastVerifiedDate: report.verified ? Date() : nil,
            verificationError: report.verified ? nil : "La sauvegarde n'a pas été vérifiée."
        )
        storeExternalBackupStatus(status)
        UserDefaults.standard.set(status.date, forKey: "lastExternalBackupDate")
        UserDefaults.standard.removeObject(forKey: lastExternalBackupFailureKey)
    }

    @discardableResult
    private static func storeExternalBackupStatus(_ status: ExternalBackupStatus) -> Bool {
        do {
            let data = try JSONEncoder().encode(status)
            UserDefaults.standard.set(data, forKey: lastExternalBackupStatusKey)
            UserDefaults.standard.removeObject(forKey: lastExternalBackupStatusPersistenceErrorKey)
            return true
        } catch {
            let message = "Persistance du statut de sauvegarde impossible : \(error.localizedDescription)"
            DebugLog.shared.append(message)
            UserDefaults.standard.set(message, forKey: lastExternalBackupStatusPersistenceErrorKey)
            return false
        }
    }

    private static func storeExternalBackupFailure(_ error: Error) {
        let failure = ExternalBackupFailure(date: Date(), message: localizedMessage(for: error))
        do {
            let data = try JSONEncoder().encode(failure)
            UserDefaults.standard.set(data, forKey: lastExternalBackupFailureKey)
        } catch {
            DebugLog.shared.append("Persistance de l'échec de sauvegarde impossible : \(error.localizedDescription)")
        }
    }

    nonisolated var lastExternalBackupStatusPersistenceError: String? {
        UserDefaults.standard.string(forKey: Self.lastExternalBackupStatusPersistenceErrorKey)
    }

    private static func localizedMessage(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }

    // MARK: - Import

    /// Décode un fichier de sauvegarde sans toucher aux données existantes.
    nonisolated func decodeBackup(from data: Data) throws -> NexoraBackup {
        try Self.decodeBackup(from: data, allowEmpty: false)
    }

    /// Décode et vérifie un fichier. `allowEmpty` est réservé à la vérification
    /// des fichiers que Nexora vient d'écrire (une base vide est un état valide).
    nonisolated static func decodeBackup(from data: Data, allowEmpty: Bool) throws -> NexoraBackup {
        let backup: NexoraBackup
        do {
            backup = try Self.decoder.decode(NexoraBackup.self, from: data)
        } catch {
            throw BackupError.invalidJSON(error.localizedDescription)
        }

        if backup.version == NexoraBackup.currentVersion {
            try validateCurrentJSONShape(data)
        }

        // La validation est effectuée avant tout appel de restauration. Pour
        // les formats antérieurs, elle reconstruit explicitement les champs
        // ajoutés depuis la version source ; pour le format courant, elle exige le checksum
        // et l'ensemble des invariants métier.
        _ = try validateAndMigrateBackup(backup, allowEmpty: allowEmpty)
        // Conserver la version source pour les appelants qui inspectent le
        // document décodé ; la restauration utilise ensuite le graphe migré.
        return backup
    }

    /// Les `decodeIfPresent` des entités servent uniquement à lire les
    /// versions historiques. Pour le format courant, vérifier la présence des champs
    /// obligatoires avant le décodage empêche qu'une valeur par défaut soit
    /// confondue avec une donnée réellement exportée.
    private nonisolated static func validateCurrentJSONShape(_ data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BackupError.invalidJSON("racine JSON invalide")
        }

        func require(_ object: [String: Any], _ keys: [String], _ path: String) throws {
            for key in keys {
                guard let value = object[key], !(value is NSNull) else {
                    throw BackupError.missingRequiredField(path + "." + key)
                }
            }
        }

        func array(_ key: String, _ path: String) throws -> [[String: Any]] {
            guard let raw = root[key] else { return [] }
            guard let values = raw as? [[String: Any]] else {
                throw BackupError.invalidJSON(path + " doit être un tableau")
            }
            return values
        }

        try require(root, ["version", "exportDate", "appVersion", "appBuild"], "backup")

        for (index, program) in try array("programs", "programs").enumerated() {
            let path = "programs[\(index)]"
            try require(program, ["id", "name", "createdAt", "workouts"], path)
            guard let workouts = program["workouts"] as? [[String: Any]] else {
                throw BackupError.invalidJSON(path + ".workouts doit être un tableau")
            }
            for (workoutIndex, workout) in workouts.enumerated() {
                let workoutPath = path + ".workouts[\(workoutIndex)]"
                try require(workout, ["id", "name", "displayOrder", "exercises"], workoutPath)
                guard let exercises = workout["exercises"] as? [[String: Any]] else {
                    throw BackupError.invalidJSON(workoutPath + ".exercises doit être un tableau")
                }
                for (exerciseIndex, exercise) in exercises.enumerated() {
                    try require(exercise, ["id", "name", "targetSets", "targetReps", "displayOrder"],
                                workoutPath + ".exercises[\(exerciseIndex)]")
                }
            }
        }

        for (index, workout) in try array("workouts", "workouts").enumerated() {
            let path = "workouts[\(index)]"
            try require(workout, ["id", "date", "startedAt", "programName", "workoutName", "exercises"], path)
            guard let exercises = workout["exercises"] as? [[String: Any]] else {
                throw BackupError.invalidJSON(path + ".exercises doit être un tableau")
            }
            for (exerciseIndex, exercise) in exercises.enumerated() {
                let exercisePath = path + ".exercises[\(exerciseIndex)]"
                try require(exercise, ["id", "exerciseName", "displayOrder", "sets"], exercisePath)
                guard let sets = exercise["sets"] as? [[String: Any]] else {
                    throw BackupError.invalidJSON(exercisePath + ".sets doit être un tableau")
                }
                for (setIndex, set) in sets.enumerated() {
                    try require(set, ["id", "weight", "reps", "setNumber"],
                                exercisePath + ".sets[\(setIndex)]")
                }
            }
        }

        let requiredByCollection: [(String, [String])] = [
            ("movies", ["id", "title", "description", "status", "dateAdded", "isFavorite"]),
            ("series", ["id", "title", "description", "status", "dateAdded", "currentSeason", "currentEpisode", "isFavorite"]),
            ("animes", ["id", "title", "description", "status", "dateAdded", "currentSeason", "currentEpisode", "isFavorite", "isMovie"]),
            ("games", ["id", "title", "description", "platform", "status", "dateAdded", "isFavorite"]),
            ("projects", ["id", "name", "description", "status", "priority", "dateCreated", "dateModified", "notes", "isFavorite"]),
            ("learnings", ["id", "name", "description", "status", "dateLastUpdated", "goal", "notes", "resources", "isFavorite"]),
            ("favorites", ["id", "recipeID", "dateAdded"])
        ]
        for (collection, keys) in requiredByCollection {
            for (index, object) in try array(collection, collection).enumerated() {
                try require(object, keys, "\(collection)[\(index)]")
            }
        }
    }

    /// Lit et vérifie un fichier de sauvegarde.
    nonisolated static func verifyBackupFile(at url: URL, allowEmpty: Bool = true) throws -> NexoraBackup {
        let data: Data
        do {
            data = try coordinatedRead(at: url) { coordinatedURL in
                try Data(contentsOf: coordinatedURL)
            }
        } catch {
            throw BackupError.unreadableFile
        }
        return try decodeBackup(from: data, allowEmpty: allowEmpty)
    }

    /// Crée un instantané pré-restauration accessible à l'utilisateur.
    /// Retourne l'URL du fichier créé.
    @MainActor
    func createPreRestoreSnapshot(context: ModelContext) throws -> URL {
        try createPreRestoreSnapshot(
            context: context,
            at: Self.documentsURL(fileName: Self.preRestoreSnapshotFileName)
        )
    }

    @MainActor
    private func createPreRestoreSnapshot(context: ModelContext, at url: URL) throws -> URL {
        let fallback = try makeBackup(context: context)
        let identitySnapshot = try BackupIdentityRegistry.shared.snapshot(context: context)
        try BackupIdentityRegistry.shared.validateSnapshotEntries(identitySnapshot)
        let recoverySnapshot = try BackupRecoverySnapshot(
            backup: fallback,
            identityRecords: identitySnapshot
        )
        let data = try Self.encoder.encode(recoverySnapshot)
        try data.write(to: url, options: .atomic)
        _ = try Self.decodeRecoverySnapshot(from: Data(contentsOf: url))
        return url
    }

    private static func decodeRecoverySnapshot(from data: Data) throws -> BackupRecoverySnapshot {
        let snapshot: BackupRecoverySnapshot
        do {
            snapshot = try decoder.decode(BackupRecoverySnapshot.self, from: data)
        } catch {
            throw BackupError.invalidJSON("snapshot interne illisible (\(error.localizedDescription))")
        }
        return try snapshot.verified()
    }

    private static func decodeRecoveryJournal(from data: Data) throws -> BackupRecoveryJournal {
        let journal: BackupRecoveryJournal
        do {
            journal = try decoder.decode(BackupRecoveryJournal.self, from: data)
        } catch {
            throw BackupError.invalidJSON("journal de récupération illisible (\(error.localizedDescription))")
        }
        return try journal.verified()
    }

    @MainActor
    private func applyRecoverySnapshot(
        _ snapshot: BackupRecoverySnapshot,
        context: ModelContext
    ) throws {
        let verified = try snapshot.verified()
        _ = try Self.validateAndMigrateBackup(verified.backup, allowEmpty: true)
        try BackupIdentityRegistry.shared.validateSnapshotEntries(verified.identityRecords)
        guard !context.hasChanges else {
            throw BackupError.saveFailed(
                "le contexte SwiftData contient déjà des mutations non sauvegardées"
            )
        }

        // SwiftData and the sidecar remain separate persistence systems. Replace
        // the sidecar once inside the SwiftData transaction; the prepared
        // recovery journal, not cross-store atomicity, coordinates crash repair.
        try context.transaction {
            try deleteAllData(context: context, persist: false)
            try insert(
                verified.backup,
                sourceVersion: verified.backup.version,
                provenance: verified.restoreProvenance,
                into: context
            )
            try BackupIdentityRegistry.shared.replaceAllRecords(
                with: verified.identityRecords,
                in: context
            )

            let report = try BackupIdentityRegistry.shared.validate(context: context)
            guard report.isValid else {
                throw BackupIdentityRegistryError.inconsistent(report.issues.count)
            }
            try replaceActiveDurations(from: verified.backup)
        }
        try applySettings(verified.backup.settings)
    }

    /// Remplace les données par le contenu de la sauvegarde.
    ///
    /// Séquence : journal préparé → remplacement SwiftData et sidecar →
    /// journal validé → nettoyage. Les stockages ne sont pas atomiques ensemble;
    /// le journal conserve l'ancien état jusqu'à confirmation du nouvel état.
    @MainActor
    @discardableResult
    func restore(from backup: NexoraBackup, context: ModelContext) throws -> RestoreReport {
        try restore(from: backup, context: context, afterApplying: nil)
    }

    /// Internal failure seam for deterministic recovery tests. Production
    /// callers use the overload above, which never injects a failure.
    @MainActor
    @discardableResult
    func restore(
        from backup: NexoraBackup,
        context: ModelContext,
        afterApplying: (() throws -> Void)?,
        fallbackURLOverride: URL? = nil,
        preRestoreSnapshotURLOverride: URL? = nil,
        afterJournalPrepared: (() throws -> Void)? = nil,
        afterSidecarWriteBeforeSwiftDataCommit: (() throws -> Void)? = nil,
        beforeJournalRemoval: (() throws -> Void)? = nil
    ) throws -> RestoreReport {
        // Refuser un graphe invalide avant de créer le snapshot, de supprimer
        // des objets SwiftData ou d'écrire un réglage utilisateur.
        let validated = try Self.validateAndMigrateBackup(backup, allowEmpty: false)
        let backup = validated.backup

        guard !context.hasChanges else {
            throw BackupError.saveFailed(
                "le contexte SwiftData contient déjà des mutations non sauvegardées"
            )
        }

        // 1. Créer instantané pré-restauration accessible à l'utilisateur.
        do {
            if let preRestoreSnapshotURLOverride {
                _ = try createPreRestoreSnapshot(context: context, at: preRestoreSnapshotURLOverride)
            } else {
                _ = try createPreRestoreSnapshot(context: context)
            }
        } catch {
            throw BackupError.preRestoreSnapshotFailed
        }

        // 2. Snapshot en mémoire pour un rollback rapide.
        let fallback: NexoraBackup
        do {
            fallback = try makeBackup(context: context)
        } catch {
            throw BackupError.saveFailed("instantané de sécurité impossible (\(error.localizedDescription))")
        }
        let identitySnapshot = try BackupIdentityRegistry.shared.snapshot(context: context)
        try BackupIdentityRegistry.shared.validateSnapshotEntries(identitySnapshot)
        let fallbackSnapshot = try BackupRecoverySnapshot(
            backup: fallback,
            identityRecords: identitySnapshot
        )

        // 3. Snapshot sur disque : résiste à un crash de l'application.
        let fallbackURL = try fallbackURLOverride
            ?? Self.documentsURL(fileName: Self.restoreFallbackFileName)
        do {
            let journal = try BackupRecoveryJournal(
                snapshot: fallbackSnapshot,
                phase: .prepared
            )
            let fallbackData = try Self.encoder.encode(journal)
            try fallbackData.write(to: fallbackURL, options: .atomic)
            _ = try Self.decodeRecoveryJournal(from: Data(contentsOf: fallbackURL))
        } catch {
            throw BackupError.saveFailed("snapshot de sécurité sur disque impossible (\(error.localizedDescription))")
        }
        try afterJournalPrepared?()

        // 4. Opération de restauration.
        var rollbackCause: Error?
        do {
            try context.transaction {
                try deleteAllData(context: context, persist: false)
                try insert(
                    backup,
                    sourceVersion: validated.sourceVersion,
                    provenance: validated.restoreProvenance,
                    into: context
                )
                let report = try BackupIdentityRegistry.shared.validate(context: context)
                guard report.isValid else {
                    throw BackupIdentityRegistryError.inconsistent(report.issues.count)
                }
                try replaceActiveDurations(from: backup)
                try afterSidecarWriteBeforeSwiftDataCommit?()
            }
            try applySettings(backup.settings)
            // Inject only after SwiftData and the sidecar have both persisted.
            try afterApplying?()
        } catch {
            if error is BackupRestoreInterruptionForTesting {
                throw error
            }
            // Discard any unsaved inserts/deletes left by a failed transaction
            // before rebuilding the old graph from its verified snapshot.
            context.rollback()

            // 5. Tentative de rollback depuis le snapshot en mémoire.
            let restoreError = error
            rollbackCause = restoreError
            do {
                try applyRecoverySnapshot(fallbackSnapshot, context: context)
                print("BackupManager: données précédentes restaurées depuis l'instantané en mémoire.")
            } catch {
                print("BackupManager: rollback mémoire échoué — \(error)")

                // 6. Dernier recours : snapshot sur disque.
                if FileManager.default.fileExists(atPath: fallbackURL.path) {
                    do {
                        let diskData = try Data(contentsOf: fallbackURL)
                        let diskJournal = try Self.decodeRecoveryJournal(from: diskData)
                        try applyRecoverySnapshot(diskJournal.snapshot, context: context)
                        print("BackupManager: données restaurées depuis le fallback sur disque.")
                    } catch {
                        print("BackupManager: fallback disque également échoué — \(error)")
                        throw BackupError.saveFailed(
                            "la restauration a échoué et les données ne peuvent pas être récupérées (\(restoreError.localizedDescription))"
                        )
                    }
                } else {
                    throw BackupError.saveFailed(
                        "la restauration a échoué et les données ne peuvent pas être récupérées (\(restoreError.localizedDescription))"
                    )
                }
            }
        }

        // 7. Nettoyage du fichier de secours (crash recovery).
        do {
            let committedJournal = try BackupRecoveryJournal(
                snapshot: fallbackSnapshot,
                phase: .committed
            )
            let committedData = try Self.encoder.encode(committedJournal)
            try committedData.write(to: fallbackURL, options: .atomic)
            _ = try Self.decodeRecoveryJournal(from: Data(contentsOf: fallbackURL))
        } catch {
            // SwiftData and the sidecar already hold the requested state. Do
            // not roll them back while a committed journal might be durable:
            // a prepared journal safely restores the old state on next launch,
            // while a committed one preserves the target state. Keep either
            // valid journal phase and report that recovery is still required.
            throw BackupError.saveFailed(
                "journal de récupération non confirmé ; le journal est conservé pour reprise (\(error.localizedDescription))"
            )
        }
        try beforeJournalRemoval?()
        try? FileManager.default.removeItem(at: fallbackURL)

        // A recovered interruption is still a failed restore; never report
        // the requested replacement as if it had been installed.
        if let rollbackCause {
            throw BackupError.saveFailed(
                "la restauration a échoué ; les données précédentes ont été récupérées (\(rollbackCause.localizedDescription))"
            )
        }

        return RestoreReport(
            programs: backup.programs.count,
            workouts: backup.workouts.count,
            logBookEntries: backup.movies.count + backup.series.count + backup.animes.count
                + backup.games.count + backup.projects.count + backup.learnings.count,
            favorites: backup.favorites.count,
            sourceVersion: validated.sourceVersion
        )
    }

    /// Point d'entrée pratique : restaure depuis un fichier choisi par l'utilisateur.
    @MainActor
    @discardableResult
    func restore(from url: URL, context: ModelContext) throws -> RestoreReport {
        let needsScope = url.startAccessingSecurityScopedResource()
        defer {
            if needsScope { url.stopAccessingSecurityScopedResource() }
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw BackupError.unreadableFile
        }

        let backup = try decodeBackup(from: data)
        let report = try restore(from: backup, context: context)
        autoBackup(context: context)
        return report
    }

enum BackupRecoveryResult: Equatable {
    case absent
    case recovered
}

/// Deterministic interruption points used by recovery integration tests.
enum BackupRestoreInterruptionForTesting: Error {
    case afterPreparedJournal
    case afterSidecarWriteBeforeSwiftDataCommit
    case afterAppliedState
    case beforeJournalRemoval
}

    /// Tente de récupérer les données après un crash pendant une restauration.
    ///
    /// À appeler au lancement de l'application, avant `autoBackup`.
    /// Si un fichier de fallback orphelin est présent (créé par une restauration
    /// interrompue), tente de restaurer les données depuis ce fichier. Le
    /// fichier est conservé en cas d'échec afin de permettre une nouvelle
    /// tentative après correction du problème.
    @MainActor
    @discardableResult
    func recoverFromFallback(context: ModelContext) throws -> BackupRecoveryResult {
        let fallbackURL = try Self.documentsURL(fileName: Self.restoreFallbackFileName)
        return try recoverFromFallback(context: context, journalURL: fallbackURL)
    }

    @MainActor
    @discardableResult
    func recoverFromFallback(
        context: ModelContext,
        journalURL: URL,
        afterApplying: (() throws -> Void)? = nil
    ) throws -> BackupRecoveryResult {
        let fallbackURL = journalURL
        guard FileManager.default.fileExists(atPath: fallbackURL.path) else {
            return .absent
        }

        let data = try Data(contentsOf: fallbackURL)
        let journal: BackupRecoveryJournal
        do {
            journal = try Self.decodeRecoveryJournal(from: data)
        } catch let journalError {
            do {
                let snapshot = try Self.decodeRecoverySnapshot(from: data)
                try applyRecoverySnapshot(snapshot, context: context)
            } catch {
                do {
                    let backup = try decodeBackup(from: data)
                    let preRestoreURL = fallbackURL
                        .deletingLastPathComponent()
                        .appendingPathComponent(Self.preRestoreSnapshotFileName)
                    try restore(
                        from: backup,
                        context: context,
                        afterApplying: nil,
                        fallbackURLOverride: fallbackURL,
                        preRestoreSnapshotURLOverride: preRestoreURL
                    )
                    return .recovered
                } catch {
                    throw BackupError.verificationFailed(
                        "journal présent mais illisible ou incompatible (journal: \(journalError.localizedDescription); contenu: \(error.localizedDescription))"
                    )
                }
            }
            try FileManager.default.removeItem(at: fallbackURL)
            return .recovered
        }

        switch journal.phase {
        case .prepared:
            try applyRecoverySnapshot(journal.snapshot, context: context)
            try afterApplying?()
        case .committed:
            break
        }
        try FileManager.default.removeItem(at: fallbackURL)
        return .recovered
    }

    /// Vérifie si un instantané pré-restauration existe.
    @MainActor
    func hasPreRestoreSnapshot() -> Bool {
        guard let url = try? Self.documentsURL(fileName: Self.preRestoreSnapshotFileName) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Restaure depuis l'instantané pré-restauration (recovery manuel utilisateur).
    @MainActor
    @discardableResult
    func restoreFromPreRestoreSnapshot(context: ModelContext) throws -> RestoreReport {
        guard let url = try? Self.documentsURL(fileName: Self.preRestoreSnapshotFileName),
              FileManager.default.fileExists(atPath: url.path) else {
            throw BackupError.unreadableFile
        }

        let data = try Data(contentsOf: url)
        do {
            let snapshot = try Self.decodeRecoverySnapshot(from: data)
            try applyRecoverySnapshot(snapshot, context: context)
            return RestoreReport(
                programs: snapshot.backup.programs.count,
                workouts: snapshot.backup.workouts.count,
                logBookEntries: snapshot.backup.movies.count + snapshot.backup.series.count
                    + snapshot.backup.animes.count + snapshot.backup.games.count
                    + snapshot.backup.projects.count + snapshot.backup.learnings.count,
                favorites: snapshot.backup.favorites.count,
                sourceVersion: snapshot.backup.version
            )
        } catch let error as BackupError {
            guard case .invalidJSON = error else { throw error }
            // Compatibilité avec les snapshots pré-restauration créés avant
            // l'introduction du format interne de sécurité.
            let backup = try decodeBackup(from: data)
            return try restore(from: backup, context: context)
        }
    }

    // MARK: - Suppression

    /// Supprime toutes les données de tous les modules.
    @MainActor
    func deleteAllData(context: ModelContext, persist: Bool = true) throws {
        // SwiftData's model-level delete is a batch operation and bypasses
        // relationship-aware object deletion. Delete leaf objects first so
        // required inverse relationships are never nullified by a batch.
        for value in try context.fetch(FetchDescriptor<CompletedSet>()) {
            context.delete(value)
        }
        for value in try context.fetch(FetchDescriptor<CompletedExercise>()) {
            context.delete(value)
        }
        for value in try context.fetch(FetchDescriptor<CompletedWorkout>()) {
            context.delete(value)
        }

        // Template ownership is Program → WorkoutTemplate → ExerciseTemplate.
        // CompletedExercise references names only; deleting it never touches
        // independent ExerciseTemplate objects.
        for value in try context.fetch(FetchDescriptor<ExerciseTemplate>()) {
            context.delete(value)
        }
        for value in try context.fetch(FetchDescriptor<WorkoutTemplate>()) {
            context.delete(value)
        }
        for value in try context.fetch(FetchDescriptor<Program>()) {
            context.delete(value)
        }

        for value in try context.fetch(FetchDescriptor<MovieEntry>()) { context.delete(value) }
        for value in try context.fetch(FetchDescriptor<SeriesEntry>()) { context.delete(value) }
        for value in try context.fetch(FetchDescriptor<AnimeEntry>()) { context.delete(value) }
        for value in try context.fetch(FetchDescriptor<GameEntry>()) { context.delete(value) }
        for value in try context.fetch(FetchDescriptor<ProjectEntry>()) { context.delete(value) }
        for value in try context.fetch(FetchDescriptor<LearningEntry>()) { context.delete(value) }
        for value in try context.fetch(FetchDescriptor<FavoriteRecipe>()) { context.delete(value) }
        try BackupIdentityRegistry.shared.deleteAllRecordsIfAvailable(in: context)
        if persist {
            try context.save()
        }
    }

    nonisolated static func documentsURL(fileName: String) throws -> URL {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            throw BackupError.unreadableFile
        }
        return docs.appendingPathComponent(fileName)
    }

    // MARK: - Helpers pour la sérialisation

    private static func backupProgram(from program: Program) -> BackupProgram {
        BackupProgram(
            id: program.id,
            name: program.name,
            createdAt: program.createdAt,
            workouts: program.workouts.map { BackupWorkoutTemplate(
                id: $0.id,
                name: $0.name,
                displayOrder: $0.displayOrder,
                exercises: $0.exercises.map { BackupExerciseTemplate(
                    id: $0.id,
                    name: $0.name,
                    targetSets: $0.targetSets,
                    targetReps: $0.targetReps,
                    displayOrder: $0.displayOrder
                )}
            )}
        )
    }

    private static func backupWorkout(
        from workout: CompletedWorkout,
        activeDuration: TimeInterval?
    ) -> BackupWorkout {
        BackupWorkout(
            id: workout.id,
            date: workout.date,
            startedAt: workout.startedAt,
            finishedAt: workout.finishedAt,
            programName: workout.programName,
            workoutName: workout.workoutName,
            exercises: workout.exercises.sorted(by: { $0.displayOrder < $1.displayOrder }).map {
                BackupExercise(
                    id: $0.id,
                    exerciseName: $0.exerciseName,
                    displayOrder: $0.displayOrder,
                    sets: $0.sets.sorted(by: { $0.setNumber < $1.setNumber }).map {
                        BackupSet(id: $0.id, weight: $0.weight, reps: $0.reps, setNumber: $0.setNumber)
                    }
                )
            },
            activeDurationSeconds: activeDuration
        )
    }

    private static func backupMovie(from movie: MovieEntry) -> BackupMovie {
        BackupMovie(
            id: movie.id,
            title: movie.title,
            description: movie.movieDescription,
            status: movie.status.rawValue,
            dateAdded: movie.dateAdded,
            dateWatched: movie.dateWatched,
            personalRating: movie.personalRating,
            personalComment: movie.personalComment,
            isFavorite: movie.isFavorite,
            externalID: movie.externalID,
            posterURL: movie.posterURL,
            releaseYear: movie.releaseYear
        )
    }

    private static func backupSerie(from series: SeriesEntry) -> BackupSerie {
        BackupSerie(
            id: series.id,
            title: series.title,
            description: series.seriesDescription,
            status: series.status.rawValue,
            dateAdded: series.dateAdded,
            dateCompleted: series.dateCompleted,
            currentSeason: series.currentSeason,
            currentEpisode: series.currentEpisode,
            totalSeasons: series.totalSeasons,
            totalEpisodes: series.totalEpisodes,
            personalRating: series.personalRating,
            personalComment: series.personalComment,
            isFavorite: series.isFavorite,
            externalID: series.externalID,
            posterURL: series.posterURL,
            firstAirYear: series.firstAirYear
        )
    }

    private static func backupAnime(from anime: AnimeEntry) -> BackupAnime {
        BackupAnime(
            id: anime.id,
            title: anime.title,
            description: anime.animeDescription,
            status: anime.status.rawValue,
            dateAdded: anime.dateAdded,
            dateCompleted: anime.dateCompleted,
            currentSeason: anime.currentSeason,
            currentEpisode: anime.currentEpisode,
            totalSeasons: anime.totalSeasons,
            totalEpisodes: anime.totalEpisodes,
            personalRating: anime.personalRating,
            personalComment: anime.personalComment,
            isFavorite: anime.isFavorite,
            externalID: anime.externalID,
            posterURL: anime.posterURL,
            firstAirYear: anime.firstAirYear,
            isMovie: anime.isMovie
        )
    }

    private static func backupGame(from game: GameEntry) -> BackupGame {
        BackupGame(
            id: game.id,
            title: game.title,
            description: game.gameDescription,
            platform: game.platform,
            status: game.status.rawValue,
            dateAdded: game.dateAdded,
            dateCompleted: game.dateCompleted,
            personalRating: game.personalRating,
            personalComment: game.personalComment,
            isFavorite: game.isFavorite,
            externalID: game.externalID,
            coverURL: game.coverURL,
            releaseYear: game.releaseYear,
            playtimeHours: game.playtimeHours
        )
    }

    private static func backupProjectEntry(from project: ProjectEntry) -> BackupProject {
        BackupProject(
            id: project.id,
            name: project.name,
            description: project.projectDescription,
            status: project.status.rawValue,
            priority: project.priority.rawValue,
            dateCreated: project.dateCreated,
            dateModified: project.dateModified,
            dateCompleted: project.dateCompleted,
            goal: project.goal,
            nextStep: project.nextStep,
            notes: project.notes,
            isFavorite: project.isFavorite
        )
    }

    private static func backupLearningEntry(from learning: LearningEntry) -> BackupLearning {
        BackupLearning(
            id: learning.id,
            name: learning.name,
            description: learning.learningDescription,
            status: learning.status.rawValue,
            dateStarted: learning.dateStarted,
            dateCompleted: learning.dateCompleted,
            dateLastUpdated: learning.dateLastUpdated,
            goal: learning.goal,
            notes: learning.notes,
            resources: learning.resources,
            isFavorite: learning.isFavorite
        )
    }

    private static func backupWorkoutTemplate(from template: WorkoutTemplate) -> BackupWorkoutTemplate {
        BackupWorkoutTemplate(
            id: template.id,
            name: template.name,
            displayOrder: template.displayOrder,
            exercises: template.exercises.map { BackupExerciseTemplate(
                id: $0.id,
                name: $0.name,
                targetSets: $0.targetSets,
                targetReps: $0.targetReps,
                displayOrder: $0.displayOrder
            )}
        )
    }

    private static func backupExercise(from template: ExerciseTemplate) -> BackupExerciseTemplate {
        BackupExerciseTemplate(
            id: template.id,
            name: template.name,
            targetSets: template.targetSets,
            targetReps: template.targetReps,
            displayOrder: template.displayOrder
        )
    }
}
