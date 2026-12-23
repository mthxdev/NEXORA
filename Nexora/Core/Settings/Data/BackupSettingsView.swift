import SwiftUI
import SwiftData
import UIKit

/// Feuille de partage système, pour exporter le fichier de sauvegarde.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Contrôleur pour choisir un dossier via le sélecteur de fichiers iOS.
struct FolderPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                onCancel()
                return
            }
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

/// Feuille de partage système, pour exporter le fichier de sauvegarde.
struct BackupShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Feuille pour sélectionner un dossier de sauvegarde.
struct FolderPickerSheet: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

struct BackupSettingsView: View {
    @Environment(\.modelContext) private var modelContext

    @State private var showingFileImporter = false
    @State private var showingDeleteConfirm = false
    @State private var showingShareSheet = false
    @State private var exportURL: URL?

    @State private var alertTitle = ""
    @State private var alertMessage = ""
    @State private var showingAlert = false

    @State private var pendingBackup: NexoraBackup?
    @State private var showingRestoreConfirm = false

    @State private var showingFolderPickerSheet = false

    @State private var backupFolderStatus: BackupFolderStatus = .notConfigured
    @State private var lastExternalBackupStatus: ExternalBackupStatus?
    @State private var lastExternalBackupFailure: ExternalBackupFailure?
    @State private var lastExternalBackupStatusPersistenceError: String?
    @State private var isBackupInProgress = false

    private var lastAutoBackupText: String {
        guard let date = BackupManager.shared.lastAutoBackupDate else {
            return "Aucune copie locale enregistrée pour l'instant."
        }
        return "Dernière copie locale : \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    private var hasPreRestoreSnapshot: Bool {
        MainActor.assumeIsolated { BackupManager.shared.hasPreRestoreSnapshot() }
    }

    var body: some View {
        List {
            externalBackupSection
            backupSection
            dangerSection
            recoverySection
        }
        .sheet(isPresented: $showingShareSheet) {
            if let exportURL {
                BackupShareSheet(items: [exportURL])
            }
        }
        .sheet(isPresented: $showingFolderPickerSheet) {
            FolderPickerSheet(
                onPick: { url in
                    Task { @MainActor in
                        showingFolderPickerSheet = false
                        do {
                            try BackupManager.shared.setExternalBackupFolder(url)
                            refreshBackupState()
                        } catch {
                            present(title: "Dossier non valide", message: error.localizedDescription)
                        }
                    }
                },
                onCancel: {
                    showingFolderPickerSheet = false
                }
            )
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            handleImportSelection(result)
        }
        .alert("Supprimer toutes les données ?", isPresented: $showingDeleteConfirm) {
            Button("Annuler", role: .cancel) { }
            Button("Supprimer définitivement", role: .destructive) {
                deleteEverything()
            }
        } message: {
            Text("Cette action est irréversible et concerne tous les modules.")
        }
        .alert("Restaurer cette sauvegarde ?", isPresented: $showingRestoreConfirm) {
            Button("Annuler", role: .cancel) { pendingBackup = nil }
            Button("Remplacer mes données", role: .destructive) {
                performRestore()
            }
        } message: {
            Text(restoreConfirmationMessage)
        }
        .alert(alertTitle, isPresented: $showingAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(alertMessage)
        }
        .task {
            await refreshBackupState()
        }
    }

    // MARK: - Sections

