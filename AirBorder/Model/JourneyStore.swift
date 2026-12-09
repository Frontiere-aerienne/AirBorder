// SUBSTANTIVE: Applies journey updates and maintains passenger decisions across views.

import Foundation
import SwiftUI
import UIKit

enum AppTab: String, CaseIterable, Identifiable {
    case flight, layover, route, profile
    var id: String { rawValue }

    var title: String {
        switch self {
        case .flight: return "Flight"
        case .layover: return "Layover"
        case .route: return "Route"
        case .profile: return "Profile"
        }
    }

    var symbol: String {
        switch self {
        case .flight: "airplane"
        case .layover: "safari"
        case .route: "map"
        case .profile: "person.crop.circle"
        }
    }
}

/// Figma "Choose a route" options. Minutes are the average walking times for each route.
enum RouteChoice: String, CaseIterable, Codable {
    case direct, stepFree, lessCrowded

    /// Shown on the route card's choice button (Figma "Direct route").
    var menuTitle: String { "\(title) route" }

    var title: String {
        switch self {
        case .direct: return "Direct"
        case .stepFree: return "Step-free"
        case .lessCrowded: return "Less crowded"
        }
    }

    var detail: String {
        switch self {
        case .direct: return "Shortest walk, one set of stairs"
        case .stepFree: return "Lift beside the stairs"
        case .lessCrowded: return "Outer concourse by the windows"
        }
    }

    var averageMinutes: Int {
        switch self {
        case .direct: return 12
        case .stepFree: return 16
        case .lessCrowded: return 15
        }
    }
}

enum HealthConnection: String, Codable {
    case notConnected, connected, removed
}

/// App state for the traveller's journey: selected plan, checkpoints, preferences and walking data.
@MainActor
final class JourneyStore: ObservableObject {
    @Published var tab: AppTab = .flight
    @Published private(set) var plan: Plan { didSet { persist() } }
    @Published private(set) var checklist: JourneyChecklist { didSet { persist() } }
    @Published private(set) var suggestion: PlanSuggestion?
    @Published private(set) var undoPlan: Plan?
    @Published var stepFreeRoutes: Bool {
        didSet {
            persist()
            routeChoice = stepFreeRoutes ? .stepFree : .direct
        }
    }
    @Published var routeChoice: RouteChoice = .direct {
        didSet {
            guard routeChoice != oldValue else { return }
            refreshPlanGuidance()
        }
    }
    @Published var onboardingSeen: Bool { didSet { persist() } }
    @Published var firstName: String { didSet { persist() } }
    @Published var lastName: String { didSet { persist() } }
    @Published var baggagePreference: BaggagePreference? { didSet { persist() } }
    @Published var profilePhoto: UIImage? { didSet { ProfilePhotoStore.save(profilePhoto) } }
    @Published private(set) var toast: ToastMessage?
    /// The traveller's saved trip flight as they last confirmed it (Edit flight details).
    @Published private(set) var tripFlight: TripFlight { didSet { persist() } }
    /// Edits in progress on Edit flight details, applied on Save flight.
    @Published var flightDraft: TripFlight
    /// Flights the traveller typed in on Add a flight › Add manually.
    @Published private(set) var manualFlights: [ManualFlight] { didSet { persist() } }
    /// "+1 checked bag" declared on Extra baggage.
    @Published var extraBagDeclared: Bool { didSet { persist() } }
    /// A 30-minute visit to the Terminal 2 Observation Deck (landside).
    @Published var t2VisitPlanned: Bool { didSet { persist() } }
    private var toastAction: (() -> Void)?
    private var toastExpiry: Task<Void, Never>?
    @Published private(set) var health: HealthConnection { didSet { persist() } }
    @Published private(set) var walkingSpeedKmh: Double?
    @Published private(set) var lastHealthSync: Date?
    @Published var routeStep = 1
    @Published private(set) var gateMapRequest = 0
    @Published private(set) var returningDirectly = false
    /// The camera pop-up on Route is showing; `cameraAllowed` ticks when access is granted.
    @Published var asksForCamera = false
    @Published var cameraAllowed = 0

    /// Airport local time the journey is shown at. The sample journey stays at 12:00.
    @Published private(set) var now: ClockTime
    /// Latest departure-flight report from the flight-status feed.
    @Published private(set) var feed: FlightFeed? { didSet { persist() } }
    /// Alerts the traveller has been shown, keyed by kind.
    @Published private(set) var alerts: [AlertKind: AlertRecord] { didSet { persist() } }
    /// Set when a new alert should open the Alerts screen.
    @Published var alertToPresent: AlertPresentation?
    /// Invalidates old rendered actions across a reset or itinerary change, even
    /// when a new flight happens to reuse the same numeric provider revision.
    private var gateActionGeneration = UUID()

