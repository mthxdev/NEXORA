import Foundation
import HealthKit
import Combine

private let healthKitLocalWorkoutIDMetadataKey = "com.mathieu.musculog.completedWorkoutID"

@MainActor
protocol HealthKitWorkoutClient: AnyObject {
    var isHealthDataAvailable: Bool { get }
    func requestWorkoutAuthorization() async throws -> Bool
    func startWorkout(localWorkoutID: UUID) async throws
    func pauseWorkout() throws
    func resumeWorkout() throws
    func finishWorkout() async throws -> UUID
    func discardWorkout()
    func workoutIDs(localWorkoutID: UUID) async throws -> [UUID]
}

enum HealthKitWorkoutLinkPhase: String, Codable, Equatable {
    case starting
    case running
    case paused
    case finishing
    case saved
    case interrupted
}

struct HealthKitWorkoutLink: Codable, Equatable, Identifiable {
    var id: UUID { localWorkoutID }
    let localWorkoutID: UUID
    var healthKitWorkoutID: UUID?
    var phase: HealthKitWorkoutLinkPhase
    var updatedAt: Date

    init(
        localWorkoutID: UUID,
        healthKitWorkoutID: UUID? = nil,
        phase: HealthKitWorkoutLinkPhase,
        updatedAt: Date = Date()
    ) {
        self.localWorkoutID = localWorkoutID
        self.healthKitWorkoutID = healthKitWorkoutID
        self.phase = phase
        self.updatedAt = updatedAt
    }
}

@MainActor
protocol HealthKitWorkoutLinkStore: AnyObject {
    func allLinks() throws -> [HealthKitWorkoutLink]
    func link(for localWorkoutID: UUID) throws -> HealthKitWorkoutLink?
    func save(_ link: HealthKitWorkoutLink) throws
    func remove(localWorkoutID: UUID) throws
}

@MainActor
final class FileHealthKitWorkoutLinkStore: HealthKitWorkoutLinkStore {
    static let shared = FileHealthKitWorkoutLinkStore()

    private let fileURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let applicationSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            self.fileURL = applicationSupport
                .appendingPathComponent("Nexora", isDirectory: true)
                .appendingPathComponent("healthkit-workout-links.json", isDirectory: false)
        }
        self.encoder = JSONEncoder()
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder = JSONDecoder()
        self.decoder.dateDecodingStrategy = .iso8601
    }

    func allLinks() throws -> [HealthKitWorkoutLink] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        return try decoder.decode([HealthKitWorkoutLink].self, from: Data(contentsOf: fileURL))
    }

    func link(for localWorkoutID: UUID) throws -> HealthKitWorkoutLink? {
        try allLinks().first { $0.localWorkoutID == localWorkoutID }
    }

    func save(_ link: HealthKitWorkoutLink) throws {
        var links = try allLinks().filter { $0.localWorkoutID != link.localWorkoutID }
        links.append(link)
        links.sort { $0.localWorkoutID.uuidString < $1.localWorkoutID.uuidString }
        try persist(links)
    }

    func remove(localWorkoutID: UUID) throws {
        let links = try allLinks().filter { $0.localWorkoutID != localWorkoutID }
        try persist(links)
    }

    private func persist(_ links: [HealthKitWorkoutLink]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try encoder.encode(links).write(to: fileURL, options: .atomic)
    }
}

enum HealthKitWorkoutUIState: Equatable {
    case available
    case authorizing
    case starting
    case running
    case paused
    case saving
    case saved
    case unavailable
    case authorizationDenied
    case interrupted
    case failed(String)

    var message: String {
        switch self {
        case .available:
            return "Apple Santé disponible"
        case .authorizing:
            return "Apple Santé : demande d’autorisation…"
        case .starting:
            return "Apple Santé : démarrage…"
        case .running:
            return "Entraînement Apple Santé en cours"
        case .paused:
            return "Entraînement Apple Santé en pause"
        case .saving:
            return "Enregistrement dans Apple Santé…"
        case .saved:
            return "Enregistré dans Apple Santé"
        case .unavailable:
            return "Apple Santé indisponible — séance locale conservée"
        case .authorizationDenied:
            return "Autorisation Apple Santé refusée — séance locale conservée"
        case .interrupted:
            return "Synchronisation Apple Santé interrompue — aucune nouvelle séance créée"
        case .failed(let message):
            return "Erreur Apple Santé : \(message) — séance locale conservée"
        }
    }
}

