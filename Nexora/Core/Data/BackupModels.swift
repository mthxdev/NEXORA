import Foundation
import CryptoKit

// MARK: - Format de sauvegarde Nexora (version 5)

/// Sauvegarde complète des données Nexora.
///
/// Les champs historiques sont décodés de façon tolérante (`decodeIfPresent`)
/// puis la validation C2 exige le schéma courant avant toute restauration.
struct NexoraBackup: Codable {
    /// Version du format. Incrémentée uniquement lors d'un changement
    /// incompatible ; l'ajout d'un champ optionnel ne change pas la version.
    // C2 ajoute les identifiants des exercices/séries et rend la validation
    // stricte ; v1 à v4 restent lisibles par la migration dédiée.
    static let currentVersion = 5

    let version: Int
    let exportDate: Date
    let appVersion: String
    let appBuild: String

    /// SHA256 du contenu JSON (sans ce champ) pour vérification d'intégrité.
    var checksum: String?

    var programs: [BackupProgram] = []
    var workouts: [BackupWorkout] = []
    var movies: [BackupMovie] = []
    var series: [BackupSerie] = []
    var animes: [BackupAnime] = []
    var games: [BackupGame] = []
    var projects: [BackupProject] = []
    var learnings: [BackupLearning] = []
    var favorites: [BackupFavorite] = []
    var settings: BackupSettings?

    enum CodingKeys: String, CodingKey {
        case version, exportDate, appVersion, appBuild
        case programs, workouts, movies, series, animes, games
        case projects, learnings, favorites, settings
        case checksum
    }

    init(
        version: Int = NexoraBackup.currentVersion,
        exportDate: Date = Date(),
        appVersion: String,
        appBuild: String,
        programs: [BackupProgram] = [],
        workouts: [BackupWorkout] = [],
        movies: [BackupMovie] = [],
        series: [BackupSerie] = [],
        animes: [BackupAnime] = [],
        games: [BackupGame] = [],
        projects: [BackupProject] = [],
        learnings: [BackupLearning] = [],
        favorites: [BackupFavorite] = [],
        settings: BackupSettings? = nil
    ) {
        self.version = version
        self.exportDate = exportDate
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.programs = programs
        self.workouts = workouts
        self.movies = movies
        self.series = series
        self.animes = animes
        self.games = games
        self.projects = projects
        self.learnings = learnings
        self.favorites = favorites
        self.settings = settings
        self.checksum = Self.computeChecksum(for: self)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        // La date d'export est nécessaire à la migration déterministe des
        // anciens fichiers : une date générée à la volée produirait des UUID
        // différents à chaque import.
        exportDate = try container.decode(Date.self, forKey: .exportDate)
        appVersion = try container.decodeIfPresent(String.self, forKey: .appVersion) ?? "inconnue"
        appBuild = try container.decodeIfPresent(String.self, forKey: .appBuild) ?? "0"
        programs = try container.decodeIfPresent([BackupProgram].self, forKey: .programs) ?? []
        workouts = try container.decodeIfPresent([BackupWorkout].self, forKey: .workouts) ?? []
        movies = try container.decodeIfPresent([BackupMovie].self, forKey: .movies) ?? []
        series = try container.decodeIfPresent([BackupSerie].self, forKey: .series) ?? []
        animes = try container.decodeIfPresent([BackupAnime].self, forKey: .animes) ?? []
        games = try container.decodeIfPresent([BackupGame].self, forKey: .games) ?? []
        projects = try container.decodeIfPresent([BackupProject].self, forKey: .projects) ?? []
        learnings = try container.decodeIfPresent([BackupLearning].self, forKey: .learnings) ?? []
        favorites = try container.decodeIfPresent([BackupFavorite].self, forKey: .favorites) ?? []
        settings = try container.decodeIfPresent(BackupSettings.self, forKey: .settings)
        checksum = try container.decodeIfPresent(String.self, forKey: .checksum)
    }

    /// Calcule le SHA256 de la sauvegarde (sans le champ checksum).
    ///
    /// Retourne `nil` si les données ne peuvent pas être encodées (par exemple
    /// une valeur `Double` non finie). L'appelant doit alors refuser d'écrire
    /// la sauvegarde plutôt que de planter ou de produire un fichier non vérifiable.
    private static func computeChecksum(for backup: NexoraBackup) -> String? {
        // Encode the backup to JSON (without checksum) using JSONEncoder,
        // then compute SHA256 on the resulting data.
        // This avoids JSONSerialization issues with Swift structs.
        var copy = backup
        copy.checksum = nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(copy) else { return nil }
        let hash = SHA256.hash(data: data)
        return hash.compactMap { String(format: "%02x", $0) }.joined()
    }

    /// Vérifie l'intégrité de la sauvegarde.
    ///
    /// Un checksum absent n'est jamais considéré comme valide.
    func verifyChecksum() -> Bool {
        guard let expectedChecksum = checksum,
              let computed = Self.computeChecksum(for: self) else {
            return false
        }
        return computed == expectedChecksum
    }

    /// Nombre total d'objets métier contenus dans le fichier.
    var objectCount: Int {
        programs.count + workouts.count + movies.count + series.count + animes.count
            + games.count + projects.count + learnings.count + favorites.count
    }
}
