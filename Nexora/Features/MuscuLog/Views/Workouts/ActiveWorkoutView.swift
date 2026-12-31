import SwiftUI
import SwiftData
import UIKit
import Darwin

struct ActiveWorkoutView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var workoutSessionManager: WorkoutSessionManager
    @EnvironmentObject private var healthKitWorkoutCoordinator: HealthKitWorkoutCoordinator

    let workoutTemplate: WorkoutTemplate
    let existingWorkout: CompletedWorkout?

    private var completedWorkout: CompletedWorkout? {
        workoutSessionManager.activeWorkout
    }

    @State private var showingCancelAlert = false
    @State private var showingFinishSaveError = false
    @State private var finishSaveErrorMessage = "La séance reste ouverte. Vous pouvez réessayer."
    @State private var showingSessionError = false
    @State private var sessionErrorMessage = ""
    @State private var showingAddExercise = false
    @State private var newExerciseName = ""
    @State private var newExerciseTargetSets = 3
    @State private var insertAfterExercise: CompletedExercise?
    @State private var exerciseToDeleteID: String?
    @State private var exerciseToDeleteName: String = ""
    @State private var exerciseToDeleteSetsCount: Int = 0
    @State private var showingDeleteExerciseAlert = false

    init(workoutTemplate: WorkoutTemplate, existingWorkout: CompletedWorkout? = nil) {
        self.workoutTemplate = workoutTemplate
        self.existingWorkout = existingWorkout
    }

    var body: some View {
        NavigationStack {
            mainContent
                .navigationTitle("En cours")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Annuler", role: .destructive) {
                            showingCancelAlert = true
                        }
                        .foregroundStyle(.red)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Terminer") {
                            finishWorkout()
                        }
                        .bold()
                        .accessibilityIdentifier("workout.finish")
                    }
                    ToolbarItem(placement: .principal) {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text("Temps actif \(WorkoutDurationFormatting.clock(workoutSessionManager.activeDurationSeconds))")
                                .font(.caption.monospacedDigit())
                                .accessibilityIdentifier("workout.activeDuration")
                        }
                    }
                }
            .alert("Impossible d’enregistrer la séance", isPresented: $showingFinishSaveError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(finishSaveErrorMessage)
            }
            .alert("Séance indisponible", isPresented: $showingSessionError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(sessionErrorMessage)
            }
            .alert("Nouvel exercice", isPresented: $showingAddExercise) {
                TextField("Nom de l'exercice", text: $newExerciseName)
                Button("Annuler", role: .cancel) {
                    newExerciseName = ""
                }
                Button("Ajouter") {
                    addExerciseAfterCurrent()
                    newExerciseName = ""
                }
            } message: {
                Text("Entrez le nom du nouvel exercice. Il sera inséré après l'exercice courant.")
            }
            .alert("Supprimer cet exercice ?", isPresented: $showingDeleteExerciseAlert) {
                Button("Annuler", role: .cancel) {
                    exerciseToDeleteID = nil
                    exerciseToDeleteName = ""
                    exerciseToDeleteSetsCount = 0
                }
                Button("Supprimer", role: .destructive) {
                    if let idString = exerciseToDeleteID,
                       let id = UUID(uuidString: idString),
                       let ex = completedWorkout?.exercises.first(where: { $0.id == id }) {
                        deleteExercise(ex)
                    }
                    exerciseToDeleteID = nil
                    exerciseToDeleteName = ""
                    exerciseToDeleteSetsCount = 0
                }
            } message: {
                if !exerciseToDeleteName.isEmpty {
                    let hasSets = exerciseToDeleteSetsCount > 0
                    Text(hasSets
                        ? "L'exercice « \(exerciseToDeleteName) » contient \(exerciseToDeleteSetsCount) série\(exerciseToDeleteSetsCount > 1 ? "s" : ""). La suppression est irréversible."
                        : "L'exercice « \(exerciseToDeleteName) » ne contient pas de séries. Confirmez la suppression.")
                }
            }
            .alert("Annuler la séance ?", isPresented: $showingCancelAlert) {
                Button("Continuer l'entraînement", role: .cancel) { }
                Button("Supprimer et quitter", role: .destructive) {
                    cancelWorkout()
                }
            } message: {
                Text("Toutes les données de cette séance seront perdues.")
            }
            .onAppear {
                startWorkout()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase != .active {
                    saveContext()
                }
            }
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        Group {
            if let completedWorkout {
                exercisesListView(completedWorkout)
            } else {
                ProgressView("Préparation de la séance…")
            }
        }
    }

    @ViewBuilder
    private func exercisesListView(_ workout: CompletedWorkout) -> some View {
        List {
            if workoutSessionManager.state == .running || workoutSessionManager.state == .paused {
                Section {
                    Button(action: togglePauseResume) {
                        Label(
                            workoutSessionManager.state == .paused ? "Reprendre" : "Pause",
                            systemImage: workoutSessionManager.state == .paused ? "play.fill" : "pause.fill"
                        )
                    }
                    .accessibilityIdentifier("workout.pauseResume")
                }
            }

            if let message = healthKitWorkoutCoordinator.message(for: workout.id) {
                Section {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("workout.healthKitStatus")
                }
            }

            ForEach(workout.exercises.sorted(by: { $0.displayOrder < $1.displayOrder }), id: \.id) { exercise in
                exerciseSection(exercise)
            }
        }
    }

    @ViewBuilder
    private func exerciseSection(_ exercise: CompletedExercise) -> some View {
        let sets = exercise.sets.sorted { $0.setNumber < $1.setNumber }
        #if DIAGNOSTIC
        let _ = DebugLog.shared.appendRender("RENDER ex=\(exercise.id.uuidString.prefix(8)) n=\(sets.count) ids=\(sets.map { $0.id.uuidString.prefix(4) }.joined(separator: ","))")
        #endif
        
        Section {
            ForEach(sets, id: \.id) { set in
                ActiveSetRowView(
                    setID: set.id,
                    setNumber: set.setNumber,
                    weight: set.weight,
                    reps: set.reps,
                    exerciseID: exercise.id,
                    onDelete: { deleteSet($0, exerciseID: exercise.id) },
                    onWeightChange: { updateSetWeight($0, weight: $1) },
                    onRepsChange: { updateSetReps($0, reps: $1) }
                )
            }
            Button {
                addSet(to: exercise)
            } label: {
                Label("Ajouter une série", systemImage: "plus")
            }
            Button {
                insertAfterExercise = exercise
                showingAddExercise = true
            } label: {
                Label("Ajouter un exercice", systemImage: "plus.square")
                .accessibilityIdentifier("workout.addExercise")
            }
        } header: {
            HStack {
                Text(exercise.exerciseName)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    exerciseToDeleteID = exercise.id.uuidString
                    exerciseToDeleteName = exercise.exerciseName
                    exerciseToDeleteSetsCount = exercise.sets.count
                    showingDeleteExerciseAlert = true
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(.red)
                        .font(.subheadline)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func startWorkout() {
        MainActor.assumeIsolated {
            do {
                let workout: CompletedWorkout
                if let existingWorkout {
                    workout = try workoutSessionManager.adopt(existingWorkout, in: modelContext)
                } else {
                    workout = try workoutSessionManager.start(from: workoutTemplate, in: modelContext)
                }
                if workoutSessionManager.state == .running {
                    Task { await healthKitWorkoutCoordinator.startIfNeeded(for: workout.id) }
                } else {
                    Task { await healthKitWorkoutCoordinator.refreshState(for: workout.id) }
                }
            } catch {
                BackupIdentityRegistry.shared.report(error)
                sessionErrorMessage = error.localizedDescription
                showingSessionError = true
            }
        }
    }

    private func togglePauseResume() {
        MainActor.assumeIsolated {
            guard let workoutID = completedWorkout?.id else { return }
            do {
                if workoutSessionManager.state == .paused {
                    try workoutSessionManager.resume()
                    Task { await healthKitWorkoutCoordinator.resumeOrStart(for: workoutID) }
                } else {
                    try workoutSessionManager.pause()
                    Task { await healthKitWorkoutCoordinator.pause(for: workoutID) }
                }
            } catch {
                sessionErrorMessage = error.localizedDescription
                showingSessionError = true
            }
        }
    }

    private func addSet(to exercise: CompletedExercise) {
        MainActor.assumeIsolated {
            let nextSetNumber = (exercise.sets.map(\.setNumber).max() ?? 0) + 1
            let newSet = CompletedSet(weight: 0, reps: 0, setNumber: nextSetNumber)
            newSet.exercise = exercise
            do {
                try BackupIdentityRegistry.shared.insertNative(newSet, into: modelContext)
            } catch {
                BackupIdentityRegistry.shared.report(error)
                return
            }
            saveContext()
        }
    }

    private func updateSetWeight(_ setID: UUID, weight: Double) {
        MainActor.assumeIsolated {
            guard let workout = completedWorkout else { return }
            if let exercise = workout.exercises.first(where: { $0.sets.contains(where: { $0.id == setID }) }),
               let set = exercise.sets.first(where: { $0.id == setID }) {
                set.weight = weight
                saveContext()
            }
        }
    }

    private func updateSetReps(_ setID: UUID, reps: Int) {
        MainActor.assumeIsolated {
            guard let workout = completedWorkout else { return }
            if let exercise = workout.exercises.first(where: { $0.sets.contains(where: { $0.id == setID }) }),
               let set = exercise.sets.first(where: { $0.id == setID }) {
                set.reps = reps
                saveContext()
            }
        }
    }

    private func addExerciseAfterCurrent() {
        MainActor.assumeIsolated {
            guard let workout = completedWorkout,
                  let afterExercise = insertAfterExercise,
                  !newExerciseName.trimmingCharacters(in: .whitespaces).isEmpty else { return }

            let sortedExercises = workout.exercises.sorted(by: { $0.displayOrder < $1.displayOrder })
            let newDisplayOrder = afterExercise.displayOrder + 1

            let newExercise = CompletedExercise(
                exerciseName: newExerciseName.trimmingCharacters(in: .whitespaces),
                displayOrder: newDisplayOrder
            )
            newExercise.workout = workout
            do {
                try BackupIdentityRegistry.shared.insertNative(newExercise, into: modelContext)

                for exercise in sortedExercises where exercise.displayOrder >= newDisplayOrder && exercise.id != afterExercise.id {
                    exercise.displayOrder += 1
                }

                for i in 1...newExerciseTargetSets {
                    let newSet = CompletedSet(weight: 0, reps: 0, setNumber: i)
                    newSet.exercise = newExercise
                    try BackupIdentityRegistry.shared.insertNative(newSet, into: modelContext)
                }
            } catch {
                BackupIdentityRegistry.shared.report(error)
                return
            }

            saveContext()
        }
    }

    private func saveContext() {
        MainActor.assumeIsolated {
            #if DIAGNOSTIC
            DebugLog.shared.append("MUTATE saveContext")
            #endif
            do {
                try workoutSessionManager.saveProgress(in: modelContext)
            } catch {
                BackupIdentityRegistry.shared.report(error)
            }
        }
    }

    private func deleteSet(_ setID: UUID, exerciseID: UUID) {
        MainActor.assumeIsolated {
            #if DIAGNOSTIC
            DebugLog.shared.append("MUTATE deleteSet set=\(setID.uuidString.prefix(8)) ex=\(exerciseID.uuidString.prefix(8))")
            #endif
            guard let workout = completedWorkout else { return }
            if let exercise = workout.exercises.first(where: { $0.id == exerciseID }),
               let set = exercise.sets.first(where: { $0.id == setID }) {
                // Capture les séries à renuméroter AVANT de supprimer (évite d'accéder à une relation SwiftData invalide)
                let setsToRenumber = exercise.sets
                    .filter { $0.id != setID }
                    .sorted(by: { $0.setNumber < $1.setNumber })
                
                do {
                    try BackupIdentityRegistry.shared.deleteTracked(set, from: modelContext)
                } catch {
                    BackupIdentityRegistry.shared.report(error)
                    return
                }
                
                // Renuméroter à partir de la liste capturée
                for (index, s) in setsToRenumber.enumerated() {
                    s.setNumber = index + 1
                }
                
                saveContext()
            }
        }
    }

    private func deleteExercise(_ exercise: CompletedExercise) {
        MainActor.assumeIsolated {
            guard let workout = completedWorkout else { return }
            
            // Supprimer l'exercice (les séries en cascade via @Relationship)
            do {
                try BackupIdentityRegistry.shared.deleteTracked(exercise, from: modelContext)
            } catch {
                BackupIdentityRegistry.shared.report(error)
                return
            }
            
            // Réorganiser l'ordre des exercices restants
            let sortedExercises = workout.exercises.sorted(by: { $0.displayOrder < $1.displayOrder })
            for (index, ex) in sortedExercises.enumerated() {
                ex.displayOrder = index
            }
            
            saveContext()
        }
    }

    private func finishWorkout() {
        MainActor.assumeIsolated {
            let workoutID = completedWorkout?.id
            do {
                try workoutSessionManager.finish(in: modelContext)
            } catch {
                finishSaveErrorMessage = "La séance reste ouverte. L’enregistrement a échoué : \(error.localizedDescription)"
                showingFinishSaveError = true
                return
            }

            if let workoutID {
                Task { await healthKitWorkoutCoordinator.finish(for: workoutID) }
            }
            let generator = UINotificationFeedbackGenerator()
            generator.notificationOccurred(.success)
            dismiss()

            // Preserve the automatic backup, but do not include its full-store
            // serialization and file writes in the user-visible finish action.
            Task { @MainActor in
                BackupManager.shared.autoBackup(context: modelContext)
            }
        }
    }

    private func cancelWorkout() {
        MainActor.assumeIsolated {
            let workoutID = completedWorkout?.id
            do {
                try workoutSessionManager.cancel(in: modelContext)
            } catch {
                BackupIdentityRegistry.shared.report(error)
                sessionErrorMessage = error.localizedDescription
                showingSessionError = true
                return
            }
            if let workoutID {
                Task { await healthKitWorkoutCoordinator.cancel(for: workoutID) }
            }
            dismiss()
        }
    }
}