@MainActor
final class HealthKitWorkoutCoordinator: ObservableObject {
    @Published private var workoutStates: [UUID: HealthKitWorkoutUIState] = [:]
    @Published private var recoveryFailureMessage: String?

    private let client: any HealthKitWorkoutClient
    private let linkStore: any HealthKitWorkoutLinkStore
    private var activeLocalWorkoutID: UUID?
    private var activeHealthKitPhase: HealthKitWorkoutLinkPhase?
    private var startTask: Task<Void, Never>?
    private var finishTasks: [UUID: Task<Void, Never>] = [:]
    private var pauseWhenStartCompletes = false

    init(
        client: (any HealthKitWorkoutClient)? = nil,
        linkStore: (any HealthKitWorkoutLinkStore)? = nil
    ) {
        self.client = client ?? SystemHealthKitWorkoutClient()
        self.linkStore = linkStore ?? FileHealthKitWorkoutLinkStore.shared
    }

    func state(for localWorkoutID: UUID) -> HealthKitWorkoutUIState? {
        workoutStates[localWorkoutID]
    }

    func message(for localWorkoutID: UUID) -> String? {
        if let message = workoutStates[localWorkoutID]?.message {
            return message
        }
        return recoveryFailureMessage.map {
            "Récupération Apple Santé impossible : \($0) — séance locale conservée"
        }
    }

    /// Starts HealthKit only after the local session exists. Any failure is isolated here.
    func startIfNeeded(for localWorkoutID: UUID) async {
        if let startTask {
            await startTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performStartIfNeeded(for: localWorkoutID)
        }
        startTask = task
        await task.value
        startTask = nil
    }

    func pause(for localWorkoutID: UUID) async {
        if let startTask {
            pauseWhenStartCompletes = true
            await startTask.value
        }
        guard activeLocalWorkoutID == localWorkoutID,
              activeHealthKitPhase == .running else { return }
        do {
            try client.pauseWorkout()
            activeHealthKitPhase = .paused
            try updateLink(localWorkoutID, phase: .paused)
            workoutStates[localWorkoutID] = .paused
        } catch {
            workoutStates[localWorkoutID] = .failed(error.localizedDescription)
        }
    }

    /// Resumes the current HealthKit session, or starts one for a locally resumed session
    /// that never had an associated HealthKit session. Interrupted links are not retried.
    func resumeOrStart(for localWorkoutID: UUID) async {
        if let startTask {
            pauseWhenStartCompletes = false
            await startTask.value
            return
        }

        if activeLocalWorkoutID == localWorkoutID, activeHealthKitPhase == .running {
            workoutStates[localWorkoutID] = .running
            return
        }
        if activeLocalWorkoutID == localWorkoutID, activeHealthKitPhase == .paused {
            do {
                try client.resumeWorkout()
                activeHealthKitPhase = .running
                try updateLink(localWorkoutID, phase: .running)
                workoutStates[localWorkoutID] = .running
            } catch {
                workoutStates[localWorkoutID] = .failed(error.localizedDescription)
            }
            return
        }

        guard let link = try? linkStore.link(for: localWorkoutID) else {
            await startIfNeeded(for: localWorkoutID)
            return
        }
        switch link.phase {
        case .starting, .running, .paused, .finishing:
            await reconcile(link)
        case .saved:
            workoutStates[localWorkoutID] = .saved
        case .interrupted:
            workoutStates[localWorkoutID] = .interrupted
        }
    }

    /// Finalizes only the HealthKit session; the caller must commit MuscuLog first.
    func finish(for localWorkoutID: UUID) async {
        if let task = finishTasks[localWorkoutID] {
            await task.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performFinish(for: localWorkoutID)
        }
        finishTasks[localWorkoutID] = task
        await task.value
        finishTasks[localWorkoutID] = nil
    }

