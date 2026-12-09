// PROCEDURAL: Verifies timing and journey state with controlled inputs.

@testable import AirBorder
import RealityKit
import SwiftUI
import XCTest

// PROCEDURAL: Seeded gate events reproduce the same randomized sequence.
private struct GateTestRandom: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        return value ^ (value >> 31)
    }
}

@MainActor
final class VoiceSceneTests: XCTestCase {
    func testPermissionSheetPreservesPreparationAndBackgroundCancelsIt() async {
        let voice = RouteVoiceSession()
        voice.start { .init(gate: "105", instruction: "Turn left") }
        XCTAssertEqual(voice.state, .preparing)
        voice.sceneChanged(to: .inactive)
        XCTAssertEqual(voice.state, .preparing, "A system permission sheet can temporarily deactivate the scene")
        voice.sceneChanged(to: .background)
        XCTAssertEqual(voice.state, .idle)
        voice.sceneChanged(to: .active)
        await Task.yield()
        XCTAssertEqual(voice.state, .idle, "Returning from the background requires a new Talk action")
    }

    func testTalkCannotStartAwayFromTheActiveScene() {
        let voice = RouteVoiceSession()
        for phase in [ScenePhase.inactive, .background] {
            voice.sceneChanged(to: phase)
            voice.start { .init(gate: "105", instruction: "Turn left") }
            XCTAssertEqual(voice.state, .idle)
            voice.sceneChanged(to: .active)
            XCTAssertEqual(voice.state, .idle)
        }
    }
}

final class RoutePreviewTests: XCTestCase {
    private func walk() -> OfficialGateWalkState {
        let points: [TerminalReading.Point] = [.init(x: 0.1, y: 0.5), .init(x: 0.5, y: 0.5), .init(x: 0.5, y: 0.3)]
        let path = OfficialGateWalkPath(frameID: OfficialGateWalkPath.gateWing,
                                        destination: "t3-departure-gate-105", points: points, revision: 1)
        var state = OfficialGateWalkState(path: path)
        state.receive(TerminalReading(point: points[0], level: 3, floorConfirmed: true,
                                      matchedNodeID: "t3-departure-concourse", source: "externalSignalReplay",
                                      headingDegrees: 90, mapFrameID: path.frameID, sequence: 1, routeRevision: 1))
        return state
    }

    func testPlaybackInterpolatesWithoutChangingTheActualWalkAndCannotFinishCheckpoints() throws {
        let actual = walk()
        let snapshot = actual
        var preview = try XCTUnwrap(RoutePreview(walk: actual))
        preview.advance(seconds: preview.duration * 0.3)
        XCTAssertNotEqual(preview.reading.point, actual.confirmed?.point)
        XCTAssertEqual(preview.reading.source, "routePreview")
        XCTAssertEqual(actual, snapshot)
        preview.advance(seconds: 100)
        XCTAssertTrue(preview.finished)
        XCTAssertFalse(preview.isPlaying)
        XCTAssertNil(preview.guidance(gate: "105").checkpoint)
        XCTAssertFalse(preview.guidance(gate: "105").canFinish)
        XCTAssertEqual(actual, snapshot)
    }

    func testPauseRestartAndHeadingAtACorner() throws {
        var preview = try XCTUnwrap(RoutePreview(walk: walk()))
        let origin = preview.reading.point
        preview.advance(seconds: 2)
        preview.togglePlayback()
        let paused = preview.reading
        preview.advance(seconds: 2)
        XCTAssertEqual(preview.reading, paused)
        preview.togglePlayback()
        preview.advance(seconds: preview.duration * 0.85)
        XCTAssertEqual(try XCTUnwrap(preview.reading.headingDegrees), 0, accuracy: 0.01)
        preview.restart()
        XCTAssertEqual(preview.reading.point, origin)
        XCTAssertTrue(preview.isPlaying)
        XCTAssertEqual(preview.progress, 0)
    }

    func testChangedRouteInvalidatesThePreviewContextButCrowdRefreshDoesNot() throws {
        let actual = walk()
        let preview = try XCTUnwrap(RoutePreview(walk: actual))
        var path = actual.path
        path.crowdReport = .init(start: path.points[0], end: path.points[1], reportedAt: 1, delayMinutes: 3)
        XCTAssertEqual(preview.context, RoutePreview.Context(path))
        path.revision = 2
        XCTAssertNotEqual(preview.context, RoutePreview.Context(path))
    }

    func testUnavailablePositionDoesNotOfferAPreview() {
        var actual = walk()
        actual.receive(nil)
        XCTAssertNil(RoutePreview(walk: actual))
    }

    @MainActor
    func testPreviewCannotChangeSavedStopsCheckpointConfirmationsOrRouteStep() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let store = JourneyStore(walkingData: FixedWalkingData(kmh: 5.6), defaults: defaults, reset: true)
        store.confirmStep("security")
        store.skipStep("passport")
        store.add(.cafe)
        let stops = store.plan.stops
        let checklist = store.checklist
        let step = store.routeStep
        let revision = store.gateAssignmentRevision
        var preview: RoutePreview? = try XCTUnwrap(RoutePreview(walk: walk()))
        preview?.advance(seconds: 100)
        preview?.restart()
        preview = nil // Exit simply discards the viewing cursor.
        XCTAssertEqual(store.plan.stops, stops)
        XCTAssertEqual(store.checklist, checklist)
        XCTAssertEqual(store.routeStep, step)
        XCTAssertEqual(store.gateAssignmentRevision, revision)
    }
}

final class TerminalReplayStateTests: XCTestCase {
    private func reading(point: TerminalReading.Point? = .init(x: 0.46, y: 0.72), level: Int? = 3,
                         confirmed: Bool = true, node: String? = "t3-elevator-north",
                         source: String = "externalSignalReplay") -> TerminalReading {
        TerminalReading(point: point, level: level, floorConfirmed: confirmed, matchedNodeID: node, source: source)
    }

    func testUnconfirmedFloorRetainsTheLastConfirmedThreeFloorPositionAndHoldsControls() {
        var state = TerminalReplayState()
        let threeFloor = reading()
        state.receive(threeFloor)
        state.receive(reading(point: .init(x: 0.65, y: 0.55), level: 4, confirmed: false,
                              node: "t3-gates-center"))

        XCTAssertEqual(state.confirmed, threeFloor)
        XCTAssertTrue(state.awaitingFloor)
        XCTAssertTrue(state.hasConnection)
    }

    func testConfirmedFourFloorReadingsAdvanceTheVisiblePoseWithoutChangingTheRouteStep() {
        var state = TerminalReplayState()
        let firstFourFloor = reading(point: .init(x: 0.65, y: 0.55), level: 4, node: "t3-gates-center")
        let secondFourFloor = reading(point: .init(x: 0.74, y: 0.48), level: 4, node: "t3-gates-center")

        state.receive(firstFourFloor)
        state.receive(secondFourFloor)

        XCTAssertEqual(state.confirmed, secondFourFloor)
        XCTAssertFalse(state.awaitingFloor)
        XCTAssertTrue(state.hasConnection)
    }

    func testUnsupportedOrWrongSourceReadingsCannotReplaceConfirmedPosition() {
        var state = TerminalReplayState()
        let accepted = reading()
        state.receive(accepted)
        state.receive(reading(node: "gate-105", source: "untrusted"))
        state.receive(reading(level: 4, node: "not-a-route-node"))

        XCTAssertEqual(state.confirmed, accepted)
        XCTAssertFalse(state.awaitingFloor)
    }

    func testDeckReplayRequiresClearanceEvenWhenFloorAndCoordinatesMatch() {
        var state = TerminalReplayState(route: .observationDeck)
        let checkpoint = reading(level: 3, node: "t3-return-security")
        var airside = reading(level: 3, node: "t3-after-security")
        state.receive(checkpoint)
        state.receive(airside)
        XCTAssertEqual(state.confirmed, checkpoint)
        XCTAssertTrue(state.awaitingCheckpoint)
        airside.clearanceConfirmed = true
        state.receive(airside)
        XCTAssertEqual(state.confirmed, airside)
        XCTAssertFalse(state.awaitingCheckpoint)
        state.receive(checkpoint)
        XCTAssertEqual(state.confirmed?.landmark?.location, "T3 · 3F · Landside")
    }

    func testQueueWaitIsIndependentOfPedestriansAndEndsAfterClearance() {
        var state = TerminalReplayState(route: .observationDeck)
        var checkpoint = reading(level: 3, node: "t3-return-security")
        let walker = DriverPedestrian(id: 0, x: 0.6, z: -4, headingDegrees: 0, stride: 0)
        checkpoint.securityQueue = .init(additionalWaitMinutes: 0, pedestrians: [walker])
        state.receive(checkpoint)
        let position = state.confirmed
        XCTAssertEqual(state.securityQueue?.additionalWaitMinutes, 0)
        XCTAssertEqual(state.securityQueue?.scenePedestrians.count, 1)

        checkpoint.securityQueue = .init(additionalWaitMinutes: 12, pedestrians: [])
        state.receive(checkpoint)
        XCTAssertEqual(state.securityQueue?.additionalWaitMinutes, 12, "The wait comes from the report")
        XCTAssertEqual(state.confirmed, position)
        XCTAssertEqual(state.guidance.instruction, "Go through security")

        var airside = reading(level: 3, node: "t3-after-security")
        airside.securityQueue = checkpoint.securityQueue
        state.receive(airside)
        XCTAssertEqual(state.securityQueue?.additionalWaitMinutes, 12)
        XCTAssertTrue(state.awaitingCheckpoint)
        airside.clearanceConfirmed = true
        state.receive(airside)
        XCTAssertNil(state.securityQueue, "A live report remains irrelevant once screening is complete")
        XCTAssertEqual(state.guidance.instruction, "Gate 105 ahead")

        var direct = TerminalReplayState()
        var gateReading = reading()
        gateReading.securityQueue = checkpoint.securityQueue
        direct.receive(gateReading)
        XCTAssertNil(direct.securityQueue)
    }

