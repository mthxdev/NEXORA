import SwiftUI
import SwiftData
import UserNotifications

@main
struct NexoraApp: App {
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    @AppStorage("backupIdentityInitializationError") private var identityInitializationError = ""
    @State private var initializationState: InitializationState = .pending
    @StateObject private var workoutSessionManager = WorkoutSessionManager()
    @StateObject private var healthKitWorkoutCoordinator = HealthKitWorkoutCoordinator()

    private enum InitializationState {
        case pending
        case ready
        case failed(String)
    }

    init() {
        UNUserNotificationCenter.current().delegate = NotificationService.shared
    }

    var body: some Scene {
        WindowGroup {
            Group {
                switch initializationState {
                case .pending:
                    ProgressView("Initialisation de Nexora…")
                case .ready:
                    AppCoordinator()
                case .failed(let message):
                    ContentUnavailableView(
                        "Initialisation impossible",
                        systemImage: "externaldrive.badge.exclamationmark",
                        description: Text(message)
                    )
                }
            }
                .environmentObject(workoutSessionManager)
                .environmentObject(healthKitWorkoutCoordinator)
                .preferredColorScheme(appearance.colorScheme)
                .alert(
                    "Registre de sauvegarde indisponible",
                    isPresented: Binding(
                        get: { !identityInitializationError.isEmpty },
                        set: { if !$0 { identityInitializationError = "" } }
                    )
                ) {
                    Button("OK", role: .cancel) { }
                } message: {
                    Text(identityInitializationError)
                }
        }
        .modelContainer(for: [
            Program.self,
            WorkoutTemplate.self,
            ExerciseTemplate.self,
            CompletedWorkout.self,
            CompletedExercise.self,
            CompletedSet.self,
            MovieEntry.self,
            SeriesEntry.self,
            AnimeEntry.self,
            GameEntry.self,
            ProjectEntry.self,
            LearningEntry.self,
            FavoriteRecipe.self,
            BackupIdentityRecord.self
         ]) { result in
            switch result {
            case .success(let container):
                Task { @MainActor in
                    do {
                        // Recovery runs before bootstrap and normal data loading.
                        // A present but invalid journal throws and blocks initialization.
                        _ = try BackupManager.shared.recoverFromFallback(context: container.mainContext)
                        // Idempotent à chaque lancement : une absence de
                        // registre ne peut jamais transformer rétroactivement
                        // un objet préexistant en objet « native ».
                        try BackupIdentityRegistry.shared.bootstrapExistingObjects(context: container.mainContext)
                        let identityReport = try BackupIdentityRegistry.shared.validate(context: container.mainContext)
                        guard identityReport.isValid else {
                            throw BackupIdentityRegistryError.inconsistent(identityReport.issues.count)
                        }
                        BackupIdentityRegistry.shared.markOperational()
                        identityInitializationError = ""
                        try InitialDataLoader.loadIfEmpty(context: container.mainContext)
                        workoutSessionManager.recover(context: container.mainContext)
                        Task { await healthKitWorkoutCoordinator.recoverPendingWorkouts() }
                        MealService.shared.setModelContext(container.mainContext)
                        initializationState = .ready

                        // Backup encoding walks every persisted model and is not
                        // required to make the already-validated store usable.
                        Task { @MainActor in
                            await Task.yield()
                            BackupManager.shared.autoBackup(context: container.mainContext)
                        }
                    } catch {
                        BackupIdentityRegistry.shared.markFailed(error)
                        identityInitializationError = error.localizedDescription
                        initializationState = .failed(error.localizedDescription)
                    }
                }
            case .failure(let error):
                Task { @MainActor in
                    identityInitializationError = error.localizedDescription
                    initializationState = .failed(error.localizedDescription)
                }
            }
        }
    }
}
