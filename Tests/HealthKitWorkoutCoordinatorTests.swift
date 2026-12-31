import Foundation
import SwiftData
import XCTest
@testable import Nexora

@MainActor
final class HealthKitWorkoutCoordinatorTests: XCTestCase {
    private final class MemoryLinkStore: HealthKitWorkoutLinkStore {
        var links: [UUID: HealthKitWorkoutLink] = [:]
        var failNextSave = false

        func allLinks() throws -> [HealthKitWorkoutLink] {
            Array(links.values)
        }

        func link(for localWorkoutID: UUID) throws -> HealthKitWorkoutLink? {
            links[localWorkoutID]
        }

        func save(_ link: HealthKitWorkoutLink) throws {
            if failNextSave {
                failNextSave = false
                throw TestError.injectedWrite
            }
            links[link.localWorkoutID] = link
        }

        func remove(localWorkoutID: UUID) throws {
            links.removeValue(forKey: localWorkoutID)
        }
    }

    private final class FakeHealthKitWorkoutClient: HealthKitWorkoutClient {
        var isHealthDataAvailable = true
        var authorizationGranted = true
        var failStart = false
        var failPause = false
        var failResume = false
        var failFinishAfterSaving = false
        var failQuery = false
        var matches: [UUID: [UUID]]

        private(set) var authorizationRequests = 0
        private(set) var startCount = 0
        private(set) var pauseCount = 0
        private(set) var resumeCount = 0
        private(set) var finishCount = 0
        private(set) var discardCount = 0
        private(set) var queryCount = 0
        private var currentLocalWorkoutID: UUID?
        let savedWorkoutID: UUID

        init(matches: [UUID: [UUID]] = [:], savedWorkoutID: UUID = UUID()) {
            self.matches = matches
            self.savedWorkoutID = savedWorkoutID
        }

        func requestWorkoutAuthorization() async throws -> Bool {
            authorizationRequests += 1
            return authorizationGranted
        }

        func startWorkout(localWorkoutID: UUID) async throws {
            startCount += 1
            if failStart { throw TestError.injectedStart }
            currentLocalWorkoutID = localWorkoutID
        }

        func pauseWorkout() throws {
            if failPause { throw TestError.injectedPause }
            pauseCount += 1
        }

        func resumeWorkout() throws {
            if failResume { throw TestError.injectedResume }
            resumeCount += 1
        }

        func finishWorkout() async throws -> UUID {
            finishCount += 1
            guard let currentLocalWorkoutID else { throw TestError.noCurrentWorkout }
            matches[currentLocalWorkoutID] = [savedWorkoutID]
            await Task.yield()
            if failFinishAfterSaving { throw TestError.finishResultUncertain }
            return savedWorkoutID
        }

        func discardWorkout() {
            discardCount += 1
            currentLocalWorkoutID = nil
        }

        func workoutIDs(localWorkoutID: UUID) async throws -> [UUID] {
            queryCount += 1
            if failQuery { throw TestError.injectedQuery }
            return matches[localWorkoutID] ?? []
        }

    }

    private final class LocalSessionSnapshotStore: WorkoutSessionSnapshotStore {
        var snapshot: WorkoutSessionSnapshot?

        func load() throws -> WorkoutSessionSnapshot? { snapshot }
        func save(_ snapshot: WorkoutSessionSnapshot) throws { self.snapshot = snapshot }
        func remove() throws { snapshot = nil }
    }

    private final class LocalSessionDurationStore: WorkoutActiveDurationStore {
        var durations: [UUID: TimeInterval] = [:]

        func duration(for workoutID: UUID) throws -> TimeInterval? {
            durations[workoutID]
        }

        func save(_ duration: TimeInterval?, for workoutID: UUID) throws {
            if let duration {
                durations[workoutID] = duration
            } else {
                durations.removeValue(forKey: workoutID)
            }
        }

        func replaceAll(_ replacement: [UUID: TimeInterval]) throws {
            durations = replacement
        }
    }

    private enum TestError: Error {
        case injectedWrite
        case injectedStart
        case injectedPause
        case injectedResume
        case finishResultUncertain
        case injectedQuery
        case noCurrentWorkout
    }

    private func makeLocalContainer() throws -> ModelContainer {
        let schema = Schema([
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
        ])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        BackupIdentityRegistry.shared.markOperational()
        return container
    }

