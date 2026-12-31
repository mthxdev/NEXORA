import Foundation

@MainActor
protocol WorkoutActiveDurationStore: AnyObject {
    func duration(for workoutID: UUID) throws -> TimeInterval?
    func save(_ duration: TimeInterval?, for workoutID: UUID) throws
    func replaceAll(_ durations: [UUID: TimeInterval]) throws
}

@MainActor
protocol WorkoutActiveDurationFileAccess: AnyObject {
    func read(from url: URL) throws -> Data
    func replaceAtomically(at url: URL, with data: Data) throws
}

@MainActor
final class LocalWorkoutActiveDurationFileAccess: WorkoutActiveDurationFileAccess {
    func read(from url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    func replaceAtomically(at url: URL, with data: Data) throws {
        try data.write(to: url, options: .atomic)
    }
}

@MainActor
final class FileWorkoutActiveDurationStore: WorkoutActiveDurationStore {
    static let shared = FileWorkoutActiveDurationStore()

    let fileURL: URL
    private let fileAccess: any WorkoutActiveDurationFileAccess

    init(
        fileURL: URL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
            .appendingPathComponent("Nexora", isDirectory: true)
            .appendingPathComponent("workout-active-durations.json", isDirectory: false),
        fileAccess: (any WorkoutActiveDurationFileAccess)? = nil
    ) {
        self.fileURL = fileURL
        self.fileAccess = fileAccess ?? LocalWorkoutActiveDurationFileAccess()
    }

    func duration(for workoutID: UUID) throws -> TimeInterval? {
        try loadDurations()[workoutID.uuidString]
    }

    func save(_ duration: TimeInterval?, for workoutID: UUID) throws {
        if let duration, (!duration.isFinite || duration < 0) {
            throw WorkoutActiveDurationStoreError.invalidDuration
        }

        var durations = try loadDurations()
        if let duration {
            durations[workoutID.uuidString] = duration
        } else {
            durations.removeValue(forKey: workoutID.uuidString)
        }
        try writeDurations(durations)
    }

    func replaceAll(_ durations: [UUID: TimeInterval]) throws {
        guard durations.values.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw WorkoutActiveDurationStoreError.invalidDuration
        }
        try writeDurations(
            Dictionary(uniqueKeysWithValues: durations.map { ($0.key.uuidString, $0.value) })
        )
    }

    private func writeDurations(_ durations: [String: TimeInterval]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try fileAccess.replaceAtomically(at: fileURL, with: encoder.encode(durations))
    }

    private func loadDurations() throws -> [String: TimeInterval] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        let data = try fileAccess.read(from: fileURL)
        let durations = try JSONDecoder().decode([String: TimeInterval].self, from: data)
        guard durations.allSatisfy({
            UUID(uuidString: $0.key) != nil && $0.value.isFinite && $0.value >= 0
        }) else {
            throw WorkoutActiveDurationStoreError.invalidStore
        }
        return durations
    }
}

enum WorkoutActiveDurationStoreError: Error, LocalizedError {
    case invalidDuration
    case invalidStore

    var errorDescription: String? {
        switch self {
        case .invalidDuration:
            "La durée active doit être un nombre positif valide."
        case .invalidStore:
            "Le registre des durées actives contient des données invalides."
        }
    }
}