    func testFacilityQueuesFollowTheirRouteAndConfirmedCheckpoint() {
        let reports = [
            DriverFacilityQueue(kind: .lounge, additionalWaitMinutes: 8, pedestrians: []),
            DriverFacilityQueue(kind: .immigration, additionalWaitMinutes: 18, pedestrians: []),
            DriverFacilityQueue(kind: .customs, additionalWaitMinutes: 6, pedestrians: [])
        ]
        func observation(_ node: String, level: Int, clearance: Bool? = nil) -> TerminalReading {
            var result = reading(level: level, node: node)
            result.clearanceConfirmed = clearance
            result.facilityQueues = reports
            return result
        }

        var lounge = TerminalReplayState(route: .lounge)
        lounge.receive(observation("t3-lounge-entrance", level: 4))
        XCTAssertEqual(lounge.facilityQueue?.kind, .lounge)
        XCTAssertEqual(lounge.facilityQueue?.additionalWaitMinutes, 8)
        XCTAssertFalse(lounge.cameraRestricted)
        lounge.receive(observation("gate-105", level: 4))
        XCTAssertNil(lounge.facilityQueue)
        XCTAssertFalse(lounge.cameraRestricted)

        var unrelated = TerminalReplayState(route: .gate)
        unrelated.receive(observation("t3-lounge-entrance", level: 4))
        XCTAssertNil(unrelated.facilityQueue)
        unrelated.receive(observation("gate-105", level: 4))
        XCTAssertNil(unrelated.facilityQueue)

        var arrivals = TerminalReplayState(route: .arrivals)
        arrivals.receive(observation("t3-arrivals-immigration", level: 2))
        XCTAssertTrue(arrivals.cameraRestricted)
        XCTAssertEqual(arrivals.facilityQueue?.kind, .immigration)
        XCTAssertEqual(arrivals.facilityQueue?.additionalWaitMinutes, 18)
        arrivals.receive(observation("t3-arrivals-baggage", level: 2, clearance: false))
        XCTAssertTrue(arrivals.awaitingCheckpoint)
        XCTAssertTrue(arrivals.cameraRestricted)
        XCTAssertEqual(arrivals.confirmed?.landmark, .immigration)
        XCTAssertEqual(arrivals.facilityQueue?.additionalWaitMinutes, 18)
        arrivals.receive(observation("t3-arrivals-baggage", level: 2, clearance: true))
        XCTAssertFalse(arrivals.awaitingCheckpoint)
        XCTAssertTrue(arrivals.cameraRestricted)
        XCTAssertNil(arrivals.facilityQueue)
        arrivals.receive(observation("t3-arrivals-customs", level: 2))
        XCTAssertTrue(arrivals.cameraRestricted)
        XCTAssertEqual(arrivals.facilityQueue?.kind, .customs)
        XCTAssertEqual(arrivals.facilityQueue?.additionalWaitMinutes, 6)
        arrivals.receive(observation("t3-arrivals-exit", level: 2, clearance: false))
        XCTAssertTrue(arrivals.awaitingCheckpoint)
        XCTAssertTrue(arrivals.cameraRestricted)
        XCTAssertEqual(arrivals.confirmed?.landmark, .customs)
        XCTAssertEqual(arrivals.facilityQueue?.additionalWaitMinutes, 6)
        arrivals.receive(observation("t3-arrivals-exit", level: 2, clearance: true))
        XCTAssertFalse(arrivals.awaitingCheckpoint)
        XCTAssertFalse(arrivals.cameraRestricted)
        XCTAssertNil(arrivals.facilityQueue)
    }

    func testCameraRestrictionEndsOnlyAfterSecurityClearance() {
        var state = TerminalReplayState(route: .observationDeck)
        state.receive(reading(level: 3, node: "t3-return-security"))
        XCTAssertTrue(state.cameraRestricted)
        var airside = reading(level: 3, node: "t3-after-security")
        airside.clearanceConfirmed = false
        state.receive(airside)
        XCTAssertTrue(state.awaitingCheckpoint)
        XCTAssertTrue(state.cameraRestricted)
        airside.clearanceConfirmed = true
        state.receive(airside)
        XCTAssertFalse(state.awaitingCheckpoint)
        XCTAssertFalse(state.cameraRestricted)
    }

    func testFacilityQueueRejectsInvalidOrAmbiguousReports() {
        var state = TerminalReplayState(route: .lounge)
        var entrance = reading(level: 4, node: "t3-lounge-entrance")
        entrance.facilityQueues = [.init(kind: .lounge, additionalWaitMinutes: -1, pedestrians: [])]
        state.receive(entrance)
        XCTAssertNil(state.facilityQueue)
        entrance.facilityQueues = [.init(kind: .lounge, additionalWaitMinutes: 8, pedestrians: []),
                                   .init(kind: .lounge, additionalWaitMinutes: 9, pedestrians: [])]
        state.receive(entrance)
        XCTAssertNil(state.facilityQueue)
    }

    func testFullShuttleOnlyHoldsThatBoardingStep() {
        var deck = TerminalReplayState(route: .observationDeck)
        var atStop = reading(level: 1, node: "t3-shuttle-stop-0")
        atStop.shuttleFull = true
        deck.receive(atStop)
        XCTAssertTrue(deck.awaitingShuttle)
        var boarding = reading(level: 1, node: "shuttle-to-t2")
        boarding.shuttleFull = true
        deck.receive(boarding)
        XCTAssertEqual(deck.confirmed, atStop)
        boarding.shuttleFull = false
        deck.receive(boarding)
        XCTAssertEqual(deck.confirmed, boarding)
        XCTAssertFalse(deck.awaitingShuttle)

        var gateRoute = TerminalReplayState()
        var gateReading = reading()
        gateReading.shuttleFull = true
        gateRoute.receive(gateReading)
        XCTAssertEqual(gateRoute.confirmed, gateReading)
        XCTAssertFalse(gateRoute.awaitingShuttle)
    }

    func testLiftOutageKeepsTheLastConfirmedPosition() {
        var state = TerminalReplayState()
        var lift = reading()
        lift.liftAvailable = false
        state.receive(lift)
        XCTAssertTrue(state.awaitingLift)
        var upper = reading(level: 4, node: "t3-gates-center")
        upper.liftAvailable = false
        state.receive(upper)
        XCTAssertEqual(state.confirmed, lift)
        upper.liftAvailable = true
        state.receive(upper)
        XCTAssertEqual(state.confirmed, upper)
        XCTAssertFalse(state.awaitingLift)
    }

    func testOfficialWalkRejectsOldAndConflictingReadingsAndKeepsItsPosition() {
        let frame = "hnd-t3-3f-gate-wing"
        let start = TerminalReading.Point(x: 0.2, y: 0.5)
        let end = TerminalReading.Point(x: 0.3, y: 0.5)
        let path = OfficialGateWalkPath(frameID: frame, destination: "t3-departure-gate-108a",
                                        points: [start, end], revision: 1)
        var walk = OfficialGateWalkState(path: path)
        var first = reading(point: start)
        first.mapFrameID = frame
        first.sequence = 4
        first.routeRevision = 1
        walk.receive(first)
        XCTAssertEqual(walk.index, 0)
        XCTAssertTrue(walk.positionAvailable)
        var conflict = TerminalReading(point: end, level: 3, floorConfirmed: true, matchedNodeID: nil,
                                   source: "externalSignalReplay", mapFrameID: frame, sequence: 4, routeRevision: 1)
        walk.receive(conflict)
        XCTAssertFalse(walk.positionAvailable)
        XCTAssertEqual(walk.confirmed, first)
        conflict.sequence = 5
        walk.receive(conflict)
        XCTAssertTrue(walk.atGate)
        walk.receive(first)
        XCTAssertFalse(walk.positionAvailable)
        XCTAssertEqual(walk.confirmed, conflict)
        XCTAssertFalse(walk.atGate)
    }

    func testCafeLandmarkIssueHoldsAtTheLastPositionAndAcceptsTheNextConfirmedReading() {
        let frame = OfficialGateWalkPath.cafeConcourse
        let start = TerminalReading.Point(x: 0.03, y: 0.5)
        let cafe = TerminalReading.Point(x: 0.07, y: 0.5)
        let path = OfficialGateWalkPath(frameID: frame, destination: "t3-departure-gate-105",
                                        points: [start, cafe], revision: 1, cafePending: true)
        var walk = OfficialGateWalkState(path: path)
        var entrance = reading(point: cafe)
        entrance.mapFrameID = frame
        entrance.sequence = 8
        entrance.routeRevision = 1
        walk.receive(entrance)
        XCTAssertTrue(walk.atCafe)
        XCTAssertFalse(walk.atGate)

        let wrong = TerminalReading(point: start, level: 3, floorConfirmed: true, matchedNodeID: "wrong-concourse",
                                    source: "externalSignalReplay", mapFrameID: frame, sequence: 9,
                                    routeRevision: 1, landmarkToken: 9)
        walk.receive(wrong)
        XCTAssertEqual(walk.confirmed?.point, cafe)
        XCTAssertEqual(walk.landmarkToken, 9)
        XCTAssertFalse(walk.atCafe)

        entrance.sequence = 10
        walk.receive(entrance)
        XCTAssertTrue(walk.atCafe)
        XCTAssertNil(walk.landmarkToken)
    }

    func testCafeConcourseRerouteKeepsTheLastConfirmedCoordinateAndHeading() {
        let frame = OfficialGateWalkPath.cafeConcourse
        let point = TerminalReading.Point(x: 0.78, y: 0.5)
        let path105 = OfficialGateWalkPath(frameID: frame, destination: "t3-departure-gate-105",
                                           points: [point, .init(x: 0.95, y: 0.5)], revision: 1)
        var original = OfficialGateWalkState(path: path105)
        var pose = reading(point: point)
        pose.mapFrameID = frame
        pose.sequence = 20
        pose.routeRevision = 1
        pose.headingDegrees = 90
        original.receive(pose)
        let path108A = OfficialGateWalkPath(frameID: frame, destination: "t3-departure-gate-108a",
                                            points: [point, .init(x: 0.64, y: 0.5)], revision: 2)
        var updated = OfficialGateWalkState(path: path108A, retaining: original)
        XCTAssertEqual(updated.guidance(gate: "108A").position, pose)
        pose.sequence = 21
        pose.routeRevision = 2
        updated.receive(pose)
        XCTAssertEqual(updated.guidance(gate: "108A").position?.point, original.confirmed?.point)
        XCTAssertEqual(updated.guidance(gate: "108A").position?.headingDegrees, original.confirmed?.headingDegrees)
        XCTAssertTrue(updated.shouldTurnBack)
    }

    func testCrowdDelayUsesOnlyTheRemainingOverlapWithTheReportedStrip() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let stripStart = TerminalReading.Point(x: 0.2, y: 0.5)
        let stripEnd = TerminalReading.Point(x: 0.4, y: 0.5)
        let report = OfficialGateWalkPath.CrowdReport(start: stripStart, end: stripEnd,
                                                     reportedAt: now.timeIntervalSince1970, delayMinutes: 3)
        let direct: [TerminalReading.Point] = [.init(x: 0.1, y: 0.5), .init(x: 0.3, y: 0.5),
                                               .init(x: 0.5, y: 0.5), .init(x: 0.7, y: 0.5)]
        let overlap = try XCTUnwrap(WalkCrowdImpact(report: report, remaining: direct[...], now: now))
        XCTAssertEqual(overlap.delayMinutes, 3, "The estimate applies once across the whole strip")
        XCTAssertEqual(overlap.segments.first?.start, stripStart)
        XCTAssertEqual(overlap.segments.last?.end, stripEnd)
        XCTAssertEqual(WalkCrowdImpact(report: report, remaining: direct[1...], now: now)?.segments.first?.start, direct[1])
        XCTAssertNil(WalkCrowdImpact(report: report, remaining: direct[2...], now: now))