    private var externalBackupSection: some View {
        Section {
            if backupFolderStatus.isConfigured {
                folderConfiguredRow
                folderAccessRow

                if let error = backupFolderStatus.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                if backupFolderStatus.isAccessible {
                    externalBackupStateRows

                    Button {
                        backupNow()
                    } label: {
                        Label(
                            isBackupInProgress ? "Sauvegarde en cours…" : "Sauvegarder maintenant",
                            systemImage: isBackupInProgress ? "hourglass" : "icloud.and.arrow.up"
                        )
                    }
                    .disabled(isBackupInProgress)
                } else {
                    Button {
                        showingFolderPickerSheet = true
                    } label: {
                        Label("Choisir un autre dossier", systemImage: "folder.badge.plus")
                    }
                }

                Button {
                    Task { @MainActor in
                        refreshBackupState()
                    }
                } label: {
                    Label("Vérifier le dossier et la synchronisation", systemImage: "arrow.clockwise.icloud")
                }
                .disabled(isBackupInProgress)

                Button(role: .destructive) {
                    Task { @MainActor in
                        BackupManager.shared.clearExternalBackupFolder()
                        refreshBackupState()
                    }
                } label: {
                    Label("Retirer le dossier de sauvegarde", systemImage: "folder.badge.minus")
                }
                .disabled(isBackupInProgress)

                Text("Retirer le dossier ne supprime aucun fichier déjà écrit dans iCloud Drive.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("""
                    Aucune sauvegarde iCloud configurée. Sans dossier iCloud Drive, \
                    les copies restent dans le sandbox de l'application et seront \
                    perdues en cas de désinstallation.

                    Choisissez un dossier dans iCloud Drive via l'app Fichiers. \
                    Nexora créera un sous-dossier « Nexora » pour y écrire des \
                    sauvegardes horodatées et vérifiées.
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    showingFolderPickerSheet = true
                } label: {
                    Label("Choisir un dossier (iCloud Drive)", systemImage: "folder.badge.plus")
                }
                .accessibilityHint("Sélectionnez un dossier dans iCloud Drive pour y stocker les sauvegardes")
            }
        } header: {
            Text("Sauvegarde iCloud Drive")
        } footer: {
            Text("""
                Le dossier sélectionné doit être dans iCloud Drive. Un dossier \
                « Sur mon iPhone » est refusé : il ne protège pas contre une \
                désinstallation. La synchronisation iCloud est vérifiée via les \
                métadonnées système et peut rester en attente hors ligne. La \
                rotation ne supprime que les sauvegardes horodatées créées par \
                Nexora (10 maximum) ; les autres fichiers du dossier ne sont \
                jamais touchés. Le fichier Latest est un pointeur de confort ; \
                les sauvegardes horodatées restent la source principale de récupération.
                """)
        }
    }

    private var folderConfiguredRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("Dossier configuré", systemImage: "folder.badge.checkmark")
            Text(backupFolderStatus.targetDisplayName ?? backupFolderStatus.displayName ?? "iCloud Drive")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var folderAccessRow: some View {
        Label {
            Text(backupFolderStatus.isAccessible ? "Dossier accessible en lecture et écriture" : "Dossier inaccessible")
        } icon: {
            Image(systemName: backupFolderStatus.isAccessible ? "checkmark.circle.fill" : "xmark.octagon.fill")
        }
        .foregroundStyle(backupFolderStatus.isAccessible ? Color.green : Color.red)
    }