    private func performFinish(for localWorkoutID: UUID) async {
        if let startTask { await startTask.value }
        let link: HealthKitWorkoutLink?
        do {
            link = try linkStore.link(for: localWorkoutID)
        } catch {
            if activeLocalWorkoutID == localWorkoutID {
                client.discardWorkout()
                activeLocalWorkoutID = nil
                activeHealthKitPhase = nil
            }
            workoutStates[localWorkoutID] = .failed(error.localizedDescription)
            return
        }
        guard let link else {
            if activeLocalWorkoutID == localWorkoutID {
                client.discardWorkout()
                activeLocalWorkoutID = nil
                activeHealthKitPhase = nil
                workoutStates[localWorkoutID] = .failed("l’association locale est absente")
            }
            return
        }
        if link.phase == .saved {
            workoutStates[localWorkoutID] = .saved
            return
        }
        guard activeLocalWorkoutID == localWorkoutID,
              activeHealthKitPhase == .running || activeHealthKitPhase == .paused else {
            await reconcile(link)
            return
        }

        do {
            try updateLink(localWorkoutID, phase: .finishing)
            workoutStates[localWorkoutID] = .saving
        } catch {
            client.discardWorkout()
            activeLocalWorkoutID = nil
            activeHealthKitPhase = nil
            workoutStates[localWorkoutID] = .failed(error.localizedDescription)
            return
        }

        let healthKitWorkoutID: UUID
        do {
            healthKitWorkoutID = try await client.finishWorkout()
            activeLocalWorkoutID = nil
            activeHealthKitPhase = nil
        } catch {
            activeLocalWorkoutID = nil
            activeHealthKitPhase = nil
            // `.finishing` is durable. A retry searches the metadata marker and never
            // calls finishWorkout again when the prior HealthKit save is uncertain.
            workoutStates[localWorkoutID] = .failed(error.localizedDescription)
            return
        }

        do {
            try saveLink(
                localWorkoutID,
                healthKitWorkoutID: healthKitWorkoutID,
                phase: .saved
            )
            workoutStates[localWorkoutID] = .saved
        } catch {
            // The durable `.finishing` record can find this workout by its local-ID metadata.
            workoutStates[localWorkoutID] = .failed(error.localizedDescription)
        }
    }

    func cancel(for localWorkoutID: UUID) async {
        if let startTask { await startTask.value }
        if activeLocalWorkoutID == localWorkoutID {
            client.discardWorkout()
            activeLocalWorkoutID = nil
            activeHealthKitPhase = nil
            do {
                try linkStore.remove(localWorkoutID: localWorkoutID)
                workoutStates[localWorkoutID] = nil
            } catch {
                workoutStates[localWorkoutID] = .failed(error.localizedDescription)
            }
            return
        }

        let link: HealthKitWorkoutLink?
        do {
            link = try linkStore.link(for: localWorkoutID)
        } catch {
            workoutStates[localWorkoutID] = .failed(error.localizedDescription)
            return
        }
        guard let link else { return }
        if link.phase == .saved {
            workoutStates[localWorkoutID] = .saved
        }
    }

    /// Called at application launch. iOS 17–18 cannot reattach to an active session;
    /// saved workouts are recovered by their private metadata marker and other pending
    /// links stay interrupted rather than silently creating a duplicate.
    func recoverPendingWorkouts() async {
        let links: [HealthKitWorkoutLink]
        do {
            links = try linkStore.allLinks()
            recoveryFailureMessage = nil
        } catch {
            recoveryFailureMessage = error.localizedDescription
            return
        }
        for link in links where link.phase != .saved {
            await reconcile(link)
        }
    }

    func refreshState(for localWorkoutID: UUID) async {
        do {
            guard let link = try linkStore.link(for: localWorkoutID) else { return }
            if link.phase == .saved {
                workoutStates[localWorkoutID] = .saved
            } else if (link.phase == .running || link.phase == .paused),
                      activeLocalWorkoutID == localWorkoutID {
                workoutStates[localWorkoutID] = uiState(for: link.phase)
            } else {
                await reconcile(link)
            }
        } catch {
            workoutStates[localWorkoutID] = .failed(error.localizedDescription)
        }
    }