        let bypass: [TerminalReading.Point] = [direct[0], stripStart, .init(x: 0.2, y: 0.44),
                                               .init(x: 0.4, y: 0.44), stripEnd, direct[3]]
        XCTAssertNil(WalkCrowdImpact(report: report, remaining: bypass[...], now: now))
        let expired = try XCTUnwrap(WalkCrowdImpact(report: report, remaining: direct[...], now: now + 300))
        XCTAssertNil(expired.delayMinutes)
        XCTAssertNil(WalkCrowdImpact(report: report, remaining: bypass[...], now: now + 300))
    }

    func testBlockedJunctionUsesFacingDirectionAndRetainsTheAcceptedPose() {
        let frame = OfficialGateWalkPath.gateWing
        let west = TerminalReading.Point(x: 0.2, y: 0.5)
        let east = TerminalReading.Point(x: 0.4, y: 0.5)
        let north = TerminalReading.Point(x: 0.2, y: 0.44)
        let junction = OfficialGateWalkPath.Junction(start: west, end: east)
        let direct = OfficialGateWalkPath(frameID: frame, destination: "t3-departure-gate-105",
                                         points: [west, east], revision: 1, junction: junction)
        var before = OfficialGateWalkState(path: direct)
        var pose = reading(point: west)
        pose.mapFrameID = frame
        pose.sequence = 4
        pose.routeRevision = 1
        pose.headingDegrees = 90
        before.receive(pose)

        let blocked = OfficialGateWalkPath(frameID: frame, destination: direct.destination,
                                          points: [west, north, east], revision: 2, junction: junction, closure: .detour)
        var after = OfficialGateWalkState(path: blocked, retaining: before)
        pose.routeRevision = 2
        pose.sequence = 5
        after.receive(pose)
        XCTAssertTrue(after.showsClosure)
        XCTAssertEqual(after.guidance(gate: "105").turn, .left)
        XCTAssertEqual(after.guidance(gate: "105").instruction, "Turn left onto the side passage")
        XCTAssertEqual(after.confirmed?.point, before.confirmed?.point)
        XCTAssertEqual(after.confirmed?.headingDegrees, before.confirmed?.headingDegrees)

        pose.headingDegrees = -90
        pose.sequence = 6
        after.receive(pose)
        XCTAssertEqual(after.guidance(gate: "105").turn, .right)
    }

    func testSidePassageRenderKeepsTheEntryThenSeparatesTheTwoAisles() {
        let west = GateWingSidePassage.west
        let east = GateWingSidePassage.east
        let middle = (west + east) / 2
        let entry = HanedaReplayScene.gateWing.cameraPose(.init(x: west, y: 0.5), headingDegrees: 90)
        let turning = HanedaReplayScene.gateWing.cameraPose(.init(x: west, y: 0.47), headingDegrees: 45)
        let side = HanedaReplayScene.gateWing.cameraPose(.init(x: middle, y: 0.44), headingDegrees: 90)
        let main = HanedaReplayScene.gateWing.cameraPose(.init(x: middle, y: 0.5), headingDegrees: 90)
        XCTAssertEqual(entry.translation.x, 0, accuracy: 0.001)
        XCTAssertEqual(entry.translation.z, turning.translation.z, accuracy: 0.001)
        XCTAssertNotEqual(entry.rotation.vector, turning.rotation.vector)
        XCTAssertGreaterThan(main.translation.x - GateWingSidePassage.dividerX, 0.5)
        XCTAssertGreaterThan(GateWingSidePassage.dividerX - side.translation.x, 1)
        XCTAssertLessThan(side.translation.z, entry.translation.z)
        XCTAssertEqual(GateWingSidePassage.depth(0.85), 3 - 0.85 * 20, accuracy: 0.001)
    }

    func testVoiceFollowUpReadsTheNewGateAndPreservesAnUncertainPosition() {
        var voice = RouteVoiceConversation()
        let initial = RouteVoiceConversation.Guidance(gate: "105", instruction: "Follow the concourse")
        let change = RouteVoiceConversation.Guidance(gate: "108A", instruction: "Position unavailable")
        XCTAssertEqual(voice.answer("Which gate?", using: initial), "Gate 105.")
        XCTAssertEqual(voice.answer("What about now?", using: change), "Gate 108A.")
        XCTAssertEqual(voice.answer("What's next?", using: change), "Position unavailable")
        XCTAssertEqual(voice.answer("Repeat that", using: change), "Position unavailable")
        XCTAssertEqual(voice.answer("When is dinner?", using: change), "You can ask which gate, or what’s next.")
    }

    func testNewReplayUsesHeadingAndBothPositionAxes() {
        let scene = HanedaReplayScene.deck
        let first = scene.cameraPose(.init(x: 0.1, y: 0.4), headingDegrees: 0)
        let second = scene.cameraPose(.init(x: 0.4, y: 0.6), headingDegrees: 35)
        XCTAssertLessThan(second.translation.z, first.translation.z)
        XCTAssertGreaterThan(second.translation.x, first.translation.x)
        XCTAssertNotEqual(first.rotation.vector, second.rotation.vector)
    }

    @MainActor
    func testHanedaReplayLoadsTheBoxedAssetsWithExpectedAxes() throws {
        for name in ["ReplayShuttle", "ReplayCoach", "ReplayHanedaT2", "ReplayHanedaT3"] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: "usdz"))
            let model = try Entity.load(contentsOf: url)
            let size = model.visualBounds(relativeTo: nil).extents
            XCTAssertTrue(size.x > 0 && size.y > 0 && size.z > 0, name)
            if name == "ReplayShuttle" || name == "ReplayCoach" {
                // A bus stands on Y, with length along X and a smaller width along Z.
                XCTAssertTrue(size.x > size.y && size.y > size.z, name)
            }
        }
        _ = try XCTUnwrap(Bundle.main.url(forResource: "ReplayTerrazzo", withExtension: "jpg"))
    }

    @MainActor
    func testRailReplayLoadsTrainAndTrackAndTurnsInPlace() throws {
        for (name, length) in [("ReplayRailCar", Float(20.5)), ("ReplayRailTrack", Float(6))] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: "usdz"))
            let model = try Entity.load(contentsOf: url)
            XCTAssertEqual(model.visualBounds(relativeTo: nil).extents.z, length, accuracy: 0.1)
        }
        let point = TerminalReading.Point(x: 0.82, y: 0.63)
        let walking = HanedaReplayScene.railPlatform.cameraPose(point, headingDegrees: 13)
        let turned = HanedaReplayScene.railPlatform.cameraPose(point, headingDegrees: 51)
        XCTAssertEqual(walking.translation, turned.translation)
        XCTAssertNotEqual(walking.rotation.vector, turned.rotation.vector)
        XCTAssertTrue(TerminalReplayRoute.naritaRail.includes(.railDestination))
        XCTAssertFalse(TerminalReplayRoute.narita.includes(.railDestination))
        XCTAssertFalse(TerminalReplayRoute.observationDeck.includes(.railDestination))
    }
}

final class LoungeDirectoryTests: XCTestCase {
    func testHanedaTerminalThreeLoungesUseKnownGateWalks() {
        let options = LoungeDirectory.options(for: SampleJourney.outbound, gate: "105", pace: .average)
        XCTAssertEqual(options.map(\.id), [.anaLounge, .skyLounge])
        XCTAssertEqual(options.map(\.walkToGate), [4, 8])
    }

    func testUnknownGateKeepsSameTerminalListingsWithoutInventingADistance() {
        let options = LoungeDirectory.options(for: SampleJourney.outbound, gate: "108A", pace: .average)
        XCTAssertEqual(options.map(\.id), [.anaLounge, .skyLounge])
        XCTAssertTrue(options.allSatisfy { $0.walkToGate == nil })
    }

    func testHanedaLoungesAreExcludedForNaritaDeparture() {
        XCTAssertTrue(LoungeDirectory.options(for: SampleJourney.naritaOutbound, gate: "", pace: .average).isEmpty)
    }
}

final class PlanEngineTests: XCTestCase {
    private let both = Plan(stops: [.cafe, .anaLounge])

    func testNoStopsLeavesInTimeToArriveAtTarget() throws {
        let schedule = try XCTUnwrap(PlanEngine.schedule(Plan(), pace: .average, context: SampleJourney.planning))
        XCTAssertEqual(schedule.leave.description, "16:53")
        XCTAssertEqual(schedule.arriveAtGate.description, "17:05")
        XCTAssertEqual(durationText(schedule.leave - SampleJourney.now), "4h 53m")
    }

    func testCafeThenLoungeMatchesMyPlan() throws {
        let schedule = try XCTUnwrap(PlanEngine.schedule(both, pace: .average, context: SampleJourney.planning))
        XCTAssertEqual(PlanText.timing(schedule.stops[0]), "16:00–16:28, 8 min wait + 20 min visit")
        XCTAssertEqual(PlanText.timing(schedule.stops[1]), "16:33–17:01, 28 min visit")
        XCTAssertEqual(PlanText.walk(schedule.stops[1]), "5 min walk from the café")
        XCTAssertEqual(PlanText.arrivalTitle(schedule), "Arrive at your gate by 17:05")
        XCTAssertEqual(PlanText.arrivalDetail(schedule), "Leave ANA LOUNGE at 17:01. Gate closes at 17:25.")
    }

    func testShorterCafeAndReorderRecompute() throws {
        var shorter = both
        shorter.stops[0].visitMinutes = 15
        let first = try XCTUnwrap(PlanEngine.schedule(shorter, pace: .average, context: SampleJourney.planning))
        XCTAssertEqual(first.stops[1].start.description, "16:28")
        XCTAssertEqual(first.arriveAtGate.description, "17:00")

        let reordered = Plan(stops: [.anaLounge, .cafe])
        let second = try XCTUnwrap(PlanEngine.schedule(reordered, pace: .average, context: SampleJourney.planning))
        XCTAssertEqual(second.stops[0].start.description, "16:05")
        XCTAssertEqual(second.stops[1].end.description, "17:06")
        XCTAssertEqual(second.arriveAtGate.description, "17:14")
    }

    func testQueueUpdateSuggestsShorteningTheLaterSelectedStop() throws {
        let update = QueueUpdate(stopID: .cafe, waitMinutes: 18)
        let suggestion = try XCTUnwrap(PlanEngine.suggestion(for: both, update: update, pace: .average, context: SampleJourney.planning))
        XCTAssertEqual(suggestion.title, "Allow 10 more minutes for the café queue")
        XCTAssertEqual(suggestion.detail, "Shorten ANA LOUNGE to 18 min to still arrive by 17:05.")
        let applied = try XCTUnwrap(PlanEngine.schedule(suggestion.proposed, pace: .average, context: SampleJourney.planning))
        XCTAssertEqual(PlanText.timing(applied.stops[0]), "16:00–16:38, 18 min for the queue + 20 min visit")
        XCTAssertEqual(PlanText.timing(applied.stops[1]), "16:43–17:01, 18 min visit")
        XCTAssertEqual(applied.arriveAtGate.description, "17:05")
        // The proposal never touches stops that were not in the selected plan.
        XCTAssertEqual(suggestion.proposed.stops.map(\.id), both.stops.map(\.id))
    }

    func testNoSuggestionWhenNothingLaterCanAbsorbTheDelay() {
        let cafeLast = Plan(stops: [.anaLounge, .cafe])
        XCTAssertNil(PlanEngine.suggestion(for: cafeLast, update: QueueUpdate(stopID: .cafe, waitMinutes: 18), pace: .average, context: SampleJourney.planning))
        XCTAssertNil(PlanEngine.suggestion(for: Plan(stops: [.cafe]), update: QueueUpdate(stopID: .cafe, waitMinutes: 18), pace: .average, context: SampleJourney.planning))
    }