    func testHealthKitFailureDoesNotPreventLocalStartOrFinish() async throws {
        let container = try makeLocalContainer()
        let context = container.mainContext
        let program = Program(name: "Force")
        let template = WorkoutTemplate(name: "Haut du corps")
        template.program = program
        let exercise = ExerciseTemplate(name: "Développé", targetSets: 2, targetReps: "8", displayOrder: 0)
        exercise.workout = template
        context.insert(program)
        try context.save()

        let manager = WorkoutSessionManager(
            snapshotStore: LocalSessionSnapshotStore(),
            activeDurationStore: LocalSessionDurationStore(),
            monotonicNow: { 10 },
            wallClockNow: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let firstWorkout = try manager.start(from: template, in: context)
        let client = FakeHealthKitWorkoutClient()
        let links = MemoryLinkStore()
        let coordinator = HealthKitWorkoutCoordinator(client: client, linkStore: links)

        client.failStart = true
        await coordinator.startIfNeeded(for: firstWorkout.id)
        XCTAssertEqual(manager.state, .running)
        XCTAssertEqual(manager.activeWorkout?.id, firstWorkout.id)

        try manager.finish(in: context)
        await coordinator.finish(for: firstWorkout.id)
        XCTAssertEqual(manager.state, .finished)
        XCTAssertNotNil(firstWorkout.finishedAt)
        XCTAssertEqual(coordinator.state(for: firstWorkout.id), .interrupted)

        let secondWorkout = try manager.start(from: template, in: context)
        client.failStart = false
        await coordinator.startIfNeeded(for: secondWorkout.id)
        client.failFinishAfterSaving = true
        try manager.finish(in: context)
        await coordinator.finish(for: secondWorkout.id)

        XCTAssertEqual(manager.state, .finished)
        XCTAssertNotNil(secondWorkout.finishedAt)
        guard case .some(.failed(_)) = coordinator.state(for: secondWorkout.id) else {
            XCTFail("HealthKit failure should remain visible without undoing local completion")
            return
        }
        XCTAssertEqual(try links.link(for: secondWorkout.id)?.phase, .finishing)
    }

    func testLifecycleAssociatesByLocalIDAndRepeatedFinishDoesNotDuplicate() async throws {
        let client = FakeHealthKitWorkoutClient()
        let links = MemoryLinkStore()
        let coordinator = HealthKitWorkoutCoordinator(client: client, linkStore: links)
        let localWorkoutID = UUID()

        await coordinator.startIfNeeded(for: localWorkoutID)
        XCTAssertEqual(coordinator.state(for: localWorkoutID), .running)
        XCTAssertEqual(client.startCount, 1)

        await coordinator.pause(for: localWorkoutID)
        XCTAssertEqual(coordinator.state(for: localWorkoutID), .paused)
        XCTAssertEqual(client.pauseCount, 1)

        await coordinator.resumeOrStart(for: localWorkoutID)
        XCTAssertEqual(coordinator.state(for: localWorkoutID), .running)
        XCTAssertEqual(client.resumeCount, 1)

        let firstFinish = Task { @MainActor in await coordinator.finish(for: localWorkoutID) }
        let secondFinish = Task { @MainActor in await coordinator.finish(for: localWorkoutID) }
        await firstFinish.value
        await secondFinish.value
        await coordinator.finish(for: localWorkoutID)

        XCTAssertEqual(coordinator.state(for: localWorkoutID), .saved)
        XCTAssertEqual(client.finishCount, 1)
        XCTAssertEqual(try links.link(for: localWorkoutID)?.healthKitWorkoutID, client.savedWorkoutID)
        XCTAssertEqual(try links.link(for: localWorkoutID)?.phase, .saved)
        await coordinator.startIfNeeded(for: localWorkoutID)
        XCTAssertEqual(client.startCount, 1)
    }

    func testDeniedOrUnavailableHealthKitLeavesNoAssociationAndDoesNotStart() async throws {
        let deniedClient = FakeHealthKitWorkoutClient()
        deniedClient.authorizationGranted = false
        let deniedLinks = MemoryLinkStore()
        let deniedCoordinator = HealthKitWorkoutCoordinator(client: deniedClient, linkStore: deniedLinks)
        let deniedID = UUID()
        await deniedCoordinator.startIfNeeded(for: deniedID)
        XCTAssertEqual(deniedCoordinator.state(for: deniedID), .authorizationDenied)
        XCTAssertEqual(deniedClient.startCount, 0)
        XCTAssertNil(try deniedLinks.link(for: deniedID))

        let unavailableClient = FakeHealthKitWorkoutClient()
        unavailableClient.isHealthDataAvailable = false
        let unavailableCoordinator = HealthKitWorkoutCoordinator(
            client: unavailableClient,
            linkStore: MemoryLinkStore()
        )
        let unavailableID = UUID()
        await unavailableCoordinator.startIfNeeded(for: unavailableID)
        XCTAssertEqual(unavailableCoordinator.state(for: unavailableID), .unavailable)
        XCTAssertEqual(unavailableClient.authorizationRequests, 0)
        XCTAssertEqual(unavailableClient.startCount, 0)

        let failingLinks = MemoryLinkStore()
        failingLinks.failNextSave = true
        let failingClient = FakeHealthKitWorkoutClient()
        let failingCoordinator = HealthKitWorkoutCoordinator(client: failingClient, linkStore: failingLinks)
        let failingID = UUID()
        await failingCoordinator.startIfNeeded(for: failingID)
        XCTAssertEqual(failingClient.startCount, 0)
        XCTAssertNil(try failingLinks.link(for: failingID))
        XCTAssertNotNil(failingCoordinator.state(for: failingID))
    }

    func testStartPauseAndResumeFailuresKeepTheDurableLinkUnresolved() async throws {
        let client = FakeHealthKitWorkoutClient()
        let links = MemoryLinkStore()
        let coordinator = HealthKitWorkoutCoordinator(client: client, linkStore: links)
        let failedStartID = UUID()

        client.failStart = true
        await coordinator.startIfNeeded(for: failedStartID)
        guard case .some(.failed(_)) = coordinator.state(for: failedStartID) else {
            XCTFail("HealthKit start failure should remain visible")
            return
        }
        XCTAssertEqual(try links.link(for: failedStartID)?.phase, .starting)

        client.failStart = false
        let localWorkoutID = UUID()
        await coordinator.startIfNeeded(for: localWorkoutID)
        client.failPause = true
        await coordinator.pause(for: localWorkoutID)
        XCTAssertEqual(try links.link(for: localWorkoutID)?.phase, .running)
        XCTAssertEqual(client.discardCount, 0)

        client.failPause = false
        await coordinator.pause(for: localWorkoutID)
        client.failResume = true
        await coordinator.resumeOrStart(for: localWorkoutID)
        XCTAssertEqual(try links.link(for: localWorkoutID)?.phase, .paused)
    }

    func testUncertainFinishIsRecoveredByMetadataWithoutFinishingTwice() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("healthkit-links.json")
        let localWorkoutID = UUID()
        let savedWorkoutID = UUID()
        let firstClient = FakeHealthKitWorkoutClient(savedWorkoutID: savedWorkoutID)
        let firstStore = FileHealthKitWorkoutLinkStore(fileURL: fileURL)
        let firstCoordinator = HealthKitWorkoutCoordinator(client: firstClient, linkStore: firstStore)
        await firstCoordinator.startIfNeeded(for: localWorkoutID)

        firstClient.failFinishAfterSaving = true
        await firstCoordinator.finish(for: localWorkoutID)
        XCTAssertEqual(try firstStore.link(for: localWorkoutID)?.phase, .finishing)
        XCTAssertEqual(firstClient.finishCount, 1)

        let reopenedClient = FakeHealthKitWorkoutClient(
            matches: [localWorkoutID: [savedWorkoutID]],
            savedWorkoutID: savedWorkoutID
        )
        let reopenedStore = FileHealthKitWorkoutLinkStore(fileURL: fileURL)
        let reopenedCoordinator = HealthKitWorkoutCoordinator(client: reopenedClient, linkStore: reopenedStore)
        await reopenedCoordinator.recoverPendingWorkouts()
        XCTAssertEqual(reopenedCoordinator.state(for: localWorkoutID), .saved)
        XCTAssertEqual(try reopenedStore.link(for: localWorkoutID)?.healthKitWorkoutID, savedWorkoutID)
        await reopenedCoordinator.finish(for: localWorkoutID)
        XCTAssertEqual(reopenedClient.finishCount, 0)
    }

