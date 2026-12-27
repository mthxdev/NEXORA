import SwiftUI
import SwiftData
import UIKit
import Darwin

struct ActiveWorkoutView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    let workoutTemplate: WorkoutTemplate
    let existingWorkout: CompletedWorkout?

    @State private var completedWorkout: CompletedWorkout?
    @State private var showingCancelAlert = false
    @State private var showingFinishSaveError = false
    @State private var finishSaveErrorMessage = "La séance reste ouverte. Vous pouvez réessayer."
    @State private var isFinalizingWorkout = false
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
                }
            }
            .alert("Impossible d’enregistrer la séance", isPresented: $showingFinishSaveError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(finishSaveErrorMessage)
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

    @MainActor
    private func getPreviousExercise(name: String) -> CompletedExercise? {
        let descriptor = FetchDescriptor<CompletedWorkout>(sortBy: [SortDescriptor(\.date, order: .reverse)])
        let allWorkouts = (try? modelContext.fetch(descriptor)) ?? []
        
        for w in allWorkouts {
            if let ex = w.exercises.first(where: { $0.exerciseName == name }) {
                return ex
            }
        }
        return nil
    }

    private func startWorkout() {
        MainActor.assumeIsolated {
            guard completedWorkout == nil else { return }

            if let existingWorkout {
                completedWorkout = existingWorkout
                return
            }

            let newCompletedWorkout = CompletedWorkout(
                programName: workoutTemplate.program?.name ?? "Sans programme",
                workoutName: workoutTemplate.name
            )
            do {
                try BackupIdentityRegistry.shared.insertNative(newCompletedWorkout, into: modelContext)

                let sortedTemplates = workoutTemplate.exercises.sorted(by: { $0.displayOrder < $1.displayOrder })

                for (index, exTemplate) in sortedTemplates.enumerated() {
                    let compEx = CompletedExercise(exerciseName: exTemplate.name, displayOrder: index)
                    compEx.workout = newCompletedWorkout
                    try BackupIdentityRegistry.shared.insertNative(compEx, into: modelContext)

                    let previousEx = getPreviousExercise(name: exTemplate.name)

                    for i in 1...exTemplate.targetSets {
                        let prevSet = previousEx?.sets.first(where: { $0.setNumber == i })
                        let weight = prevSet?.weight ?? 0
                        let reps = prevSet?.reps ?? 0

                        let compSet = CompletedSet(weight: weight, reps: reps, setNumber: i)
                        compSet.exercise = compEx
                        try BackupIdentityRegistry.shared.insertNative(compSet, into: modelContext)
                    }
                }
            } catch {
                BackupIdentityRegistry.shared.report(error)
                return
            }

            completedWorkout = newCompletedWorkout
            saveContext()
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
                try BackupIdentityRegistry.shared.ensureOperational()
                try modelContext.save()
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
            guard !isFinalizingWorkout, let completedWorkout else { return }
            isFinalizingWorkout = true
            let previousFinishedAt = completedWorkout.finishedAt
            completedWorkout.finishedAt = Date()

            do {
                try BackupIdentityRegistry.shared.ensureOperational()
                try modelContext.save()
            } catch {
                // SwiftData keeps a failed mutation in the shared context.
                // Restore this field so a later unrelated save cannot finish
                // the workout after the user was told it remains open.
                completedWorkout.finishedAt = previousFinishedAt
                isFinalizingWorkout = false
                finishSaveErrorMessage = "La séance reste ouverte. L’enregistrement a échoué : \(error.localizedDescription)"
                showingFinishSaveError = true
                return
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
            if let completedWorkout {
                do {
                    try BackupIdentityRegistry.shared.deleteTracked(completedWorkout, from: modelContext)
                } catch {
                    BackupIdentityRegistry.shared.report(error)
                    return
                }
                saveContext()
            }
            dismiss()
        }
    }
}