    func testDifferentAirportRouteUsesSuppliedNodesTimesAndDeadline() throws {
        let food = PlanStop(id: PlaceID(rawValue: "atl-B-food"), name: "Concourse B deli",
                            shortName: "deli", waitMinutes: 5, visitMinutes: 10)
        let lounge = PlanStop(id: PlaceID(rawValue: "atl-B-lounge"), name: "Concourse B lounge",
                              shortName: "lounge", waitMinutes: 0, visitMinutes: 20)
        let context = PlanningContext(planStart: ClockTime(8, 0), gateArrivalTarget: ClockTime(8, 55), gateCloses: ClockTime(9, 5)) { from, to in
            switch (from, to) {
            case (.start, food.id): return 4
            case (food.id, lounge.id): return 6
            case (lounge.id, .gate): return 7
            default: return nil
            }
        }
        let plan = Plan(stops: [food, lounge])
        let schedule = try XCTUnwrap(PlanEngine.schedule(plan, pace: .average, context: context))
        XCTAssertEqual(schedule.stops.map(\.walkFromPrevious), [4, 6])
        XCTAssertEqual(schedule.arriveAtGate, ClockTime(8, 52))
        XCTAssertEqual(schedule.gateCloses, ClockTime(9, 5))
        let update = QueueUpdate(stopID: food.id, waitMinutes: 12)
        let suggestion = try XCTUnwrap(PlanEngine.suggestion(for: plan, update: update, pace: .average, context: context))
        XCTAssertEqual(suggestion.shortenedStop.visitMinutes, 16)
        XCTAssertTrue(suggestion.detail.contains("08:55"))
        XCTAssertNil(PlanEngine.schedule(Plan(stops: [lounge, food]), pace: .average, context: context),
                     "An unmodeled direction must not inherit a fixture walking time")
        XCTAssertNil(PlanEngine.schedule(Plan(), pace: .average, context: context),
                     "A missing direct walk must not be guessed")
    }

    func testPersonalPaceScalesWalkingTimes() {
        XCTAssertEqual(WalkingTimes.minutes(average: 12, pace: .average), 12)
        XCTAssertEqual(WalkingTimes.minutes(average: 12, pace: .personal(kmh: 4.2)), 12)
        XCTAssertEqual(WalkingTimes.minutes(average: 12, pace: .personal(kmh: 5.6)), 9)
        XCTAssertEqual(WalkingTimes.minutes(average: 12, pace: .personal(kmh: 3.0)), 17)
        // Implausible readings fall back to average times.
        XCTAssertEqual(WalkingTimes.minutes(average: 12, pace: .personal(kmh: 0.2)), 12)
        XCTAssertEqual(PaceText.kmh(4.64), "4.6 km/h")
    }

    func testEstimatesStartFromAirportWalksAndAppleHealthRefinesThem() {
        let walks = SampleJourney.airportWalks
        XCTAssertEqual(WalkingEstimate.kmh(walks: walks), 4.2)
        XCTAssertEqual(WalkingEstimate.pace(walks: walks, healthKmh: nil), .personal(kmh: 4.2))
        guard case let .personal(blended) = WalkingEstimate.pace(walks: walks, healthKmh: 5.6) else { return XCTFail("Expected a personal pace") }
        XCTAssertEqual(PaceText.kmh(blended), "4.9 km/h")
        XCTAssertEqual(WalkingEstimate.pace(walks: [], healthKmh: nil), .average)
        XCTAssertEqual(WalkingEstimate.pace(walks: [], healthKmh: 5.0), .personal(kmh: 5.0))
    }
}

final class JourneyChecklistTests: XCTestCase {
    func testNowIsFirstUnconfirmedStep() {
        let checklist = JourneyChecklist.haneda
        XCTAssertEqual(checklist.current?.title, "Security")
        XCTAssertEqual(checklist.next?.title, "Passport control")
        XCTAssertEqual(checklist.status(of: checklist.steps[2]), "Current step")
        XCTAssertEqual(checklist.status(of: checklist.steps[3]), "Upcoming")
    }

    // PROCEDURAL: verify that reaching a checkpoint gates its skip action and that Undo restores it.
    func testConfirmSkipAndUndo() {
        var checklist = JourneyChecklist.haneda
        XCTAssertFalse(checklist.canConfirm("passport"), "Only the current step can be confirmed")
        XCTAssertFalse(checklist.canSkip("passport"), "An upcoming step cannot be skipped")
        checklist.skip("passport")
        XCTAssertEqual(checklist.next?.title, "Passport control")
        checklist.confirm("security")
        XCTAssertEqual(checklist.current?.title, "Passport control")
        XCTAssertTrue(checklist.canUndo("security"))
        XCTAssertTrue(checklist.canSkip("passport"))
        checklist.skip("passport")
        XCTAssertEqual(checklist.current?.title, "Gate and boarding")
        XCTAssertEqual(checklist.status(of: checklist.steps[3]), "Skipped")
        checklist.undo()
        XCTAssertEqual(checklist.current?.title, "Passport control")
        XCTAssertFalse(JourneyChecklist.narita.canSkip("passport"), "Passport control remains required for the airport transfer")
    }

    func testCompletes() {
        var checklist = JourneyChecklist.haneda
        checklist.confirm("security")
        checklist.skip("passport")
        checklist.confirm("gate", departureGate: "105")
        XCTAssertTrue(checklist.isComplete)
        XCTAssertNil(checklist.current)
    }
}

@MainActor
final class JourneyStoreTests: XCTestCase {
    private func makeStore(kmh: Double? = nil) -> JourneyStore {
        let defaults = UserDefaults(suiteName: "JourneyStoreTests-\(UUID().uuidString)")!
        return JourneyStore(walkingData: FixedWalkingData(kmh: kmh), defaults: defaults)
    }

    private func flight(id: String, from: Airport, to: Airport, departureGate: String,
                        departs: ClockTime, arrives: ClockTime) -> FlightLeg {
        FlightLeg(id: id, airline: Airline(code: "AS", name: "Alaska Airlines"), number: id, from: from, to: to, departs: departs, arrives: arrives,
                  arrivalDayOffset: nil, status: "Scheduled", departureTerminal: "B", departureGate: departureGate,
                  gateCloses: nil, arrivalTerminal: "B", arrivalGate: "B2", baggageBelt: nil, date: "2026-11-17")
    }

    func testSuppliedJourneyDoesNotInheritFixtureData() async {
        let lax = Airport(code: "LAX", city: "Los Angeles")
        let atl = Airport(code: "ATL", city: "Atlanta")
        let bos = Airport(code: "BOS", city: "Boston")
        let connection = JourneyDefinition(
            inbound: flight(id: "EX 12", from: lax, to: atl, departureGate: "A2", departs: ClockTime(8, 0), arrives: ClockTime(12, 0)),
            outbound: flight(id: "EX 18", from: atl, to: bos, departureGate: "B9", departs: ClockTime(13, 0), arrives: ClockTime(15, 0)),
            planning: PlanningContext(planStart: ClockTime(12, 0), gateArrivalTarget: ClockTime(12, 40), gateCloses: nil) {
                $0 == .start && $1 == .gate ? 17 : nil
            },
            boarding: nil, now: ClockTime(12, 5)
        )
        let defaults = UserDefaults(suiteName: "SuppliedJourneyTests-\(UUID().uuidString)")!
        let sample = JourneyStore(walkingData: FixedWalkingData(kmh: nil), defaults: defaults)
        sample.add(.cafe)
        sample.receive(FlightFeed(gate: "108A", receivedAt: ClockTime(12, 0)))
        let store = JourneyStore(walkingData: FixedWalkingData(kmh: nil), defaults: defaults, journey: connection)
        XCTAssertEqual(store.inbound.to.code, "ATL")
        XCTAssertEqual(store.outbound.to.code, "BOS")
        XCTAssertEqual(store.outbound.airline.code, "AS")
        XCTAssertNil(store.outbound.airline.logoAsset)
        XCTAssertNil(store.baggagePreference)
        XCTAssertNil(store.layoverMinutes, "Do not subtract local clocks across airports")
        XCTAssertFalse(store.isAirportTransfer)
        XCTAssertFalse(store.hasConcourseCoverage)
        XCTAssertNil(store.transferDetails)
        XCTAssertTrue(store.plan.stops.isEmpty)
        XCTAssertNil(store.feed)
        XCTAssertEqual(store.pace, .average)
        XCTAssertEqual(store.knownGateWalkMinutes(for: .direct), 17)
        XCTAssertNil(store.knownGateWalkMinutes(for: .stepFree))
        XCTAssertEqual(store.schedule?.leave, ClockTime(12, 23))
        XCTAssertTrue(RouteSteps.steps(for: .direct, store: store).isEmpty, "No fixture map without its coverage")
        store.startSampleFeed(after: .zero)
        await Task.yield()
        XCTAssertEqual(store.gate, "B9")
        store.receive(FlightFeed(gate: "108A", receivedAt: ClockTime(12, 15), flightID: "NH106"))
        XCTAssertEqual(store.gate, "B9")
        store.receive(FlightFeed(gate: "B11", receivedAt: ClockTime(12, 15), flightID: connection.outbound.id))
        XCTAssertEqual(store.gate, "B11")
        XCTAssertNil(store.schedule, "A different gate needs its own timing input")

        var withDirections = connection
        withDirections.gateDirections = GateDirections(gate: "B9", instructions: ["Follow the Concourse B signs", "Check the gate display"])
        let routed = JourneyStore(walkingData: FixedWalkingData(kmh: nil),
                                  defaults: UserDefaults(suiteName: "DirectDirections-\(UUID().uuidString)")!, journey: withDirections)
        XCTAssertEqual(RouteSteps.steps(for: .direct, store: routed).map(\.text), ["Follow the Concourse B signs", "Check the gate display"])
        XCTAssertFalse(routed.hasConcourseCoverage, "Text instructions are not a map or AR coverage")
        routed.receive(FlightFeed(gate: "B11", receivedAt: ClockTime(12, 15), flightID: withDirections.outbound.id))
        XCTAssertTrue(RouteSteps.steps(for: .direct, store: routed).isEmpty, "Do not reuse the old gate's directions")
    }

    func testSuppliedAirportChangeDoesNotInheritNaritaInstructions() {
        let jfk = Airport(code: "JFK", city: "New York")
        let lga = Airport(code: "LGA", city: "New York")
        let bos = Airport(code: "BOS", city: "Boston")
        let definition = JourneyDefinition(
            inbound: flight(id: "EX 12", from: bos, to: jfk, departureGate: "B3", departs: ClockTime(8, 0), arrives: ClockTime(9, 0)),
            outbound: flight(id: "EX 18", from: lga, to: bos, departureGate: "B9", departs: ClockTime(13, 0), arrives: ClockTime(15, 0)),
            planning: nil, boarding: nil, now: ClockTime(10, 0)
        )
        let store = JourneyStore(walkingData: FixedWalkingData(kmh: nil),
                                 defaults: UserDefaults(suiteName: "TransferCoverage-\(UUID().uuidString)")!, journey: definition)
        XCTAssertTrue(store.isAirportTransfer)
        XCTAssertEqual(store.outbound.from.code, "LGA")
        XCTAssertEqual(store.primaryCondition, .airportTransfer)
        XCTAssertNil(store.transferDetails)
        XCTAssertFalse(store.hasConcourseCoverage)
        XCTAssertNil(store.schedule)

    }

