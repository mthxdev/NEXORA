import Foundation

@MainActor
protocol WorkoutActiveDurationStore: AnyObject {
    func duration(for workoutID: UUID) throws -> TimeInterval?
    func save(_ duration: TimeInterval?, for workoutID: UUID) throws
}

@MainActor
final class FileWorkoutActiveDurationStore: WorkoutActiveDurationStore {
    static let shared = FileWorkoutActiveDurationStore()

    let fileURL: URL

    init(
        fileURL: URL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
            .appendingPathComponent("Nexora", isDirectory: true)
            .appendingPathComponent("workout-active-durations.json", isDirectory: false)
    ) {
        self.fileURL = fileURL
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
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(durations).write(to: fileURL, options: .atomic)
    }

    private func loadDurations() throws -> [String: TimeInterval] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        let data = try Data(contentsOf: fileURL)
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