    func testRecoveryReadFailureKeepsTheFinishingMarkerForRetry() async throws {
        let localWorkoutID = UUID()
        let healthKitWorkoutID = UUID()
        let links = MemoryLinkStore()
        try links.save(
            HealthKitWorkoutLink(
                localWorkoutID: localWorkoutID,
                phase: .finishing
            )
        )
        let client = FakeHealthKitWorkoutClient(
            matches: [localWorkoutID: [healthKitWorkoutID]]
        )
        client.failQuery = true
        let coordinator = HealthKitWorkoutCoordinator(client: client, linkStore: links)

        await coordinator.recoverPendingWorkouts()
        guard case .some(.failed(_)) = coordinator.state(for: localWorkoutID) else {
            XCTFail("Recovery read failures should remain visible")
            return
        }
        XCTAssertEqual(try links.link(for: localWorkoutID)?.phase, .finishing)

        client.failQuery = false
        await coordinator.recoverPendingWorkouts()
        XCTAssertEqual(coordinator.state(for: localWorkoutID), .saved)
        XCTAssertEqual(try links.link(for: localWorkoutID)?.healthKitWorkoutID, healthKitWorkoutID)
        XCTAssertEqual(client.finishCount, 0)
    }

    func testDuplicateHealthKitSamplesAreNotLinkedArbitrarily() async throws {
        let localWorkoutID = UUID()
        let firstHealthKitID = UUID()
        let secondHealthKitID = UUID()
        let links = MemoryLinkStore()
        try links.save(
            HealthKitWorkoutLink(
                localWorkoutID: localWorkoutID,
                phase: .finishing
            )
        )
        let client = FakeHealthKitWorkoutClient(
            matches: [localWorkoutID: [firstHealthKitID, secondHealthKitID]]
        )
        let coordinator = HealthKitWorkoutCoordinator(client: client, linkStore: links)

        await coordinator.recoverPendingWorkouts()

        guard case .some(.failed(_)) = coordinator.state(for: localWorkoutID) else {
            XCTFail("Multiple HealthKit matches must remain unresolved")
            return
        }
        XCTAssertNil(try links.link(for: localWorkoutID)?.healthKitWorkoutID)
        XCTAssertEqual(try links.link(for: localWorkoutID)?.phase, .finishing)
        XCTAssertEqual(client.finishCount, 0)
    }