    func testExpiredCafeWaitSuppressesRouteDeadlinesUntilAFreshReport() throws {
        let store = makeStore()
        store.add(.cafe)
        store.add(.anaLounge)
        store.receiveDriverCafeWait(18)
        let saved = store.plan
        XCTAssertTrue(RouteSteps.steps(for: .direct, store: store).contains { $0.text.contains("leave by 16:38") })

        store.receiveDriverCafeWait(nil)
        for choice in RouteChoice.allCases {
            let schedule = try XCTUnwrap(store.guidanceSchedule(for: choice))
            XCTAssertFalse(schedule.timingAvailable)
            XCTAssertEqual(schedule.stops.map(\.stop.id), [.cafe, .anaLounge])
            let stops = RouteSteps.steps(for: choice, store: store).filter { $0.turn == .stop }
            XCTAssertEqual(stops.count, 2)
            XCTAssertEqual(stops.compactMap(\.stopID), [.cafe, .anaLounge])
            XCTAssertTrue(stops.allSatisfy { !$0.text.contains("leave by") && $0.remaining == "Wait unavailable" })
        }
        XCTAssertEqual(store.plan, saved)

        store.receiveDriverCafeWait(17)
        XCTAssertTrue(try XCTUnwrap(store.guidanceSchedule(for: .direct)).timingAvailable)
        let recovered = RouteSteps.steps(for: .direct, store: store).filter { $0.turn == .stop }
        XCTAssertEqual(recovered.map(\.remaining), ["Leave by 16:37", "Leave by 17:10"])
        XCTAssertEqual(store.plan, saved)
    }

    func testCafeCompletionAndSkipPersistAndRemoveOnlyTheRemainingVisit() throws {
        for resolution in [StopResolution.completed, .skipped] {
            let name = "StopResolutionTests-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let store = JourneyStore(walkingData: FixedWalkingData(kmh: nil), defaults: defaults)
            store.add(.cafe)
            store.add(.anaLounge)
            let original = store.plan
            store.receiveDriverCafeWait(18)
            store.applySuggestion()
            XCTAssertNotNil(store.undoPlan)
            store.resolveStop(.cafe, as: resolution)
            XCTAssertNil(store.undoPlan, "An older Undo must not resurrect a finished visit")
            XCTAssertEqual(store.plan.stops.map(\.id), original.stops.map(\.id), "Retain the selected stop record and order")
            XCTAssertEqual(store.plan.stops.first?.resolution, resolution)
            XCTAssertEqual(store.schedule?.stops.map(\.stop.id), [.anaLounge])
            XCTAssertFalse(RouteSteps.steps(for: .direct, store: store).contains { $0.text.contains("Curacion Cafe") })
            store.receiveDriverCafeWait(nil)
            XCTAssertFalse(store.planTimingUnavailable, "A finished café cannot make the remaining lounge timing unknown")
            XCTAssertNil(store.suggestion)

            let reopened = JourneyStore(walkingData: FixedWalkingData(kmh: nil), defaults: defaults)
            XCTAssertEqual(reopened.plan.stops.first?.resolution, resolution)
            XCTAssertEqual(reopened.guidanceSchedule(for: .direct)?.stops.map(\.stop.id), [.anaLounge])
            let replay = TerminalReplay(arguments: ["--qa-indoor-feed", "http://127.0.0.1:8765/reading", "--qa-official-walk", "cafe"])
            XCTAssertFalse(replay.shouldVisitCafe(store: reopened))
        }
    }

    func testExplicitlyAddingTheVenueAgainStartsANewPendingVisit() {
        let store = makeStore()
        store.add(.cafe)
        store.resolveStop(.cafe, as: .completed)
        XCTAssertEqual(store.schedule?.stops.isEmpty, true)
        store.add(.cafe)
        XCTAssertEqual(store.plan.stops.count, 1)
        XCTAssertNil(store.plan.stops.first?.resolution)
        XCTAssertEqual(store.schedule?.stops.map(\.stop.id), [.cafe])
    }

    func testReaddedCafeUsesCurrentWaitAfterAcceptingAndResolvingPreviousVisit() {
        for resolution in [StopResolution.completed, .skipped] {
            let store = makeStore()
            store.add(.cafe)
            store.add(.anaLounge)
            store.receiveDriverCafeWait(18)
            store.keepPlan()
            store.resolveStop(.cafe, as: resolution)
            store.add(.cafe)
            XCTAssertEqual(store.schedule?.stops.first?.stop.waitMinutes, 18)
            XCTAssertEqual(store.schedule?.arriveAtGate.description, "17:15")
            XCTAssertNotNil(store.suggestion)
        }
    }

    func testOldSavedStopsWithoutAResolutionDecodeAsPending() throws {
        let encoded = try JSONEncoder().encode(Plan(stops: [.cafe]))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var stops = try XCTUnwrap(object["stops"] as? [[String: Any]])
        stops[0].removeValue(forKey: "resolution")
        object["stops"] = stops
        let oldSave = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(Plan.self, from: oldSave)
        XCTAssertTrue(try XCTUnwrap(decoded.stops.first).isPending)
        XCTAssertEqual(PlanEngine.schedule(decoded, pace: .average, context: SampleJourney.planning)?.stops.map(\.stop.id), [.cafe])
    }

    func testSuggestionAppliesOnlyAfterApplyAndCanBeUndone() {
        let store = makeStore()
        store.add(.cafe)
        store.add(.anaLounge)
        XCTAssertNotNil(store.suggestion)
        XCTAssertEqual(store.plan.stops[1].visitMinutes, 28, "Nothing changes before Apply")
        store.applySuggestion()
        XCTAssertEqual(store.plan.stops[1].visitMinutes, 18)
        XCTAssertNil(store.suggestion)
        store.undoSuggestion()
        XCTAssertEqual(store.plan.stops[1].visitMinutes, 28)
        XCTAssertNotNil(store.suggestion)
    }

    func testKeepPlanKeepsStopsButCountsTheQueue() {
        let store = makeStore()
        store.add(.cafe)
        store.add(.anaLounge)
        store.keepPlan()
        XCTAssertEqual(store.plan.stops[1].visitMinutes, 28)
        XCTAssertEqual(store.plan.stops[0].waitMinutes, 18)
        XCTAssertEqual(store.schedule?.arriveAtGate.description, "17:15")
    }

    func testPlanChangeDropsStaleSuggestion() {
        let store = makeStore()
        store.add(.cafe)
        store.add(.anaLounge)
        store.remove(.anaLounge)
        XCTAssertNil(store.suggestion)
    }

    func testDriverCafeOffersOnlyAPreservedPlanWithAnUpToDateWait() throws {
        let store = makeStore()
        XCTAssertNil(store.fittingCafe(waitMinutes: 8))
        store.receiveDriverCafeWait(8)
        let offer = try XCTUnwrap(store.fittingCafe(waitMinutes: 8))
        XCTAssertEqual(offer.arrival.description, "16:36")
        XCTAssertTrue(store.plan.stops.isEmpty)

        store.receiveDriverCafeWait(nil)
        XCTAssertNil(store.fittingCafe(waitMinutes: 8))

        store.receiveDriverCafeWait(28)
        store.add(.anaLounge)
        XCTAssertNil(store.fittingCafe(waitMinutes: 8))
        XCTAssertNil(store.fittingCafe(waitMinutes: 28), "Adding the café would extend the earlier commitment")
        XCTAssertEqual(store.plan.stops.map(\.id), [.anaLounge])
    }

    func testDriverCafeUsesTheSameWaitInTheOfferedAndSavedPlan() throws {
        let store = makeStore()
        store.receiveDriverCafeWait(8)
        let offer = try XCTUnwrap(store.fittingCafe(waitMinutes: 8))
        store.add(offer.stop)
        XCTAssertEqual(store.schedule?.arriveAtGate, offer.arrival)
        XCTAssertNil(store.fittingCafe(waitMinutes: 8))
        store.receiveDriverCafeWait(28)
        XCTAssertEqual(store.schedule?.stops.first?.stop.waitMinutes, 28)
        store.receiveDriverCafeWait(nil)
        XCTAssertEqual(store.schedule?.stops.first?.stop.waitMinutes, 28)
        XCTAssertNil(store.suggestion)
    }

    func testExpiredCafeWaitCannotShortenAnExistingPlanAndFreshWaitRestoresOffer() throws {
        let store = makeStore()
        store.add(.cafe)
        store.add(.anaLounge)
        let originalPlan = store.plan

        store.receiveDriverCafeWait(18)
        XCTAssertEqual(try XCTUnwrap(store.suggestion).extraMinutes, 10)

        store.receiveDriverCafeWait(nil)
        XCTAssertTrue(store.planTimingUnavailable)
        XCTAssertNil(store.suggestion)
        XCTAssertNil(store.times(.cafe))
        XCTAssertNil(store.times(.anaLounge))
        XCTAssertEqual(store.conditionInputs.leaveBy, SampleJourney.gateArrivalTarget - store.gateWalkMinutes)
        store.applySuggestion()
        store.setTimes(.anaLounge, leave: ClockTime(16, 59))
        XCTAssertEqual(store.plan, originalPlan)

        store.receiveDriverCafeWait(17)
        XCTAssertFalse(store.planTimingUnavailable)
        XCTAssertEqual(try XCTUnwrap(store.suggestion).extraMinutes, 9)
        XCTAssertEqual(store.times(.cafe)?.leave, ClockTime(16, 37))
        XCTAssertEqual(store.plan, originalPlan)
    }

    func testUnavailableFirstCafeReportAffectsOnlyPlansThatIncludeTheCafe() {
        let store = makeStore()
        store.add(.anaLounge)
        store.receiveDriverCafeWait(nil)
        XCTAssertFalse(store.planTimingUnavailable)
        XCTAssertNotNil(store.times(.anaLounge))

        store.add(.cafe)
        XCTAssertTrue(store.planTimingUnavailable)
        XCTAssertNil(store.times(.anaLounge))
        XCTAssertNil(store.suggestion)

        store.remove(.cafe)
        XCTAssertFalse(store.planTimingUnavailable)
        XCTAssertNotNil(store.times(.anaLounge))
    }

    func testAppleHealthRefinesAirportWalkEstimate() async {
        let store = makeStore(kmh: 5.6)
        XCTAssertEqual(store.pace, .personal(kmh: 4.2), "Airport walks come first")
        XCTAssertEqual(store.gateWalkMinutes, 12)
        await store.connectHealth()
        XCTAssertEqual(store.gateWalkMinutes, 11, "Apple Health refines the estimate")
        store.removeHealth()
        XCTAssertEqual(store.health, .removed)
        XCTAssertEqual(store.pace, .personal(kmh: 4.2))
    }

    func testStepFreePreferenceSelectsStepFreeRoute() {
        let store = makeStore()
        store.stepFreeRoutes = true
        XCTAssertEqual(store.routeChoice, .stepFree)
        XCTAssertEqual(store.gateWalkMinutes, 16)
    }
}

final class TicketReaderTests: XCTestCase {
    func testReadsFlightDateAndRouteFromItineraryText() {
        let text = """
        ANA itinerary
        Flight NH 106  HND → LAX
        Departure 15 Oct 2026 18:00 Terminal 3
        """
        let ticket = TicketReader.parse(text, source: "ANA-itinerary.pdf")
        XCTAssertEqual(ticket?.number, "NH 106")
        XCTAssertEqual(ticket?.date, "2026-10-15")
        XCTAssertEqual(ticket?.route, "HND → LAX")
    }

    func testReadsBoardingPassStyleText() {
        let ticket = TicketReader.parse("BOARDING PASS JL043 21OCT LAX TO HND SEAT 3A", source: "Your ticket photo", defaultYear: 2026)
        XCTAssertEqual(ticket?.number, "JL 43")
        XCTAssertEqual(ticket?.date, "2026-10-21")
        XCTAssertEqual(ticket?.from, "LAX")
    }

    func testNoFlightNumberMeansUnreadable() {
        XCTAssertNil(TicketReader.parse("Thank you for shopping with us", source: "receipt.pdf"))
    }