    /// Seeded queue report for Curacion Cafe in the sample journey: the wait is now about 18 min.
    @Published private var driverCafeWait: Int?
    @Published private var driverCafeWaitIsUnavailable = false
    var activeQueueUpdate: QueueUpdate? {
        guard let update = journey.queueUpdate else { return nil }
        if update.stopID == .cafe, let driverCafeWait, hasConcourseCoverage {
            return QueueUpdate(stopID: .cafe, waitMinutes: driverCafeWait)
        }
        return update
    }
    var planTimingUnavailable: Bool {
        driverCafeWaitIsUnavailable && plan.stops.contains { $0.id == .cafe && $0.isPending }
    }
    private var queueUpdateHandled: Bool { didSet { persist() } }

    private let walkingData: WalkingDataSource
    private let defaults: UserDefaults
    private let stateKey: String
    private let suppliedJourney: JourneyDefinition?

    /// Shared with the plan card's one-time hint ("Tap a stop to change its times").
    static let planHintKey = "planHintSeen"

    init(walkingData: WalkingDataSource, defaults: UserDefaults = .standard, reset: Bool = false,
         journey suppliedJourney: JourneyDefinition? = nil) {
        self.walkingData = walkingData
        self.defaults = defaults
        self.suppliedJourney = suppliedJourney
        let key = suppliedJourney.map { "journeyState.v2.\($0.persistenceIdentifier)" } ?? "journeyState.v1"
        self.stateKey = key
        if reset {
            defaults.removeObject(forKey: key)
            defaults.removeObject(forKey: Self.planHintKey)
        }
        let saved = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(SavedState.self, from: $0) }
        let bundledDeparture = (saved?.tripFlight).flatMap { SampleJourney.departure(number: $0.number) }
        let active = suppliedJourney ?? SampleJourney.definition(for: bundledDeparture ?? SampleJourney.outbound)
        let initialTrip = TripFlight(number: active.outbound.number, date: active.outbound.date, purpose: suppliedJourney == nil ? "Business meetings" : "")
        let savedTrip = (saved?.tripFlight).flatMap { selected -> TripFlight? in
            guard selected.number == active.outbound.number,
                  suppliedJourney == nil || selected.date == active.outbound.date else { return nil }
            return selected
        }
        now = active.now
        plan = savedTrip == nil ? Plan() : saved?.plan ?? Plan()
        checklist = (savedTrip == nil ? nil : saved?.checklist) ?? active.checklist ?? .minimal
        stepFreeRoutes = saved?.stepFreeRoutes ?? false
        firstName = saved?.firstName ?? ""
        lastName = saved?.lastName ?? ""
        baggagePreference = saved?.baggagePreference ?? (active.fixture == nil ? nil : .taggedThrough)
        tripFlight = savedTrip ?? initialTrip
        flightDraft = savedTrip ?? initialTrip
        manualFlights = saved?.manualFlights ?? []
        extraBagDeclared = saved?.extraBagDeclared ?? false
        t2VisitPlanned = active.fixture == .hanedaConnection && savedTrip != nil && (saved?.t2VisitPlanned ?? false)
        profilePhoto = reset ? nil : ProfilePhotoStore.load()
        health = saved?.health ?? .notConnected
        queueUpdateHandled = savedTrip != nil && (saved?.queueUpdateHandled ?? false)
        onboardingSeen = saved?.onboardingSeen ?? false
        feed = savedTrip == nil ? nil : saved?.feed
        alerts = savedTrip == nil ? [:] : saved?.alerts ?? [:]
        routeChoice = (saved?.stepFreeRoutes ?? false) ? .stepFree : .direct
        var restoredChecklist = checklist
        restoredChecklist.reconcileGate(gate)
        if restoredChecklist != checklist {
            checklist = restoredChecklist
            clearGateTimingAlerts()
        }
        refreshSuggestion()
    }

    // MARK: Flight status and situations

    /// Explicit journey data wins; prototypes only select from their bundled fixture catalog.
    var journey: JourneyDefinition {
        if let suppliedJourney { return suppliedJourney }
        return SampleJourney.definition(for: SampleJourney.departure(number: tripFlight.number) ?? SampleJourney.outbound)
    }
    var outbound: FlightLeg { journey.outbound }
    var availableDepartures: [FlightLeg] { suppliedJourney.map { [$0.outbound] } ?? SampleJourney.departures }
    var availableTripDates: [String] {
        suppliedJourney.map { $0.outbound.date.isEmpty ? [] : [$0.outbound.date] } ?? TripFlight.dates
    }
    func departure(number: String) -> FlightLeg? {
        let normalized = number.filter { !$0.isWhitespace }.uppercased()
        return availableDepartures.first { $0.number.filter { !$0.isWhitespace }.uppercased() == normalized }
    }
    var inbound: FlightLeg { journey.inbound }
    var isAirportTransfer: Bool { journey.changesAirports }
    var layoverMinutes: Int? { journey.layoverMinutes }

    /// The bundled map only covers the modeled evaluation gate assignments.
    var hasConcourseCoverage: Bool {
        journey.fixture == .hanedaConnection && SampleJourney.mapGateAssignments.contains(gate)
    }

    var hasPlanningCoverage: Bool {
        !isAirportTransfer && journey.planning != nil && !gate.isEmpty
            && (journey.fixture == .hanedaConnection ? hasConcourseCoverage : gate == outbound.departureGate)
    }

    var gateArrivalTarget: ClockTime? { hasPlanningCoverage ? journey.planning?.gateArrivalTarget : nil }

    /// The gate to show everywhere: the feed's latest gate, or the one on the ticket.
    var gate: String {
        if let reported = feed?.gate, !reported.isEmpty { return reported }
        return outbound.departureGate
    }

    var gateAssignmentRevision: Int { feed?.assignmentRevision ?? 0 }

    struct GateAssignment: Hashable {
        let code: String
        let revision: Int
        let generation: UUID
    }

    var gateAssignment: GateAssignment {
        GateAssignment(code: gate, revision: gateAssignmentRevision, generation: gateActionGeneration)
    }

    var previousGate: String { feed?.previousGate ?? outbound.departureGate }

    var conditionInputs: ConditionInputs {
        let directWalk = knownGateWalkMinutes(for: routeChoice)
        let leave: ClockTime? = schedule.flatMap { timed in
            guard let target = gateArrivalTarget else { return nil }
            if timed.stops.isEmpty || planTimingUnavailable {
                return directWalk.map { target - $0 }
            }
            return min(timed.leave, target - timed.walkToGate)
        }
        return ConditionInputs(
            now: now,
            ticketGate: outbound.departureGate,
            feed: feed,
            gateCloses: outbound.gateCloses,
            walkToGate: directWalk,
            leaveBy: leave,
            atGate: checklist.confirmedGate == gate,
            departsFromAnotherAirport: isAirportTransfer
        )
    }

    /// Situations that hold right now, most urgent first.
    var conditions: [JourneyCondition] { JourneyConditions.evaluate(conditionInputs) }
    var primaryCondition: JourneyCondition? { conditions.first }

    /// A gate update can coexist with a time-sensitive return decision.
    var timingCondition: JourneyCondition? {
        conditions.first {
            switch $0 {
            case .returnNow, .boardingAtRisk, .arrivesAfterClosure: true
            default: false
            }
        }
    }

    var hasTimingSituation: Bool { timingCondition != nil }

    func canOpenPlanRoute(for assignment: GateAssignment) -> Bool {
        assignment == gateAssignment && !isAirportTransfer && !hasTimingSituation && !gateHasClosed
    }

    private var gateHasClosed: Bool { outbound.gateCloses.map { now >= $0 } ?? false }

    private var isAfterClosure: Bool {
        if case .arrivesAfterClosure = primaryCondition { return true }
        return false
    }

    /// "Boarding soon" from 30 minutes before boarding.
    var flightStatus: String {
        journey.boarding.map { now >= $0 - 30 ? "Boarding soon" : outbound.status } ?? outbound.status
    }

    /// Sets the airport time the journey is shown at (sample data and tests).
    func setNow(_ time: ClockTime) {
        now = time
        refreshSuggestion()
        refreshAlerts()
    }

    /// A departure-flight report arrived from the feed.
    func receive(_ report: FlightFeed) {
        guard report.flightID.map({ $0 == outbound.id }) ?? (journey.fixture != nil),
              let reportedGate = report.gate, !reportedGate.isEmpty,
              feed.map({ report.receivedAt >= $0.receivedAt }) ?? true else { return }
        if reportedGate == gate {
            if feed == nil { feed = report }
            return
        }
        var update = report
        update.previousGate = gate
        update.assignmentRevision = gateAssignmentRevision + 1
        checklist.reopenGate()
        routeStep = 1
        alerts.removeValue(forKey: .gateChange)
        alerts.removeValue(forKey: .returnNow)
        alerts.removeValue(forKey: .boardingAtRisk)
        feed = update
        refreshSuggestion()
        refreshAlerts()
    }

    private func clearGateTimingAlerts() {
        alerts.removeValue(forKey: .returnNow)
        alerts.removeValue(forKey: .boardingAtRisk)
    }

    /// The sample journey's gate update: Gate 108A, reported a short while after the app opens.
    func startSampleFeed(after delay: Duration) {
        guard feed == nil, let updatedGate = journey.syntheticGateUpdate else { return refreshAlerts() }
        let departure = tripFlight
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard feed == nil, tripFlight == departure else { return }
            receive(FlightFeed(gate: updatedGate, receivedAt: now, flightID: outbound.id))
        }
    }

    /// Records alerts for situations that just began and asks to show the most urgent new one.
    func refreshAlerts() {
        let active = conditions
        var newest: AlertPresentation?
        for condition in active.reversed() {
            guard let kind = condition.alertKind, alerts[kind] == nil else { continue }
            let issued = kind == .gateChange ? (feed?.receivedAt ?? now) : now
            alerts[kind] = AlertRecord(issuedAt: issued)
            newest = alertPresentation(for: kind)
        }
        if case .arrivesAfterClosure = active.first {
            alertToPresent = nil
        } else if let newest {
            alertToPresent = newest
        }
    }

    func alertPresentation(for kind: AlertKind) -> AlertPresentation? {
        alerts[kind].map {
            AlertPresentation(kind: kind, assignment: gateAssignment, recordID: $0.id, gate: gate, previousGate: previousGate,
                              issuedAt: $0.issuedAt, closes: outbound.gateCloses, flightDate: outbound.date)
        }
    }

    func isCurrent(_ presentation: AlertPresentation) -> Bool {
        alertPresentation(for: presentation.kind) == presentation &&
            conditions.contains { $0.alertKind == presentation.kind } &&
            !gateHasClosed && !isAfterClosure
    }

    func alertSeen(_ presentation: AlertPresentation) {
        let kind = presentation.kind
        guard isCurrent(presentation), var record = alerts[kind], record.firstSeen == nil else { return }
        record.firstSeen = Date()
        alerts[kind] = record
    }

    /// "Heading to the gate": the traveller acted on the alert.
    func acknowledge(_ kind: AlertKind) {
        alerts[kind]?.acknowledged = true
    }

    @discardableResult
    func acknowledge(_ presentation: AlertPresentation) -> Bool {
        guard isCurrent(presentation) else { return false }
        acknowledge(presentation.kind)
        return true
    }

    // MARK: Walking

    var pace: WalkingPace {
        WalkingEstimate.pace(walks: journey.airportWalks, healthKmh: health == .connected ? walkingSpeedKmh : nil)
    }

    var schedule: Schedule? { schedule(for: routeChoice) }

    func schedule(for choice: RouteChoice) -> Schedule? {
        guard hasPlanningCoverage, let context = journey.planning,
              let directWalk = knownGateWalkMinutes(for: choice) else { return nil }
        let timedPlan = applyingPendingQueueUpdate(to: plan)
        return PlanEngine.schedule(timedPlan, pace: pace, context: context,
                                   directWalk: directWalk,
                                   gateWalkAdjustment: gateWalkAdjustment(for: choice), notBefore: now)
    }

    var guidesDirectlyToGate: Bool { returningDirectly || hasTimingSituation }

    func guidanceSchedule(for choice: RouteChoice) -> Schedule? {
        guard hasPlanningCoverage, let context = journey.planning,
              let directWalk = knownGateWalkMinutes(for: choice) else { return nil }
        if guidesDirectlyToGate {
            return PlanEngine.schedule(Plan(), pace: pace, context: context, directWalk: directWalk)
        }
        var guidance = schedule(for: choice)
        guidance?.timingAvailable = !planTimingUnavailable
        return guidance
    }

    func openRoute(directToGate: Bool = false) {
        returningDirectly = directToGate
        routeStep = 1
        tab = .route
    }

    var canOpenGateMap: Bool { !isAirportTransfer && !gate.isEmpty }

    func openGateMap() {
        guard canOpenGateMap else { return }
        gateMapRequest += 1
        tab = .route
    }

    func finishRoute() {
        returningDirectly = false
        routeStep = 1
        tab = .flight
    }

    private func gateWalkAdjustment(for choice: RouteChoice) -> Int {
        guard let chosen = knownGateWalkMinutes(for: choice),
              let base = knownGateWalkMinutes(for: .direct) else { return 0 }
        return chosen - base
    }

    func walkMinutes(_ from: PlaceID, _ to: PlaceID) -> Int? {
        guard hasPlanningCoverage else { return nil }
        return journey.planning?.walkMinutes(from, to, pace: pace)
    }

    /// Walk from a venue back to the gate, as on the Layover cards and Return to gate screens (4, 6 and 8 min on average).
    func venueToGateMinutes(_ place: PlaceID) -> Int {
        let average: Int = switch place {
        case .anaLounge: 4
        case .cafe: 6
        case .bento: 3
        case .udon: 7
        case .sushi: 6
        default: 8
        }
        return WalkingTimes.minutes(average: average, pace: pace)
    }

    /// Walk from here to the gate on the chosen route.
    var gateWalkMinutes: Int { gateWalkMinutes(for: routeChoice) }

    func gateWalkMinutes(for choice: RouteChoice) -> Int {
        WalkingTimes.minutes(average: choice.averageMinutes, pace: pace)
    }

    func knownGateWalkMinutes(for choice: RouteChoice) -> Int? {
        guard hasPlanningCoverage else { return nil }
        if hasConcourseCoverage { return gateWalkMinutes(for: choice) }
        return choice == .direct ? journey.planning?.walkMinutes(.start, .gate, pace: pace) : nil
    }

    var healthAvailable: Bool { walkingData.isAvailable }

    func connectHealth() async {
        do {
            try await walkingData.requestAccess()
            health = .connected
            await refreshWalkingSpeed()
        } catch {
            health = .notConnected
        }
    }

    func refreshWalkingSpeed() async {
        guard health == .connected else { return }
        walkingSpeedKmh = try? await walkingData.averageWalkingSpeedKmh()
        lastHealthSync = Date()
        refreshSuggestion()
    }

    func removeHealth() {
        health = .removed
        walkingSpeedKmh = nil
        lastHealthSync = nil
        refreshSuggestion()
    }

    // MARK: Plan

    private func orderedStops(_ stops: [PlanStop]) -> [PlanStop] {
        guard let context = journey.planning else { return stops }
        func requestedArrival(_ stop: PlanStop) -> ClockTime {
            stop.arrive ?? context.preferredArrivals[stop.id] ?? context.planStart
        }
        return stops.enumerated().sorted { left, right in
            let first = requestedArrival(left.element)
            let second = requestedArrival(right.element)
            return first == second ? left.offset < right.offset : first < second
        }.map { $0.element }
    }

    func add(_ stop: PlanStop) {
        if let index = plan.index(of: stop.id) {
            guard !plan.stops[index].isPending else { return }
            // Explicitly choosing this venue again starts a new visit; the driver
            // cannot turn a completed visit back into a pending stop.
            var revisit = stop
            revisit.resolution = nil
            plan.stops[index] = revisit
        } else {
            plan.stops.append(stop)
        }
        clearUndo()
        if let update = activeQueueUpdate, stop.id == update.stopID {
            queueUpdateHandled = stop.waitMinutes == update.waitMinutes
        }
        plan.stops = orderedStops(plan.stops)
        refreshPlanGuidance()
    }

    func receiveDriverCafeWait(_ minutes: Int?) {
        let unavailable = minutes == nil
        guard driverCafeWaitIsUnavailable != unavailable || minutes.map({ $0 != driverCafeWait }) == true else { return }
        if let minutes, minutes != driverCafeWait {
            driverCafeWait = minutes
            queueUpdateHandled = plan.stops.first(where: { $0.id == .cafe })?.waitMinutes == minutes
            clearUndo()
        }
        // Keep the underlying route order. Stop and gate timing become unavailable while the wait is unknown.
        driverCafeWaitIsUnavailable = unavailable
        refreshSuggestion()
        refreshAlerts()
    }

    func clearDriverCafeWait() {
        guard driverCafeWait != nil || driverCafeWaitIsUnavailable else { return }
        driverCafeWait = nil
        driverCafeWaitIsUnavailable = false
        queueUpdateHandled = plan.stops.first(where: { $0.id == .cafe })?.waitMinutes == activeQueueUpdate?.waitMinutes
        clearUndo()
        refreshSuggestion()
        refreshAlerts()
    }

    func fittingCafe(waitMinutes: Int) -> (stop: PlanStop, arrival: ClockTime)? {
        guard !driverCafeWaitIsUnavailable, driverCafeWait == waitMinutes,
              !plan.contains(.cafe), !hasTimingSituation, !returningDirectly, !isAirportTransfer,
              checklist.steps.first(where: { $0.id == "gate" })?.state != .confirmed,
              let closes = outbound.gateCloses else { return nil }
        var cafe = PlanStop.cafe
        cafe.waitMinutes = waitMinutes
        var proposed = plan
        proposed.stops.append(cafe)
        proposed.stops = orderedStops(proposed.stops)
        guard hasConcourseCoverage, let context = journey.planning, let schedule,
              let scheduled = PlanEngine.schedule(proposed, pace: pace, context: context,
                                            gateWalkAdjustment: gateWalkAdjustment(for: routeChoice), notBefore: now) else { return nil }
        // Offer an addition only when it fits without moving an existing visit.
        let remaining = scheduled.stops.filter { $0.stop.id != .cafe }
        guard zip(remaining, schedule.stops).allSatisfy({ candidate, current in
            candidate.stop.id == current.stop.id && candidate.start == current.start && candidate.end == current.end
        }), scheduled.arriveAtGate <= min(closes, context.gateArrivalTarget) else { return nil }
        return (cafe, scheduled.arriveAtGate)
    }

    func remove(_ id: PlaceID) {
        clearUndo()
        plan.stops.removeAll { $0.id == id }
        refreshPlanGuidance()
    }

    /// Keep the selected stop as saved journey history, but stop scheduling it.
    /// This shares the traveler's action with Flight, Plan, Map, Camera and relaunch recovery.
    func resolveStop(_ id: PlaceID, as resolution: StopResolution) {
        guard let index = plan.index(of: id), plan.stops[index].isPending else { return }
        clearUndo()
        plan.stops[index].resolution = resolution
        refreshPlanGuidance()
    }

    /// Resolve the displayed stop times from the same schedule that drives gate guidance.
    func times(_ id: PlaceID) -> (arrive: ClockTime, leave: ClockTime, latest: ClockTime)? {
        guard !planTimingUnavailable else { return nil }
        guard let timed = schedule, let target = gateArrivalTarget,
              let index = timed.stops.firstIndex(where: { $0.stop.id == id }) else { return nil }
        let stop = timed.stops[index]
        let downstream = timed.arriveAtGate - stop.end
        return (stop.start, stop.end, target - downstream)
    }

    func earliestArrival(for id: PlaceID) -> ClockTime? {
        guard let stops = schedule?.stops, let index = stops.firstIndex(where: { $0.stop.id == id }) else { return nil }
        let departure = index == 0 ? now : stops[index - 1].end
        return max(journey.planning?.timelineStart ?? departure, departure + stops[index].walkFromPrevious)
    }

    func earliestLeave(for id: PlaceID) -> ClockTime? {
        guard let stop = schedule?.stops.first(where: { $0.stop.id == id }) else { return nil }
        return stop.start + stop.stop.waitMinutes + PlanEngine.minimumVisit
    }

    func canLeave(_ id: PlaceID, at leave: ClockTime) -> Bool {
        earliestLeave(for: id).map { leave >= $0 } ?? false
    }

    func setTimes(_ id: PlaceID, arrive: ClockTime? = nil, leave: ClockTime? = nil) {
        guard let index = plan.index(of: id), let current = times(id) else { return }
        let update = activeQueueUpdate
        let wait = id == update?.stopID && !queueUpdateHandled
            ? update?.waitMinutes ?? plan.stops[index].waitMinutes : plan.stops[index].waitMinutes
        let newVisit = leave.map { $0 - current.arrive - wait } ?? plan.stops[index].plannedVisitMinutes
        guard newVisit >= PlanEngine.minimumVisit else { return }
        clearUndo()
        if let arrive { plan.stops[index].arrive = arrive }
        plan.stops[index].visitMinutes = newVisit
        plan.stops[index].leave = nil
        plan.stops = orderedStops(plan.stops)
        refreshPlanGuidance()
    }

    /// Restore the removed stop without replacing edits to other stops.
    func removeWithUndo(_ id: PlaceID) {
        guard let index = plan.index(of: id) else { return }
        let stop = plan.stops[index]
        remove(id)
        showToast(ToastMessage(text: "Removed \(stop.name)", action: "Undo")) { [weak self] in
            guard let self, !self.plan.contains(id) else { return }
            self.plan.stops.insert(stop, at: min(index, self.plan.stops.count))
            self.plan.stops = self.orderedStops(self.plan.stops)
            self.refreshPlanGuidance()
        }
    }

    private func refreshPlanGuidance() {
        routeStep = 1
        refreshSuggestion()
        refreshAlerts()
    }

    /// Compare the proposed stop using the same arrival calculation as the plan.
    func fitWarning(for stop: PlanStop) -> (title: String, message: String)? {
        guard !planTimingUnavailable, stop.id != .cafe || !driverCafeWaitIsUnavailable else { return nil }
        var proposed = plan
        proposed.stops.append(stop)
        proposed = applyingPendingQueueUpdate(to: proposed)
        proposed.stops = orderedStops(proposed.stops)
        guard hasPlanningCoverage, let context = journey.planning,
              knownGateWalkMinutes(for: routeChoice) != nil, let arrival = PlanEngine.schedule(proposed, pace: pace, context: context,
                                                gateWalkAdjustment: gateWalkAdjustment(for: routeChoice),
                                                notBefore: now)?.arriveAtGate,
              arrival > context.gateArrivalTarget,
              stop.id.meal?.sitDown == true || plan.stops.count >= 3 else { return nil }
        let message = "Estimated arrival at Gate \(gate) is \(arrival). Aim to be there by \(context.gateArrivalTarget)."
        return (stop.id.meal?.sitDown == true ? "A sit-down meal may not fit" : "That's a lot to fit in", message)
    }

    /// Positive slack is measured against the planning target, after the remaining route.
    var minutesToSpare: Int? {
        guard !planTimingUnavailable, let schedule, let target = gateArrivalTarget else { return nil }
        let arrival = schedule.stops.isEmpty ? now + schedule.walkToGate : max(now, schedule.leave) + schedule.walkToGate
        return target - arrival
    }

    /// Requested start times can conflict with the preceding walk or stop.
    func overlapping(_ id: PlaceID) -> [PlanStop] {
        guard let stops = schedule?.stops, let index = stops.firstIndex(where: { $0.stop.id == id }) else { return [] }
        if index > 0, let requested = stops[index].stop.arrive, requested < stops[index].start {
            return [stops[index - 1].stop]
        }
        return stops.dropFirst(index + 1).prefix(1).compactMap { following in
            guard let requested = following.stop.arrive, requested < following.start else { return nil }
            return following.stop
        }
    }

    func replacePlan(with edited: Plan) {
        clearUndo()
        plan = edited
        refreshPlanGuidance()
    }

    func applySuggestion() {
        guard let suggestion, suggestion.basePlan == plan else { return refreshSuggestion() }
        undoPlan = plan
        plan = suggestion.proposed
        queueUpdateHandled = true
        refreshPlanGuidance()
        showToast(ToastMessage(text: "Plan updated", action: "Undo")) { [weak self] in
            self?.undoSuggestion()
        }
    }

    /// Keeps the selected stops as they are. The longer queue still counts toward the timing.
    func keepPlan() {
        guard let suggestion, suggestion.basePlan == plan else { return refreshSuggestion() }
        plan = PlanEngine.applying(suggestion.update, to: plan)
        queueUpdateHandled = true
        refreshPlanGuidance()
    }

    func undoSuggestion() {
        guard let previous = undoPlan else { return }
        undoPlan = nil
        plan = previous
        queueUpdateHandled = false
        refreshPlanGuidance()
    }

    func clearUndo() { undoPlan = nil }

    private func applyingPendingQueueUpdate(to plan: Plan) -> Plan {
        guard !queueUpdateHandled, let update = activeQueueUpdate else { return plan }
        return PlanEngine.applying(update, to: plan)
    }

    /// Recomputes from the active plan; a suggestion for an older plan is dropped.
    private func refreshSuggestion() {
        guard hasPlanningCoverage, let context = journey.planning, let update = activeQueueUpdate,
              knownGateWalkMinutes(for: routeChoice) != nil, !driverCafeWaitIsUnavailable, !queueUpdateHandled, plan.contains(update.stopID) else {
            suggestion = nil
            return
        }
        suggestion = PlanEngine.suggestion(for: plan, update: update, pace: pace, context: context,
                                           gateWalkAdjustment: gateWalkAdjustment(for: routeChoice), notBefore: now)
    }

    // MARK: Journey steps

    func confirmStep(_ id: String, displayedGate: GateAssignment? = nil) {
        guard id != "gate" || displayedGate == gateAssignment else { return }
        checklist.confirm(id, departureGate: displayedGate?.code)
        refreshAlerts()
    }
    func skipStep(_ id: String) { checklist.skip(id) }
    func undoStep() { checklist.undo() }

    // MARK: Preferences

    func resetPreferences() {
        gateActionGeneration = UUID()
        stepFreeRoutes = false
        baggagePreference = journey.fixture == nil ? nil : .taggedThrough
        plan = Plan()
        undoPlan = nil
        checklist = journey.checklist ?? .minimal
        queueUpdateHandled = false
        routeStep = 1
        UserDefaults.standard.removeObject(forKey: Self.planHintKey)
        refreshSuggestion()
        refreshAlerts()
        showToast(ToastMessage(text: "Trip preferences reset"))
    }

    // MARK: Saved flights

    func beginEditingFlight() { flightDraft = tripFlight }
    func saveFlightDraft() {
        guard let selected = departure(number: flightDraft.number),
              availableTripDates.isEmpty || availableTripDates.contains(flightDraft.date) else { return }
        let changedLeg = selected.id != outbound.id || tripFlight.date != flightDraft.date
        tripFlight = flightDraft
        if changedLeg {
            gateActionGeneration = UUID()
            checklist = journey.checklist ?? .minimal
            plan = Plan()
            undoPlan = nil
            queueUpdateHandled = false
            t2VisitPlanned = false
            feed = nil
            alerts = [:]
            alertToPresent = nil
            returningDirectly = false
            routeStep = 1
        }
        refreshSuggestion()
        refreshAlerts()
    }
    func addManualFlight(_ flight: ManualFlight) { manualFlights.append(flight) }

    // MARK: Toasts (Figma section "Toasts")

    func showToast(_ message: ToastMessage, action: (() -> Void)? = nil) {
        toastExpiry?.cancel()
        toast = message
        toastAction = action
        // Leave time to read the changed plan before choosing Undo.
        let duration: Duration = action == nil ? .seconds(4) : .seconds(12)
        toastExpiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard !Task.isCancelled else { return }
            self?.toast = nil
            self?.toastAction = nil
        }
    }

    func performToastAction() {
        toastExpiry?.cancel()
        let action = toastAction
        toast = nil
        toastAction = nil
        action?()
    }

    // MARK: Persistence

    private struct SavedState: Codable {
        var plan: Plan
        var checklist: JourneyChecklist
        var stepFreeRoutes: Bool
        var firstName: String?
        var lastName: String?
        var baggagePreference: BaggagePreference?
        var tripFlight: TripFlight?
        var manualFlights: [ManualFlight]?
        var extraBagDeclared: Bool?
        var t2VisitPlanned: Bool?
        var health: HealthConnection
        var queueUpdateHandled: Bool
        var onboardingSeen: Bool?
        var feed: FlightFeed?
        var alerts: [AlertKind: AlertRecord]?
    }

    private func persist() {
        let state = SavedState(
            plan: plan,
            checklist: checklist,
            stepFreeRoutes: stepFreeRoutes,
            firstName: firstName,
            lastName: lastName,
            baggagePreference: baggagePreference,
            tripFlight: tripFlight,
            manualFlights: manualFlights,
            extraBagDeclared: extraBagDeclared,
            t2VisitPlanned: t2VisitPlanned,
            health: health,
            queueUpdateHandled: queueUpdateHandled,
            onboardingSeen: onboardingSeen,
            feed: feed,
            alerts: alerts
        )
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: stateKey)
        }
    }
}