    private func performStartIfNeeded(for localWorkoutID: UUID) async {
        pauseWhenStartCompletes = false
        if let activeLocalWorkoutID {
            guard activeLocalWorkoutID == localWorkoutID else {
                workoutStates[localWorkoutID] = .failed("une autre séance Apple Santé est encore active")
                return
            }
            return
        }
        guard client.isHealthDataAvailable else {
            workoutStates[localWorkoutID] = .unavailable
            return
        }

        workoutStates[localWorkoutID] = .available
        await Task.yield()

        do {
            if let existing = try linkStore.link(for: localWorkoutID) {
                switch existing.phase {
                case .saved:
                    pauseWhenStartCompletes = false
                    workoutStates[localWorkoutID] = .saved
                    return
                case .interrupted:
                    pauseWhenStartCompletes = false
                    workoutStates[localWorkoutID] = .interrupted
                    return
                case .starting, .running, .paused, .finishing:
                    await reconcile(existing)
                    pauseWhenStartCompletes = false
                    return
                }
            }

            workoutStates[localWorkoutID] = .authorizing
            guard try await client.requestWorkoutAuthorization() else {
                pauseWhenStartCompletes = false
                workoutStates[localWorkoutID] = .authorizationDenied
                return
            }
            try saveLink(localWorkoutID, phase: .starting)
            workoutStates[localWorkoutID] = .starting
            try await client.startWorkout(localWorkoutID: localWorkoutID)
            activeLocalWorkoutID = localWorkoutID
            activeHealthKitPhase = .running
            do {
                try updateLink(localWorkoutID, phase: .running)
            } catch {
                client.discardWorkout()
                activeLocalWorkoutID = nil
                activeHealthKitPhase = nil
                throw error
            }
            workoutStates[localWorkoutID] = .running
            if pauseWhenStartCompletes {
                pauseWhenStartCompletes = false
                do {
                    try client.pauseWorkout()
                    activeHealthKitPhase = .paused
                    try updateLink(localWorkoutID, phase: .paused)
                    workoutStates[localWorkoutID] = .paused
                } catch {
                    workoutStates[localWorkoutID] = .failed(error.localizedDescription)
                }
            }
        } catch {
            pauseWhenStartCompletes = false
            workoutStates[localWorkoutID] = .failed(error.localizedDescription)
        }
    }

    private func reconcile(_ link: HealthKitWorkoutLink) async {
        guard client.isHealthDataAvailable else {
            workoutStates[link.localWorkoutID] = .unavailable
            return
        }
        do {
            // Read authorization is private; an empty query can mean either no saved
            // sample or denied read access. Mark the link unresolved and never retry-save.
            let matches = try await client.workoutIDs(localWorkoutID: link.localWorkoutID)
            if let current = try linkStore.link(for: link.localWorkoutID),
               current.phase != link.phase || current.updatedAt != link.updatedAt {
                workoutStates[link.localWorkoutID] = uiState(for: current.phase)
                return
            }
            guard matches.count <= 1 else {
                workoutStates[link.localWorkoutID] = .failed("plusieurs séances correspondent à cette séance MuscuLog")
                return
            }
            if let match = matches.first {
                try saveLink(link.localWorkoutID, healthKitWorkoutID: match, phase: .saved)
                workoutStates[link.localWorkoutID] = .saved
            } else {
                try updateLink(link.localWorkoutID, phase: .interrupted)
                workoutStates[link.localWorkoutID] = .interrupted
            }
        } catch {
            workoutStates[link.localWorkoutID] = .failed(error.localizedDescription)
        }
    }

    private func uiState(for phase: HealthKitWorkoutLinkPhase) -> HealthKitWorkoutUIState {
        switch phase {
        case .starting: return .starting
        case .running: return .running
        case .paused: return .paused
        case .finishing: return .saving
        case .saved: return .saved
        case .interrupted: return .interrupted
        }
    }

    private func saveLink(
        _ localWorkoutID: UUID,
        healthKitWorkoutID: UUID? = nil,
        phase: HealthKitWorkoutLinkPhase
    ) throws {
        try linkStore.save(
            HealthKitWorkoutLink(
                localWorkoutID: localWorkoutID,
                healthKitWorkoutID: healthKitWorkoutID,
                phase: phase
            )
        )
    }

    private func updateLink(_ localWorkoutID: UUID, phase: HealthKitWorkoutLinkPhase) throws {
        guard let current = try linkStore.link(for: localWorkoutID) else {
            throw HealthKitWorkoutCoordinatorError.missingLocalAssociation
        }
        try saveLink(
            localWorkoutID,
            healthKitWorkoutID: current.healthKitWorkoutID,
            phase: phase
        )
    }
}

enum HealthKitWorkoutCoordinatorError: Error, LocalizedError {
    case missingLocalAssociation

    var errorDescription: String? {
        switch self {
        case .missingLocalAssociation:
            return "L’association locale de la séance est introuvable."
        }
    }
}

@MainActor
final class SystemHealthKitWorkoutClient: HealthKitWorkoutClient {
    private let healthStore = HKHealthStore()
    private var builder: HKWorkoutBuilder?
    private var builderPhase: HealthKitWorkoutLinkPhase?
    private var pendingWorkoutEvents: [HKWorkoutEvent] = []

    var isHealthDataAvailable: Bool {
        #if targetEnvironment(simulator)
        // Keep UI automation independent of simulated HealthKit authorization UI and stores.
        return false
        #else
        return HKHealthStore.isHealthDataAvailable()
        #endif
    }