    func testRejectsImpossibleDates() {
        XCTAssertNil(TicketReader.date(in: "2026-02-31", defaultYear: 2026))
        XCTAssertNil(TicketReader.date(in: "45 OCT 2026", defaultYear: 2026))
    }
}

/// Situations come only from their conditions (Figma scenarios: gate change, return, at risk, assistance, transfer).
final class JourneyConditionTests: XCTestCase {
    private func inputs(now: ClockTime, feedGate: String? = nil, closes: ClockTime? = ClockTime(17, 25), atGate: Bool = false, transfer: Bool = false) -> ConditionInputs {
        ConditionInputs(
            now: now,
            ticketGate: "105",
            feed: feedGate.map { FlightFeed(gate: $0, receivedAt: ClockTime(12, 0)) },
            gateCloses: closes,
            walkToGate: 12,
            leaveBy: ClockTime(16, 53),
            atGate: atGate,
            departsFromAnotherAirport: transfer
        )
    }

    func testNothingToReportAtNoon() {
        XCTAssertEqual(JourneyConditions.evaluate(inputs(now: ClockTime(12, 0))), [])
    }

    func testGateChangeComesFromTheFeed() {
        XCTAssertEqual(JourneyConditions.evaluate(inputs(now: ClockTime(12, 0), feedGate: "108A")), [.gateChanged(from: "105", to: "108A")])
        XCTAssertEqual(JourneyConditions.evaluate(inputs(now: ClockTime(12, 0), feedGate: "105")), [], "Same gate is not a change")
    }

    func testReturnNowAtFigmaTime() {
        XCTAssertEqual(JourneyConditions.evaluate(inputs(now: ClockTime(17, 0))), [.returnNow(closesIn: 25, walk: 12)])
        XCTAssertEqual(JourneyConditions.evaluate(inputs(now: ClockTime(16, 52))), [], "Not before the leave time")
    }

    func testBoardingAtRiskAtFigmaTime() {
        XCTAssertEqual(JourneyConditions.evaluate(inputs(now: ClockTime(17, 10))), [.boardingAtRisk(closesIn: 15, walk: 12)])
    }

    func testArrivalAfterClosureAtFigmaTime() {
        XCTAssertEqual(JourneyConditions.evaluate(inputs(now: ClockTime(17, 17))), [.arrivesAfterClosure(arrival: ClockTime(17, 29), minutesLate: 4)])
    }

    func testMostUrgentFirstWhenSeveralHold() {
        let found = JourneyConditions.evaluate(inputs(now: ClockTime(17, 10), feedGate: "108A"))
        XCTAssertEqual(found, [.boardingAtRisk(closesIn: 15, walk: 12), .gateChanged(from: "105", to: "108A")])
    }

    func testNoTimingSituationOnceAtTheGateOrWhenClosingTimeIsUnknown() {
        XCTAssertEqual(JourneyConditions.evaluate(inputs(now: ClockTime(17, 17), atGate: true)), [])
        XCTAssertEqual(JourneyConditions.evaluate(inputs(now: ClockTime(17, 17), closes: nil)), [], "Unknown closing time is never treated as late or fine")
    }

    func testTransferReplacesHanedaSituations() {
        XCTAssertEqual(JourneyConditions.evaluate(inputs(now: ClockTime(17, 10), feedGate: "108A", transfer: true)), [.airportTransfer])
    }

    func testReminderOnlyWhenSeenAndNotActedOn() {
        let seen = Date(timeIntervalSince1970: 0)
        var record = AlertRecord(issuedAt: ClockTime(12, 0), firstSeen: seen)
        XCTAssertFalse(record.isReminder(at: seen.addingTimeInterval(60)))
        XCTAssertTrue(record.isReminder(at: seen.addingTimeInterval(AlertRecord.reminderInterval)))
        record.acknowledged = true
        XCTAssertFalse(record.isReminder(at: seen.addingTimeInterval(3600)))
        XCTAssertFalse(AlertRecord(issuedAt: ClockTime(12, 0)).isReminder(at: seen), "Never shown, so no reminder")
    }
}

@MainActor
final class JourneySituationStoreTests: XCTestCase {
    private func makeStore(defaults: UserDefaults = UserDefaults(suiteName: "JourneySituationStoreTests-\(UUID().uuidString)")!) -> JourneyStore {
        return JourneyStore(walkingData: FixedWalkingData(kmh: nil), defaults: defaults)
    }

    func testGateUpdateRaisesOneAlertAndChangesTheGateEverywhere() {
        let store = makeStore()
        XCTAssertEqual(store.gate, "105")
        store.receive(FlightFeed(gate: "108A", receivedAt: ClockTime(12, 0)))
        XCTAssertEqual(store.gate, "108A")
        XCTAssertEqual(store.alertToPresent?.kind, .gateChange)
        XCTAssertEqual(store.alerts[.gateChange]?.issuedAt, ClockTime(12, 0))
        store.alertToPresent = nil
        store.receive(FlightFeed(gate: "108A", receivedAt: ClockTime(12, 5)))
        XCTAssertNil(store.alertToPresent, "The same update does not alert twice")
        store.acknowledge(.gateChange)
        XCTAssertEqual(store.alerts[.gateChange]?.acknowledged, true)
    }

    func testGateChangeReopensConfirmedArrivalEvenWhenReturningToOriginalGate() {
        let store = makeStore()
        store.confirmStep("security")
        store.skipStep("passport")
        let firstAssignment = store.gateAssignment
        store.confirmStep("gate", displayedGate: firstAssignment)
        store.setNow(ClockTime(17, 8))
        XCTAssertTrue(store.conditionInputs.atGate)
        store.receive(FlightFeed(gate: "108A", receivedAt: ClockTime(17, 8)))
        XCTAssertEqual(store.checklist.current?.id, "gate")
        XCTAssertEqual(store.checklist.steps.first { $0.id == "security" }?.state, .confirmed)
        XCTAssertTrue(store.conditions.contains(.boardingAtRisk(closesIn: 17, walk: 12)))
        store.confirmStep("gate", displayedGate: store.gateAssignment)
        store.receive(FlightFeed(gate: "105", receivedAt: ClockTime(17, 9)))
        store.confirmStep("gate", displayedGate: firstAssignment)
        XCTAssertEqual(store.checklist.current?.id, "gate")
        XCTAssertTrue(store.conditions.contains(.gateChanged(from: "108A", to: "105")))
        XCTAssertEqual(store.alertToPresent?.kind, .boardingAtRisk, "Reopened arrival restores the more urgent boarding warning")
    }

    func testUrgentRouteBypassesOptionalStopsWithoutChangingPlan() {
        let store = makeStore()
        store.add(.cafe)
        store.add(.anaLounge)
        let saved = store.plan
        store.openRoute()
        XCTAssertEqual(RouteSteps.stopsInOrder(store).map(\.id), [.cafe, .anaLounge])
        store.setNow(ClockTime(17, 2))
        XCTAssertTrue(store.hasTimingSituation)
        store.openRoute(directToGate: true)
        let steps = RouteSteps.steps(for: .direct, store: store)
        XCTAssertEqual(steps.first?.remaining, "12 min")
        XCTAssertFalse(steps.contains { $0.turn == .stop })
        XCTAssertEqual(store.plan, saved)
        store.setNow(ClockTime(17, 17))
        store.receive(FlightFeed(gate: "108A", receivedAt: ClockTime(17, 17)))
        store.openRoute()
        XCTAssertEqual(store.timingCondition, .arrivesAfterClosure(arrival: ClockTime(17, 29), minutesLate: 4))
        XCTAssertTrue(RouteSteps.stopsInOrder(store).isEmpty, "A simultaneous gate change does not hide an urgent return")
        store.setNow(ClockTime(12, 0))
        store.openRoute()
        XCTAssertEqual(RouteSteps.stopsInOrder(store).map(\.id), [.cafe, .anaLounge])
    }

    func testCameraArrowMatchesTheInstructionOrIsOmitted() {
        XCTAssertEqual(RouteStep.Turn.straight.cameraArrow, "camArrowForward")
        XCTAssertEqual(RouteStep.Turn.right.cameraArrow, "camArrowRight")
        XCTAssertEqual(RouteStep.Turn.left.cameraArrow, "camArrowRight")
        XCTAssertFalse(RouteStep.Turn.right.mirrorsCameraArrow)
        XCTAssertTrue(RouteStep.Turn.left.mirrorsCameraArrow)
        for turn in [RouteStep.Turn.stairs, .lift, .stop, .gate] { XCTAssertNil(turn.cameraArrow) }
    }

    func testDifferentGateReopensGateStepAndRestoresBoardingRisk() {
        let store = makeStore()
        let updateTime = ClockTime(17, 10)
        store.confirmStep("security")
        store.confirmStep("passport")
        let gate105 = store.gateAssignment
        XCTAssertEqual(gate105.code, "105")
        store.confirmStep("gate", displayedGate: gate105)
        store.setNow(updateTime)

        XCTAssertEqual(store.gate, "105")
        XCTAssertTrue(store.checklist.isComplete)
        XCTAssertTrue(store.conditionInputs.atGate)
        XCTAssertFalse(store.hasTimingSituation)
        let previousSteps = store.checklist.steps.dropLast()

        store.receive(FlightFeed(gate: "108A", receivedAt: updateTime))

        XCTAssertEqual(store.gate, "108A")
        XCTAssertTrue(store.conditions.contains(.gateChanged(from: "105", to: "108A")))
        XCTAssertEqual(store.checklist.steps.dropLast(), previousSteps)
        XCTAssertEqual(store.checklist.current?.id, "gate", "The new gate needs its own confirmation")
        XCTAssertFalse(store.conditionInputs.atGate, "Confirmation at 105 cannot confirm arrival at 108A")
        XCTAssertEqual(store.primaryCondition, .boardingAtRisk(closesIn: 15, walk: 12))
        XCTAssertEqual(store.alertToPresent?.kind, .boardingAtRisk)
        XCTAssertFalse(store.checklist.canUndo("gate"))

        store.confirmStep("gate", displayedGate: gate105)
        XCTAssertEqual(store.checklist.current?.id, "gate", "A tap from the old gate row cannot confirm the new gate")
        XCTAssertEqual(store.primaryCondition, .boardingAtRisk(closesIn: 15, walk: 12))
        store.confirmStep("gate", displayedGate: store.gateAssignment)
        XCTAssertTrue(store.checklist.isComplete)
        XCTAssertTrue(store.conditionInputs.atGate)
        XCTAssertFalse(store.hasTimingSituation)
    }