/// The traveller's profile photo, kept in the app's Documents folder on this iPhone.
enum ProfilePhotoStore {
    private static var url: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("profile-photo.jpg")
    }

    static func load() -> UIImage? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    static func save(_ image: UIImage?) {
        guard let url else { return }
        if let data = image?.jpegData(compressionQuality: 0.85) {
            try? data.write(to: url, options: .completeFileProtection)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Editable details of the saved trip flight (Figma "Edit flight details").
struct TripFlight: Codable, Equatable {
    var number: String
    var date: String
    var purpose: String

    static let sample = TripFlight(number: SampleJourney.outbound.number, date: SampleJourney.outbound.date, purpose: "Business meetings")
    static let flights = SampleJourney.departures.map { ($0.number, "\($0.from.code) → \($0.to.code)") }
    static let dates = ["2026-10-15", "2026-10-16", "2026-10-17"]
    static let purposes = ["Business meetings", "Tourism", "Transit"]

    var route: String { Self.flights.first { $0.0 == number }?.1 ?? "" }
}

/// A flight typed in by the traveller. Only what they entered is stored; no live status is shown.
struct ManualFlight: Codable, Hashable, Identifiable {
    var id = UUID()
    let number: String
    let date: String
}

enum TripDate {
    private static func parse(_ iso: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return formatter.date(from: iso)
    }

    static func isValid(_ iso: String) -> Bool { parse(iso) != nil }

    /// "15 Oct", "15 Oct 2026", "15 October 2026", "15 OCT".
    static func format(_ iso: String, _ pattern: String) -> String {
        guard let date = parse(iso) else { return iso }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
