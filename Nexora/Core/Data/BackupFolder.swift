import Foundation

// MARK: - États de sauvegarde externe

/// État de synchronisation iCloud d'un fichier de sauvegarde.
///
/// Cet état provient uniquement des métadonnées système. Il n'est jamais
/// déduit du simple succès d'une écriture locale.
enum ICloudSyncState: String, Codable, Equatable {
    /// Le système confirme que le fichier a été téléversé.
    case confirmed
    /// Le fichier est dans iCloud Drive mais le téléversement n'est pas confirmé.
    case pending
    /// Les métadonnées iCloud ne permettent pas de conclure.
    case unknown
    /// Le fichier ne se trouve pas dans un dossier iCloud.
    case notApplicable
}

/// État de la dernière vérification effectivement exécutée.
enum ExternalBackupVerificationState: String, Codable, Equatable {
    case verified
    case unavailable
    case failed
}

/// Entrée du manifeste local des fichiers externes créés par Nexora.
struct ManagedBackupManifestEntry: Codable, Equatable {
    let directoryPath: String
    let fileName: String
    let checksum: String
    let version: Int
    let createdAt: Date
    let fileSize: Int
}

/// Manifeste local. Il ne donne jamais une autorisation de suppression sans
/// relecture et validation du fichier correspondant.
struct ManagedBackupManifest: Codable, Equatable {
    static let currentVersion = 1

    let version: Int
    var entries: [ManagedBackupManifestEntry]

    init(
        version: Int = ManagedBackupManifest.currentVersion,
        entries: [ManagedBackupManifestEntry] = []
    ) {
        self.version = version
        self.entries = entries
    }
}

/// Résultat d'une vérification du dossier de sauvegarde sélectionné.
struct BackupFolderStatus: Equatable {
    var isConfigured: Bool
    var isAccessible: Bool
    var isICloudDrive: Bool
    var displayName: String?
    var targetDisplayName: String?
    var errorMessage: String?

    init(
        isConfigured: Bool = false,
        isAccessible: Bool = false,
        isICloudDrive: Bool = false,
        displayName: String? = nil,
        targetDisplayName: String? = nil,
        errorMessage: String? = nil
    ) {
        self.isConfigured = isConfigured
        self.isAccessible = isAccessible
        self.isICloudDrive = isICloudDrive
        self.displayName = displayName
        self.targetDisplayName = targetDisplayName
        self.errorMessage = errorMessage
    }

    static let notConfigured = BackupFolderStatus()
}

/// Résultat d'une sauvegarde externe écrite et vérifiée.
struct ExternalBackupReport: Equatable {
    /// Fichier horodaté conservé par la rotation.
    let timestampedURL: URL
    /// Fichier `Nexora_Backup_Latest.json`, si sa publication a réussi.
    let latestURL: URL?
    let objectCount: Int
    /// Checksum SHA256 du contenu publié, conservé pour les vérifications ultérieures.
    let checksum: String
    /// Toujours `true` : un rapport n'est créé qu'après relecture et vérification.
    let verified: Bool
    let syncState: ICloudSyncState
    /// Avertissements non bloquants (ex. échec de mise à jour de `Latest`).
    let warnings: [String]
}

/// Dernière sauvegarde externe réussie, persistée pour l'interface.
struct ExternalBackupStatus: Codable, Equatable {
    var date: Date
    var fileName: String
    var latestFileName: String?
    var objectCount: Int
    /// Absent des états enregistrés par une version antérieure de C1.
    var checksum: String?
    var verified: Bool
    var syncState: ICloudSyncState
    var warnings: [String]
    /// Optional pour préserver les états persistés par une version antérieure.
    var verificationState: ExternalBackupVerificationState?
    var lastVerifiedDate: Date?
    var verificationError: String?
}

/// Dernière tentative de sauvegarde externe échouée.
struct ExternalBackupFailure: Codable, Equatable {
    var date: Date
    var message: String
}

/// Dossier externe dont l'accès security-scoped est ouvert.
///
/// L'appelant doit toujours appeler `stopAccessing()` après le dernier accès.
struct ScopedBackupFolder {
    let selectedURL: URL
    let targetURL: URL
    private let didStartAccessing: Bool

    init(selectedURL: URL, targetURL: URL, didStartAccessing: Bool) {
        self.selectedURL = selectedURL
        self.targetURL = targetURL
        self.didStartAccessing = didStartAccessing
    }

    func stopAccessing() {
        guard didStartAccessing else { return }
        selectedURL.stopAccessingSecurityScopedResource()
    }
}