    func testSameGateAndMissingGatePreservePersistedConfirmation() {
        let defaults = UserDefaults(suiteName: "JourneySituationStoreTests-\(UUID().uuidString)")!
        let store = makeStore(defaults: defaults)
        store.confirmStep("security")
        store.skipStep("passport")
        let update = FlightFeed(gate: "108A", receivedAt: ClockTime(12, 0))
        store.receive(update)
        store.confirmStep("gate", displayedGate: store.gateAssignment)
        store.acknowledge(.gateChange)

        let restored = makeStore(defaults: defaults)
        XCTAssertTrue(restored.conditionInputs.atGate)
        restored.receive(update)
        restored.receive(FlightFeed(gate: nil, receivedAt: ClockTime(12, 10)))
        XCTAssertEqual(restored.feed, FlightFeed(gate: "108A", receivedAt: update.receivedAt, previousGate: "105", assignmentRevision: 1))
        XCTAssertTrue(restored.checklist.isComplete)
        XCTAssertTrue(restored.conditionInputs.atGate)

        // An identifier with the same number and a different suffix is a different gate.
        restored.receive(FlightFeed(gate: "108B", receivedAt: ClockTime(12, 15)))
        XCTAssertEqual(restored.checklist.current?.id, "gate")
        XCTAssertFalse(restored.conditionInputs.atGate)
        XCTAssertEqual(restored.checklist.steps.first { $0.id == "passport" }?.state, .skipped)
        XCTAssertEqual(restored.primaryCondition, .gateChanged(from: "108A", to: "108B"))
        XCTAssertEqual(restored.alertToPresent?.kind, .gateChange)
        XCTAssertEqual(restored.alerts[.gateChange]?.acknowledged, false)
        XCTAssertEqual(makeStore(defaults: defaults).checklist.current?.id, "gate")
        XCTAssertEqual(makeStore(defaults: defaults).primaryCondition, .gateChanged(from: "108A", to: "108B"))

        restored.acknowledge(.gateChange)
        restored.receive(FlightFeed(gate: "105", receivedAt: ClockTime(12, 20)))
        XCTAssertEqual(restored.primaryCondition, .gateChanged(from: "108B", to: "105"))
        XCTAssertEqual(restored.alerts[.gateChange]?.issuedAt, ClockTime(12, 20))
        XCTAssertEqual(restored.alerts[.gateChange]?.acknowledged, false)
    }

    func testLateReassignmentKeepsArrivalAfterClosureVisible() {
        let store = makeStore()
        store.confirmStep("security")
        store.confirmStep("passport")
        store.confirmStep("gate", displayedGate: store.gateAssignment)
        let updateTime = ClockTime(17, 17)
        store.setNow(updateTime)
        store.receive(FlightFeed(gate: "108A", receivedAt: updateTime))

        XCTAssertEqual(store.checklist.current?.id, "gate")
        XCTAssertEqual(store.conditions, [
            .arrivesAfterClosure(arrival: ClockTime(17, 29), minutesLate: 4),
            .gateChanged(from: "105", to: "108A"),
        ])
        XCTAssertTrue(store.hasTimingSituation)
        XCTAssertNil(store.alertToPresent)
    }

    func testLegacyGateConfirmationReopensWhenRestored() throws {
        let defaults = UserDefaults(suiteName: "JourneySituationStoreTests-\(UUID().uuidString)")!
        let store = makeStore(defaults: defaults)
        store.confirmStep("security")
        store.skipStep("passport")
        store.confirmStep("gate", displayedGate: store.gateAssignment)

        // Simulate a save from the previous version by removing the new gate field.
        let key = "journeyState.v1"
        let saved = try XCTUnwrap(defaults.data(forKey: key))
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        var checklist = try XCTUnwrap(state["checklist"] as? [String: Any])
        XCTAssertEqual(checklist.removeValue(forKey: "confirmedGate") as? String, "105")
        state["checklist"] = checklist
        defaults.set(try JSONSerialization.data(withJSONObject: state), forKey: key)

        let restored = makeStore(defaults: defaults)
        XCTAssertEqual(restored.checklist.current?.id, "gate")
        XCTAssertEqual(restored.checklist.steps.dropLast(), store.checklist.steps.dropLast())
        XCTAssertFalse(restored.conditionInputs.atGate)
        XCTAssertFalse(restored.checklist.canUndo("gate"))
    }

    func testRepeatGateUpdateReplacesOpenAlertAndRejectsStaleAcknowledgment() throws {
        let store = makeStore()
        store.receive(FlightFeed(gate: "108A", receivedAt: ClockTime(12, 0)))
        let first = try XCTUnwrap(store.alertToPresent)
        let openPath: [Destination] = [.journeyDetails, .alerts(first)]
        store.alertToPresent = nil
        store.alertSeen(first)

        store.receive(FlightFeed(gate: "108B", receivedAt: ClockTime(12, 0)))
        let second = try XCTUnwrap(store.alertToPresent)
        XCTAssertNotEqual(first, second, "Updates in the same minute still need distinct identities")
        XCTAssertEqual(Destination.presentingAlert(second, on: openPath), [.journeyDetails, .alerts(second)])
        XCTAssertFalse(store.acknowledge(first))
        store.alertSeen(first)
        XCTAssertNil(store.alerts[.gateChange]?.firstSeen)
        XCTAssertEqual(store.alerts[.gateChange]?.acknowledged, false)
        XCTAssertTrue(store.acknowledge(second))
    }

    func testAfterClosureClearsAnAlreadyOpenTimingAlert() throws {
        let store = makeStore()
        store.setNow(ClockTime(17, 10))
        let alert = try XCTUnwrap(store.alertToPresent)
        XCTAssertEqual(alert.kind, .boardingAtRisk)
        let openPath: [Destination] = [.journeyDetails, .alerts(alert)]

        store.setNow(ClockTime(17, 17))
        XCTAssertEqual(store.primaryCondition, .arrivesAfterClosure(arrival: ClockTime(17, 29), minutesLate: 4))
        XCTAssertNil(store.alertToPresent)
        XCTAssertFalse(store.acknowledge(alert), "A tap during dismissal cannot open the superseded route")
        XCTAssertEqual(Destination.showingArrivalAfterClosure(on: openPath), [])
        XCTAssertEqual(Destination.showingArrivalAfterClosure(on: [.journeyDetails]), [.journeyDetails])
    }

    func testGateChangingAwayAndBackInvalidatesOldArrivalAction() {
        let store = makeStore()
        store.confirmStep("security")
        store.skipStep("passport")
        let original = store.gateAssignment
        store.setNow(ClockTime(17, 10))
        store.receive(FlightFeed(gate: "108A", receivedAt: ClockTime(17, 10)))
        store.receive(FlightFeed(gate: original.code, receivedAt: ClockTime(17, 10)))
        let current = store.gateAssignment

        XCTAssertEqual(current.code, original.code)
        XCTAssertNotEqual(current, original)
        store.confirmStep("gate", displayedGate: original)
        XCTAssertEqual(store.checklist.current?.id, "gate")
        XCTAssertEqual(store.primaryCondition, .boardingAtRisk(closesIn: 15, walk: 12))
        store.confirmStep("gate", displayedGate: current)
        XCTAssertTrue(store.conditionInputs.atGate)
    }

    func testResetInvalidatesOldGateAndAlertActionsEvenWhenTheCodeIsUnchanged() throws {
        let store = makeStore()
        store.receive(FlightFeed(gate: "108A", receivedAt: ClockTime(12, 0)))
        let alert = try XCTUnwrap(store.alertPresentation(for: .gateChange))
        let assignment = store.gateAssignment
        store.resetPreferences()
        XCTAssertEqual(store.gateAssignment.code, assignment.code)
        XCTAssertFalse(store.acknowledge(alert))
        store.confirmStep("security")
        store.skipStep("passport")
        store.confirmStep("gate", displayedGate: assignment)
        XCTAssertFalse(store.conditionInputs.atGate)
        store.confirmStep("gate", displayedGate: store.gateAssignment)
        XCTAssertTrue(store.conditionInputs.atGate)
    }

    func testPlanRouteFromOldGateCannotOverrideBoardingAssistance() {
        let store = makeStore()
        store.confirmStep("security")
        store.skipStep("passport")
        let original = store.gateAssignment
        store.confirmStep("gate", displayedGate: original)
        store.setNow(ClockTime(17, 17))
        XCTAssertTrue(store.canOpenPlanRoute(for: original))
        XCTAssertNil(store.alertPresentation(for: .gateChange))

        store.receive(FlightFeed(gate: "108A", receivedAt: ClockTime(17, 17)))
        XCTAssertFalse(store.canOpenPlanRoute(for: original))
        XCTAssertFalse(store.canOpenPlanRoute(for: store.gateAssignment))
    }

    func testGateAlertCannotOpenRouteAfterClosureEvenAfterArrival() throws {
        let store = makeStore()
        store.confirmStep("security")
        store.skipStep("passport")
        store.receive(FlightFeed(gate: "108A", receivedAt: ClockTime(12, 0)))
        let alert = try XCTUnwrap(store.alertToPresent)
        store.confirmStep("gate", displayedGate: store.gateAssignment)
        store.setNow(ClockTime(17, 26))
        XCTAssertTrue(store.conditionInputs.atGate)
        XCTAssertFalse(store.acknowledge(alert))
        XCTAssertEqual(store.alerts[.gateChange]?.acknowledged, false)
        XCTAssertEqual(alert.gate, "108A")
        XCTAssertEqual(alert.closes, ClockTime(17, 25))
    }

    func testRandomizedGateFeedPreservesChecklistAndRejectsStaleActions() throws {
        let seed = try ProcessInfo.processInfo.environment["AIRBORDER_GATE_TEST_SEED"]
            .map { try XCTUnwrap(UInt64($0), "AIRBORDER_GATE_TEST_SEED must be an unsigned integer") }
            ?? UInt64.random(in: UInt64.min...UInt64.max)
        print("AIRBORDER_GATE_TEST_SEED=\(seed)")
        var random = GateTestRandom(seed: seed)
        let suite = "JourneySituationStoreTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeStore(defaults: defaults)
        store.confirmStep("security")
        store.skipStep("passport")
        let earlierSteps = store.checklist.steps.dropLast()
        var expectedGate = "105"
        let candidates: [String?] = [nil, "", "105", "108A", "108B", "110"]

        for step in 0..<72 {
            let report = candidates[Int(random.next() % UInt64(candidates.count))]
            let now = ClockTime(17, 2 + Int(random.next() % 20))
            store.setNow(now)
            let previous = store.gateAssignment
            let previousAlert = store.alertPresentation(for: .gateChange)
            store.confirmStep("gate", displayedGate: previous)
            store.receive(FlightFeed(gate: report, receivedAt: ClockTime(12, step)))
            let context = "seed=\(seed), step=\(step), prior=\(expectedGate), report=\(String(describing: report)), time=\(now)"
            if let report, !report.isEmpty, report != expectedGate {
                if let previousAlert { XCTAssertFalse(store.acknowledge(previousAlert), context) }
                XCTAssertTrue(store.conditions.contains(.gateChanged(from: expectedGate, to: report)), context)
                expectedGate = report
                store.confirmStep("gate", displayedGate: previous)
                XCTAssertFalse(store.conditionInputs.atGate, context)
                XCTAssertEqual(store.checklist.current?.id, "gate", context)
                let spare = (17 * 60 + 25) - (now.minutes + 12)
                // Only the two modeled assignments have a verified walk in this journey.
                // Other reported gates still invalidate confirmation without inventing a route duration.
                if !["105", "108A"].contains(report) {
                    XCTAssertNil(store.conditionInputs.walkToGate, context)
                    XCTAssertNil(store.conditionInputs.leaveBy, context)
                    XCTAssertEqual(store.primaryCondition, .gateChanged(from: previous.code, to: report), context)
                } else if spare < 0 {
                    XCTAssertEqual(store.primaryCondition, .arrivesAfterClosure(arrival: now + 12, minutesLate: -spare), context)
                } else if spare < 10 {
                    XCTAssertEqual(store.primaryCondition, .boardingAtRisk(closesIn: spare + 12, walk: 12), context)
                }
            } else {
                XCTAssertEqual(store.gateAssignment, previous, context)
                XCTAssertTrue(store.conditionInputs.atGate, context)
            }
            XCTAssertEqual(store.gate, expectedGate, context)
            XCTAssertEqual(store.checklist.steps.dropLast(), earlierSteps, context)
        }
    }

