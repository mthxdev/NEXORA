import SwiftUI
import SwiftData
import UserNotifications

@main
struct NexoraApp: App {
    @AppStorage("appearance") private var appearance: AppAppearance = .system
    @AppStorage("backupIdentityInitializationError") private var identityInitializationError = ""

    init() {
        UNUserNotificationCenter.current().delegate = NotificationService.shared
    }

    var body: some Scene {
        WindowGroup {
            AppCoordinator()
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
                        BackupManager.shared.recoverFromFallback(context: container.mainContext)
                        BackupManager.shared.autoBackup(context: container.mainContext)
                        MealService.shared.setModelContext(container.mainContext)
                    } catch {
                        BackupIdentityRegistry.shared.markFailed(error)
                        identityInitializationError = error.localizedDescription
                    }
                }
            case .failure(let error):
                print("NexoraApp: ModelContainer creation failed: \(error)")
            }
        }
    }
}