    func testInterruptedActiveSessionIsNotStartedAgainAfterRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("healthkit-links.json")
        let localWorkoutID = UUID()
        let firstClient = FakeHealthKitWorkoutClient()
        let firstCoordinator = HealthKitWorkoutCoordinator(
            client: firstClient,
            linkStore: FileHealthKitWorkoutLinkStore(fileURL: fileURL)
        )
        await firstCoordinator.startIfNeeded(for: localWorkoutID)
        XCTAssertEqual(try FileHealthKitWorkoutLinkStore(fileURL: fileURL).link(for: localWorkoutID)?.phase, .running)

        let reopenedClient = FakeHealthKitWorkoutClient()
        let reopenedCoordinator = HealthKitWorkoutCoordinator(
            client: reopenedClient,
            linkStore: FileHealthKitWorkoutLinkStore(fileURL: fileURL)
        )
        await reopenedCoordinator.recoverPendingWorkouts()
        await reopenedCoordinator.recoverPendingWorkouts()
        await reopenedCoordinator.startIfNeeded(for: localWorkoutID)
        await reopenedCoordinator.resumeOrStart(for: localWorkoutID)

        XCTAssertEqual(reopenedCoordinator.state(for: localWorkoutID), .interrupted)
        XCTAssertEqual(reopenedClient.startCount, 0)
        XCTAssertEqual(reopenedClient.queryCount, 2)
        XCTAssertEqual(try FileHealthKitWorkoutLinkStore(fileURL: fileURL).link(for: localWorkoutID)?.phase, .interrupted)
    }

    func testCancelDiscardsOnlyTheHealthKitSessionAndRemovesItsAssociation() async throws {
        let client = FakeHealthKitWorkoutClient()
        let links = MemoryLinkStore()
        let coordinator = HealthKitWorkoutCoordinator(client: client, linkStore: links)
        let localWorkoutID = UUID()
        await coordinator.startIfNeeded(for: localWorkoutID)

        await coordinator.cancel(for: localWorkoutID)

        XCTAssertEqual(client.discardCount, 1)
        XCTAssertNil(try links.link(for: localWorkoutID))
        XCTAssertNil(coordinator.state(for: localWorkoutID))
    }

    func testLinkStoreSurvivesRecreationAndRetainsExactWorkoutUUIDPair() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("healthkit-links.json")
        let localWorkoutID = UUID()
        let healthKitWorkoutID = UUID()
        let link = HealthKitWorkoutLink(
            localWorkoutID: localWorkoutID,
            healthKitWorkoutID: healthKitWorkoutID,
            phase: .saved,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        try FileHealthKitWorkoutLinkStore(fileURL: fileURL).save(link)
        let reopened = FileHealthKitWorkoutLinkStore(fileURL: fileURL)
        XCTAssertEqual(try reopened.link(for: localWorkoutID), link)
        XCTAssertEqual(try reopened.allLinks(), [link])
    }
}