    func requestWorkoutAuthorization() async throws -> Bool {
        // Read access is limited to workout samples so a `.finishing` local-ID metadata
        // marker can be reconciled after a crash. No metric quantity type is requested.
        let workoutType = HKObjectType.workoutType()
        try await healthStore.requestAuthorization(
            toShare: [workoutType],
            read: [workoutType]
        )
        return healthStore.authorizationStatus(for: workoutType) == .sharingAuthorized
    }

    func startWorkout(localWorkoutID: UUID) async throws {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .traditionalStrengthTraining
        configuration.locationType = .unknown

        let workoutBuilder = HKWorkoutBuilder(
            healthStore: healthStore,
            configuration: configuration,
            device: nil
        )
        // Xcode 16.4's iOS SDK marks the iPhone HKWorkoutSession/live-builder constructor
        // unavailable. Use the iOS 17+ standalone builder and record pause/resume events.
        // No live data source means no heart rate or calories are collected or estimated.
        try await workoutBuilder.addMetadata([
            healthKitLocalWorkoutIDMetadataKey: localWorkoutID.uuidString
        ])
        pendingWorkoutEvents = []
        do {
            try await workoutBuilder.beginCollection(at: Date())
            builder = workoutBuilder
            builderPhase = .running
        } catch {
            workoutBuilder.discardWorkout()
            builder = nil
            builderPhase = nil
            throw error
        }
    }

    func pauseWorkout() throws {
        guard builder != nil, builderPhase == .running else {
            throw HealthKitWorkoutClientError.noRunningWorkout
        }
        let pausedAt = Date()
        builderPhase = .paused
        pendingWorkoutEvents.append(
            HKWorkoutEvent(
                type: .pause,
                dateInterval: DateInterval(start: pausedAt, duration: 0),
                metadata: nil
            )
        )
    }

    func resumeWorkout() throws {
        guard builder != nil, builderPhase == .paused else {
            throw HealthKitWorkoutClientError.noPausedWorkout
        }
        let resumedAt = Date()
        builderPhase = .running
        pendingWorkoutEvents.append(
            HKWorkoutEvent(
                type: .resume,
                dateInterval: DateInterval(start: resumedAt, duration: 0),
                metadata: nil
            )
        )
    }

    func finishWorkout() async throws -> UUID {
        guard let builder, builderPhase == .running || builderPhase == .paused else {
            throw HealthKitWorkoutClientError.noActiveWorkout
        }
        let endedAt = Date()
        do {
            if !pendingWorkoutEvents.isEmpty {
                try await builder.addWorkoutEvents(pendingWorkoutEvents)
            }
            try await builder.endCollection(at: endedAt)
            guard let workout = try await builder.finishWorkout() else {
                throw HealthKitWorkoutClientError.missingFinishedWorkout
            }
            self.builder = nil
            builderPhase = nil
            pendingWorkoutEvents = []
            return workout.uuid
        } catch {
            // The coordinator keeps its durable `.finishing` marker for query-based recovery.
            self.builder = nil
            builderPhase = nil
            pendingWorkoutEvents = []
            throw error
        }
    }

    func discardWorkout() {
        builder?.discardWorkout()
        builder = nil
        builderPhase = nil
        pendingWorkoutEvents = []
    }

    func workoutIDs(localWorkoutID: UUID) async throws -> [UUID] {
        let type = HKObjectType.workoutType()
        let predicate = HKQuery.predicateForObjects(
            withMetadataKey: healthKitLocalWorkoutIDMetadataKey,
            allowedValues: [localWorkoutID.uuidString]
        )
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: 2,
                sortDescriptors: nil
            ) { _, samples, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let ids = (samples as? [HKWorkout])?.map(\.uuid) ?? []
                continuation.resume(returning: ids)
            }
            healthStore.execute(query)
        }
    }

}

enum HealthKitWorkoutClientError: Error, LocalizedError {
    case noRunningWorkout
    case noPausedWorkout
    case noActiveWorkout
    case missingFinishedWorkout

    var errorDescription: String? {
        switch self {
        case .noRunningWorkout:
            return "La séance Apple Santé n’est pas en cours."
        case .noPausedWorkout:
            return "La séance Apple Santé n’est pas en pause."
        case .noActiveWorkout:
            return "La séance Apple Santé active est introuvable."
        case .missingFinishedWorkout:
            return "Apple Santé n’a renvoyé aucun entraînement finalisé."
        }
    }
}