    @ViewBuilder
    private var externalBackupStateRows: some View {
        if let status = lastExternalBackupStatus {
            VStack(alignment: .leading, spacing: 2) {
                Label("Sauvegarde écrite", systemImage: "doc.badge.clock")
                Text("\(status.fileName) — \(status.objectCount) élément(s)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(status.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            verificationStateRow(status)

            syncStateRow(status.syncState)

            if let latest = status.latestFileName {
                Label("Fichier \(latest) mis à jour", systemImage: "doc.on.doc")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Label("Nexora_Backup_Latest.json non mis à jour", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            ForEach(status.warnings, id: \.self) { warning in
                Text(warning)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        } else {
            Text("Aucune sauvegarde vérifiée par cette version n'est encore enregistrée dans ce dossier.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        if let failure = lastExternalBackupFailure {
            VStack(alignment: .leading, spacing: 2) {
                Label("Dernière tentative échouée", systemImage: "xmark.octagon")
                    .foregroundStyle(.red)
                Text(failure.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(failure.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }

        if let persistenceError = lastExternalBackupStatusPersistenceError {
            Label("État local non persisté", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            Text(persistenceError)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func syncStateRow(_ state: ICloudSyncState) -> some View {
        switch state {
        case .confirmed:
            Label("Synchronisation iCloud confirmée par le système", systemImage: "checkmark.icloud.fill")
                .foregroundStyle(.green)
        case .pending:
            Label("Synchronisation iCloud en attente (non confirmée)", systemImage: "icloud.and.arrow.up")
                .foregroundStyle(.orange)
        case .unknown:
            Label("Synchronisation iCloud non confirmée (état indisponible)", systemImage: "icloud.slash")
                .foregroundStyle(.secondary)
        case .notApplicable:
            Label("Dossier non iCloud — sauvegarde non sécurisée", systemImage: "exclamationmark.icloud")
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func verificationStateRow(_ status: ExternalBackupStatus) -> some View {
        let state = status.verificationState ?? (status.verified ? .verified : .failed)
        switch state {
        case .verified:
            Label("Sauvegarde relue et vérifiée", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
        case .failed:
            Label("Sauvegarde non vérifiée", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        case .unavailable:
            Label("Vérification actuelle impossible", systemImage: "questionmark.diamond.fill")
                .foregroundStyle(.orange)
        }
        if let error = status.verificationError {
            Text(error)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        if let date = status.lastVerifiedDate {
            Text("Dernière vérification réussie : \(date.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var backupSection: some View {
        Section {
            Text("""
                Nexora conserve aussi une copie locale dans le dossier Documents de \
                l'application. Cette copie est pratique pour exporter un fichier, \
                mais elle ne protège pas contre une désinstallation.
                """)
                .font(.caption)
                .foregroundStyle(.secondary)

            Label(lastAutoBackupText, systemImage: "clock.arrow.circlepath")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                createBackupAndShare()
            } label: {
                Label("Exporter une copie locale", systemImage: "square.and.arrow.up")
            }
            .accessibilityHint("Crée une copie exportable à conserver dans iCloud Drive ou Fichiers")

            Button {
                showingFileImporter = true
            } label: {
                Label("Importer et restaurer", systemImage: "arrow.down.doc")
            }
        } header: {
            Text("Copie locale (non sécurisée)")
        } footer: {
            Text("""
                Cette copie reste dans le sandbox de Nexora et sera supprimée avec \
                l'application. Pour une sauvegarde durable, configurez un dossier \
                iCloud Drive ci-dessus. Sur un nouvel iPhone, vous pourrez aussi \
                importer un fichier JSON depuis Fichiers.
                """)
        }
    }

    private var dangerSection: some View {
        Section {
            Button(role: .destructive) {
                showingDeleteConfirm = true
            } label: {
                Label("Supprimer toutes les données", systemImage: "trash")
            }
        } header: {
            Text("Zone de danger")
        } footer: {
            Text("""
                Efface les données de tous les modules : MuscuLog, LogBook et Repas. \
                Action irréversible. Si un dossier iCloud est configuré, une \
                sauvegarde vérifiée est créée avant la suppression.
                """)
        }
    }

    private var recoverySection: some View {
        Section {
            if hasPreRestoreSnapshot {
                Label("Instantané pré-restauration disponible", systemImage: "clock.arrow.circlepath")
                    .foregroundStyle(.orange)
                Button {
                    Task {
                        do {
                            let report = try await MainActor.assumeIsolated {
                                try BackupManager.shared.restoreFromPreRestoreSnapshot(context: modelContext)
                            }
                            await MainActor.run {
                                present(
                                    title: "Récupération réussie",
                                    message: """
                                    \(report.programs) programme(s), \(report.workouts) séance(s), \
                                    \(report.logBookEntries) élément(s) de LogBook et \
                                    \(report.favorites) favori(s) restaurés depuis l'instantané.
                                    """
                                )
                            }
                        } catch {
                            await MainActor.run {
                                present(title: "Récupération impossible", message: error.localizedDescription)
                            }
                        }
                    }
                } label: {
                    Label("Restaurer depuis l'instantané", systemImage: "arrow.uturn.backward")
                }
                .accessibilityHint("Restaure l'état avant la dernière restauration ou importation")
            } else {
                Text("Aucun instantané de récupération disponible.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Récupération d'urgence")
        } footer: {
            Text("""
                Un instantané est automatiquement créé avant chaque restauration. \
                S'il y a un problème après une restauration, utilisez cette option pour revenir en arrière.
                """)
        }
    }

    private var restoreConfirmationMessage: String {
        guard let backup = pendingBackup else { return "" }
        let logBook = backup.movies.count + backup.series.count + backup.animes.count
            + backup.games.count + backup.projects.count + backup.learnings.count
        return """
        Fichier du \(backup.exportDate.formatted(date: .abbreviated, time: .shortened)) \
        (version \(backup.version)) : \(backup.programs.count) programme(s), \
        \(backup.workouts.count) séance(s), \(logBook) élément(s) de LogBook.

        Vos données actuelles seront remplacées. Un instantané est conservé \
        sur disque et réappliqué si l'opération échoue.
        """
    }

    // MARK: - Actions

    @MainActor
    private func refreshBackupState() {
        backupFolderStatus = BackupManager.shared.checkExternalBackupFolder()
        if backupFolderStatus.isAccessible {
            lastExternalBackupStatus = BackupManager.shared.refreshExternalBackupSyncState()
                ?? BackupManager.shared.lastExternalBackupStatus
        } else {
            lastExternalBackupStatus = BackupManager.shared.lastExternalBackupStatus
        }
        lastExternalBackupFailure = BackupManager.shared.lastExternalBackupFailure
        lastExternalBackupStatusPersistenceError = BackupManager.shared.lastExternalBackupStatusPersistenceError
    }

    private func backupNow() {
        guard !isBackupInProgress else { return }
        isBackupInProgress = true

        Task { @MainActor in
            defer { isBackupInProgress = false }
            // Laisser SwiftUI afficher l'état « en cours » avant l'écriture.
            await Task.yield()
            do {
                let report = try BackupManager.shared.performExternalBackup(context: modelContext)
                refreshBackupState()
                present(
                    title: "Sauvegarde écrite et vérifiée",
                    message: backupSuccessMessage(for: report)
                )
            } catch {
                refreshBackupState()
                present(title: "Sauvegarde impossible", message: error.localizedDescription)
            }
        }
    }

    private func backupSuccessMessage(for report: ExternalBackupReport) -> String {
        var lines = [
            "Fichier : \(report.timestampedURL.lastPathComponent)",
            "Contenu : \(report.objectCount) élément(s)",
            "Intégrité : sauvegarde relue et vérifiée",
            "iCloud : \(syncStateDescription(report.syncState))"
        ]

        if report.latestURL == nil {
            lines.append("Le fichier Nexora_Backup_Latest.json n'a pas pu être mis à jour.")
        }
        if !report.warnings.isEmpty {
            lines.append(contentsOf: report.warnings)
        }

        return lines.joined(separator: "\n")
    }

    private func syncStateDescription(_ state: ICloudSyncState) -> String {
        switch state {
        case .confirmed:
            return "synchronisation confirmée par le système"
        case .pending:
            return "en attente de synchronisation (non confirmée)"
        case .unknown:
            return "état non confirmé (métadonnées indisponibles)"
        case .notApplicable:
            return "dossier non iCloud"
        }
    }

    private func createBackupAndShare() {
        do {
            exportURL = try MainActor.assumeIsolated {
                try BackupManager.shared.writeBackup(context: modelContext)
            }
            showingShareSheet = true
        } catch {
            present(title: "Export impossible", message: error.localizedDescription)
        }
    }

    @MainActor
    private func handleImportSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let needsScope = url.startAccessingSecurityScopedResource()
            defer { if needsScope { url.stopAccessingSecurityScopedResource() } }

            do {
                let data = try Data(contentsOf: url)
                // Validation complète avant toute modification des données.
                pendingBackup = try BackupManager.shared.decodeBackup(from: data)
                showingRestoreConfirm = true
            } catch {
                present(title: "Fichier non valide", message: error.localizedDescription)
            }
        case .failure(let error):
            present(title: "Lecture impossible", message: error.localizedDescription)
        }
    }

    private func performRestore() {
        guard let backup = pendingBackup else { return }
        defer { pendingBackup = nil }
        do {
            let report = try MainActor.assumeIsolated {
                try BackupManager.shared.restore(from: backup, context: modelContext)
            }
            present(
                title: "Restauration terminée",
                message: """
                \(report.programs) programme(s), \(report.workouts) séance(s), \
                \(report.logBookEntries) élément(s) de LogBook et \
                \(report.favorites) favori(s) restaurés.
                """
            )
        } catch {
            present(title: "Restauration impossible", message: error.localizedDescription)
        }
    }

    private func deleteEverything() {
        Task { @MainActor in
            let hadExternalFolder = BackupManager.shared.isExternalBackupFolderConfigured
            do {
                if hadExternalFolder {
                    // Sauvegarde iCloud vérifiée avant toute suppression destructive.
                    _ = try BackupManager.shared.writeExternalBackup(context: modelContext)
                }

                // Copie locale de secours, explicitement non sécurisée.
                try BackupManager.shared.writeBackup(context: modelContext)
                try BackupManager.shared.deleteAllData(context: modelContext)
                refreshBackupState()

                let message: String
                if hadExternalFolder {
                    message = """
                    Toutes les données ont été effacées. Une sauvegarde vérifiée a été \
                    écrite dans iCloud Drive et une copie locale a été conservée.
                    """
                } else {
                    message = """
                    Toutes les données ont été effacées. Une copie locale a été conservée \
                    dans le dossier Documents ; elle ne protège pas contre une désinstallation.
                    """
                }
                present(title: "Données supprimées", message: message)
            } catch {
                present(title: "Suppression impossible", message: error.localizedDescription)
            }
        }
    }

    private func present(title: String, message: String) {
        alertTitle = title
        alertMessage = message
        showingAlert = true
    }
}

// Backward compatibility wrapper
struct SettingsView: View {
    var body: some View {
        NavigationStack {
            BackupSettingsView()
                .navigationTitle("Réglages")
        }
    }
}

#Preview {
    NavigationStack {
        BackupSettingsView()
            .navigationTitle("Réglages")
    }
    .modelContainer(
        for: [Program.self, CompletedWorkout.self, MovieEntry.self, FavoriteRecipe.self],
        inMemory: true
    )
}