    func testStopsMoveTheLeaveTimeForReturnNow() throws {
        let store = makeStore()
        store.setNow(ClockTime(16, 40))
        XCTAssertNil(store.primaryCondition)
        store.add(.cafe)
        let schedule = try XCTUnwrap(store.schedule)
        XCTAssertEqual(store.conditionInputs.leaveBy, SampleJourney.gateArrivalTarget - schedule.walkToGate)
    }

    func testChoosingNH6StartsTheNaritaTransfer() {
        let store = makeStore()
        store.beginEditingFlight()
        store.flightDraft.number = "NH 6"
        store.saveFlightDraft()
        XCTAssertTrue(store.isAirportTransfer)
        XCTAssertEqual(store.primaryCondition, .airportTransfer)
        XCTAssertEqual(store.checklist.steps.map(\.id), ["arrival", "passport", "bags", "customs", "narita"])
        XCTAssertEqual(store.layoverMinutes, 9 * 60 + 45)
        store.beginEditingFlight()
        store.flightDraft.number = "NH 106"
        store.saveFlightDraft()
        XCTAssertEqual(store.checklist, .haneda)
    }
}

final class SignMatcherTests: XCTestCase {
    func testReadsHanedaGateSignsWhateverTheDash() {
        XCTAssertTrue(SignMatcher.matches(["← 110", "↑ 105-109"], .gates105to109))
        XCTAssertTrue(SignMatcher.matches(["搭乗口 Gates 105–109"], .gates105to109))
        XCTAssertTrue(SignMatcher.matches(["105 - 109"], .gates105to109))
        XCTAssertFalse(SignMatcher.matches(["← 110", "108-149"], .gates105to109))
        XCTAssertTrue(SignMatcher.matches(["Gates 108–149"], .gates108to149))
    }

    func testReadsBusAndLoungeSignsInEnglishOrJapanese() {
        XCTAssertTrue(SignMatcher.matches(["バス乗り場"], .bus))
        XCTAssertTrue(SignMatcher.matches(["Bus"], .bus))
        XCTAssertTrue(SignMatcher.matches(["航空会社ラウンジ"], .lounges))
        XCTAssertTrue(SignMatcher.matches(["Airline Lounges"], .lounges))
        XCTAssertFalse(SignMatcher.matches(["Restrooms"], .lounges))
    }

    func testRejectsSignTextEmbeddedInOtherGateCodesAndWords() {
        XCTAssertFalse(SignMatcher.matches(["Gates 105–109A"], .gates105to109))
        XCTAssertFalse(SignMatcher.matches(["Gates 1105–109"], .gates105to109))
        XCTAssertFalse(SignMatcher.matches(["Business center"], .bus))
        XCTAssertFalse(SignMatcher.matches(["Loungewear"], .lounges))
        XCTAssertTrue(SignMatcher.matches(["Shuttle bus →"], .bus))
    }
}

final class TerminalTwoTimingTests: XCTestCase {
    func testVisitFitsOnlyUntilTheLatestStart() {
        // Leave T2 by 15:53 with a 12 min gate walk; 30 min to get there and a 30 min visit.
        XCTAssertEqual(TerminalTwo.leaveBy(gateWalk: 12), ClockTime(15, 53))
        XCTAssertTrue(TerminalTwo.hasTime(now: ClockTime(12, 0), gateWalk: 12))
        XCTAssertTrue(TerminalTwo.hasTime(now: ClockTime(14, 53), gateWalk: 12))
        XCTAssertFalse(TerminalTwo.hasTime(now: ClockTime(14, 54), gateWalk: 12))
    }

    func testStopTimesStepByFifteenMinutesWithinLimits() {
        let latest = ClockTime(16, 59)
        XCTAssertEqual(StopTimes.earlierLeave(latest, earliestAllowed: ClockTime(16, 28))?.description, "16:45")
        XCTAssertEqual(StopTimes.laterLeave(ClockTime(16, 45), latest: latest)?.description, "16:59")
        XCTAssertNil(StopTimes.laterLeave(latest, latest: latest), "Never past the latest leave")
        XCTAssertNil(StopTimes.earlierArrive(ClockTime(15, 0), earliestAllowed: SampleJourney.planning.timelineStart), "Plan starts at 15:00")
        XCTAssertNil(StopTimes.laterArrive(ClockTime(16, 30), latestAllowed: ClockTime(16, 44)), "Keeps at least 15 min")
        XCTAssertEqual(StopTimes.laterArrive(ClockTime(16, 0), latestAllowed: ClockTime(16, 44))?.description, "16:15")
    }

    @MainActor
    func testRouteStepsFollowTheMap() {
        let defaults = UserDefaults(suiteName: "routeSteps")!
        defaults.removePersistentDomain(forName: "routeSteps")
        let store = JourneyStore(walkingData: FixedWalkingData(kmh: nil), defaults: defaults)
        XCTAssertEqual(RouteSteps.steps(for: .direct, store: store).map(\.text), [
            "Follow the Gates 105–109 sign", "Take the stairs at the junction", "Go straight past Gate 104",
            "Turn left at the Gate 105 sign", "Check NH 106 on the gate screen",
        ], "No stops: the Figma direct route")
        XCTAssertEqual(RouteSteps.steps(for: .direct, store: store).first?.remaining, "12 min")
        store.add(.cafe)
        store.add(.anaLounge)
        for choice in RouteChoice.allCases {
            let steps = RouteSteps.steps(for: choice, store: store)
            print("ROUTE \(choice):", steps.map { "[\($0.distance)] \($0.text) (\($0.remaining))" }.joined(separator: " | "))
            XCTAssertEqual(steps.filter { $0.turn == .stop }.map(\.text), [
                "Stop at Curacion Cafe, leave by 16:38", "Stop at ANA LOUNGE, leave by 17:11",
            ])
        }
    }

    @MainActor
    func testStopEditsChangeArrivalAndRouteTogether() {
        let defaults = UserDefaults(suiteName: "planTimes")!
        defaults.removePersistentDomain(forName: "planTimes")
        let store = JourneyStore(walkingData: FixedWalkingData(kmh: nil), defaults: defaults)
        store.setNow(ClockTime(16, 50))
        XCTAssertEqual(store.minutesToSpare, 3, "Slack includes the twelve-minute walk and the planning target")
        store.setNow(ClockTime(12, 0))
        store.add(.cafe)
        store.add(.anaLounge)
        XCTAssertEqual(store.schedule?.arriveAtGate, ClockTime(17, 15))
        store.setTimes(.anaLounge, leave: ClockTime(17, 1))
        XCTAssertEqual(store.schedule?.arriveAtGate, ClockTime(17, 5))
        XCTAssertEqual(store.minutesToSpare, 0)
        XCTAssertTrue(RouteSteps.steps(for: .direct, store: store).contains {
            $0.text == "Stop at ANA LOUNGE, leave by 17:01"
        })
        store.setTimes(.anaLounge, arrive: ClockTime(16, 45))
        XCTAssertEqual(store.times(.anaLounge)?.leave, ClockTime(17, 3))
        XCTAssertEqual(store.schedule?.arriveAtGate, ClockTime(17, 7))
    }

    @MainActor
    func testFirstArrivalEditIncludesTheWalkAndHonorsCurrentTime() {
        let defaults = UserDefaults(suiteName: "firstStopWalk")!
        defaults.removePersistentDomain(forName: "firstStopWalk")
        let store = JourneyStore(walkingData: FixedWalkingData(kmh: nil), defaults: defaults)
        store.add(.anaLounge)
        XCTAssertEqual(store.times(.anaLounge)?.arrive, ClockTime(16, 5))
        store.setTimes(.anaLounge, arrive: ClockTime(16, 0))
        XCTAssertEqual(store.times(.anaLounge)?.arrive, ClockTime(16, 0))
        store.setNow(ClockTime(15, 58))
        XCTAssertEqual(store.times(.anaLounge)?.arrive, ClockTime(16, 3), "Cannot start the walk in the past")
        XCTAssertEqual(store.earliestArrival(for: .anaLounge), ClockTime(16, 3))
        XCTAssertNil(StopTimes.earlierArrive(ClockTime(16, 3), earliestAllowed: ClockTime(16, 3)))
    }

    @MainActor
    func testEarlierLeaveControlIncludesUpdatedWaitAndMinimumVisit() {
        let defaults = UserDefaults(suiteName: "cafeLeaveBounds")!
        defaults.removePersistentDomain(forName: "cafeLeaveBounds")
        let store = JourneyStore(walkingData: FixedWalkingData(kmh: nil), defaults: defaults)
        store.add(.cafe)
        XCTAssertEqual(store.earliestLeave(for: .cafe), ClockTime(16, 28))
        XCTAssertEqual(StopTimes.earlierLeave(ClockTime(16, 38), earliestAllowed: ClockTime(16, 28)), ClockTime(16, 30))
        store.setTimes(.cafe, leave: ClockTime(16, 30))
        XCTAssertEqual(store.times(.cafe)?.leave, ClockTime(16, 30))
        XCTAssertNil(StopTimes.earlierLeave(ClockTime(16, 30), earliestAllowed: ClockTime(16, 28)))
    }

    @MainActor
    func testSkyLoungeGuidanceUsesFourthFloorAndLiftBothWays() {
        let defaults = UserDefaults(suiteName: "skyLoungeRoute")!
        defaults.removePersistentDomain(forName: "skyLoungeRoute")
        let store = JourneyStore(walkingData: FixedWalkingData(kmh: nil), defaults: defaults)
        store.add(.skyLounge)
        XCTAssertEqual(PlaceID.skyLounge.floor, "4F")
        let steps = RouteSteps.steps(for: .direct, store: store)
        XCTAssertTrue(steps.contains { $0.text == "Take the lift to SKY LOUNGE, 4F" && $0.turn == .lift })
        XCTAssertTrue(steps.contains { $0.text == "Take the lift down to 3F" && $0.turn == .lift })
    }

    @MainActor
    func testSitDownAndBusyPlansWarnBeforeAdding() {
        let defaults = UserDefaults(suiteName: "fitWarning")!
        defaults.removePersistentDomain(forName: "fitWarning")
        let store = JourneyStore(walkingData: FixedWalkingData(kmh: nil), defaults: defaults)
        XCTAssertNil(store.fitWarning(for: .sushi), "An empty afternoon fits a sit-down meal")
        store.add(.cafe)
        store.add(.skyLounge)
        XCTAssertEqual(store.fitWarning(for: .sushi)?.title, "A sit-down meal may not fit")
        XCTAssertNil(store.fitWarning(for: .bento), "A quick bite still fits")
        store.add(.bento)
        XCTAssertEqual(store.fitWarning(for: .udon)?.title, "That's a lot to fit in")
        let bento = store.schedule?.stops.first { $0.stop.id == .bento }
        XCTAssertNotNil(bento)
        if let bento { XCTAssertEqual(bento.end - bento.start, 10) }
        store.remove(.bento)
        store.remove(.skyLounge)
        store.add(.sushi)
        let texts = RouteSteps.steps(for: .direct, store: store).map(\.text)
        XCTAssertTrue(texts.contains("Take the lift to Sushi Restaurant, 4F"), "\(texts)")
        XCTAssertTrue(texts.contains("Take the lift down to 3F"), "\(texts)")
    }
}
