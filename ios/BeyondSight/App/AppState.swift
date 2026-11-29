import Foundation
import Combine
import SwiftUI
import BeyondSightPhysics

/// Central application coordinator linking live iOS sensors, AR room geometry,
/// and the `BeyondSightPhysics` localization & RTI engine.
@MainActor
final class AppState: ObservableObject {
    // MARK: - Live Sensor Services
    let bleScanner = BLEScannerService()
    let localNetwork = LocalNetworkService()
    let motionGate = MotionGateService()
    let poseTracker = ARPoseTracker()
    let csiBridge = CSIBridgeClient()

    // MARK: - Core Physics Engines
    private let localizer = EmitterLocalizer(minSamplesRequired: 6, minBaselineMeters: 0.75)
    private let linkProcessor = RFLinkProcessor(varianceWindowSeconds: 3.0)
    private let rtiSolver = RTISolver()

    // MARK: - Published UI State
    @Published var floorPlan: FloorPlan = FloorPlan(name: "Live Space (Scan Room for Walls)")
    @Published var receiverPosition: Point2D = .zero
    @Published var receiverHeading: Double = 0.0
    @Published var emitters: [String: RFEmitter] = [:]
    @Published var activeLinks: [RFLinkState] = []
    @Published var rtiFrame: RTIFrame?
    @Published var rtiMode: RTIMode = .variance
    @Published var isBaselinesLocked: Bool = false
    @Published var selectedEmitterID: String?
    @Published var fieldSamples: [FieldVoxelSample] = []
    @Published var pathLossFit: PathLossFit?
    @Published var manualRoomCorners: [Point2D] = []
    @Published var statusBanner: String = "Starting live 2.4 GHz BLE + Bonjour passive sensing…"

    // Per-emitter walk-around samples for synthetic-aperture localization & path-loss fitting.
    private var walkSamples: [String: [RFSample]] = [:]
    private var rtiTimer: Timer?
    private var lastLocalizationRun: TimeInterval = 0
    private var cancellables: Set<AnyCancellable> = []

    init() {
        forwardServiceUpdates()
        wireCallbacks()
        startLiveSensors()
        startPhysicsLoop()
    }

    // MARK: - Live Sensor Lifecycle

    func startLiveSensors() {
        bleScanner.startScanning()
        localNetwork.startBrowsing()
        motionGate.start()
        statusBanner = "Scanning ambient 2.4 GHz BLE & local IoT beacons…"
    }

    func resetLiveSession() {
        linkProcessor.reset()
        rtiSolver.invalidateCache()
        isBaselinesLocked = false
        emitters.removeAll()
        activeLinks.removeAll()
        walkSamples.removeAll()
        fieldSamples.removeAll()
        pathLossFit = nil
        selectedEmitterID = nil
        rtiFrame = nil
        poseTracker.resetTrajectory()
        statusBanner = "Live RF session cleared — rediscovering nearby emitters…"
    }

    // MARK: - Calibration & Room Actions

    func calibrateEmptyRoomBaseline() {
        linkProcessor.lockBaselines()
        isBaselinesLocked = true
        if rtiMode == .variance {
            rtiMode = .fused
        }
        statusBanner = "Empty-room RF baseline locked (Fused Shadow + Variance RTI)"
    }

    func unlockAdaptiveBaseline() {
        linkProcessor.unlockBaselines()
        isBaselinesLocked = false
        statusBanner = "Adaptive baseline active — no empty-room calibration needed"
    }

    func applyScannedFloorPlan(_ plan: FloorPlan) {
        floorPlan = plan
        rtiSolver.invalidateCache()
        recomputeAllLocalizations(force: true)
        statusBanner = "RoomPlan mapped: \(plan.walls.count) walls, \(plan.doors.count) doors"
    }

    func addManualRoomCorner() {
        manualRoomCorners.append(receiverPosition)
        rebuildFloorPlanFromManualCorners()
    }

    func clearManualRoomCorners() {
        manualRoomCorners.removeAll()
        floorPlan = FloorPlan(name: "Live Space (Scan Room for Walls)")
        rtiSolver.invalidateCache()
    }

    /// Manually pins or moves an emitter to a specific 2D floorplan coordinate and locks it as a stationary anchor.
    func pinEmitter(id: String, at point: Point2D) {
        guard var emitter = emitters[id] else { return }
        emitter.position = point
        emitter.positionUncertaintyMeters = 0.25
        emitter.isStationaryAnchor = true
        emitter.isUserLocked = true
        emitters[id] = emitter
        rtiSolver.invalidateCache()
        recomputePathLossFit()
        statusBanner = "Pinned \(emitter.name) at (\(String(format: "%.1f", point.x))m, \(String(format: "%.1f", point.y))m)"
    }

    func toggleAnchorStatus(id: String) {
        guard var emitter = emitters[id] else { return }
        emitter.isStationaryAnchor.toggle()
        emitters[id] = emitter
        rtiSolver.invalidateCache()
    }

    func recomputePathLossFit() {
        guard let eid = selectedEmitterID,
              let emitter = emitters[eid],
              let pos = emitter.position,
              let samples = walkSamples[eid] else {
            pathLossFit = nil
            return
        }
        pathLossFit = PathLossAnalyzer.fit(samples: samples, emitterPosition: pos, floorPlan: floorPlan)
    }

    func exportSessionJSON() -> String {
        struct ExportPayload: Codable {
            let exportedAt: Date
            let floorPlan: FloorPlan
            let receiverPosition: Point2D
            let emitters: [RFEmitter]
            let activeLinks: [RFLinkState]
            let fieldSampleCount: Int
        }
        let payload = ExportPayload(
            exportedAt: Date(),
            floorPlan: floorPlan,
            receiverPosition: receiverPosition,
            emitters: Array(emitters.values),
            activeLinks: activeLinks,
            fieldSampleCount: fieldSamples.count
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(payload), let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    var sortedEmitters: [RFEmitter] {
        emitters.values.sorted { lhs, rhs in
            if lhs.isUserLocked != rhs.isUserLocked {
                return lhs.isUserLocked
            }
            if lhs.isStationaryAnchor != rhs.isStationaryAnchor {
                return lhs.isStationaryAnchor
            }
            return lhs.lastRSSI > rhs.lastRSSI
        }
    }

    /// Active anchors fed into the RTI & Fresnel Radar (prefers locked/localized stationary emitters,
    /// capped to the top 14 strongest active beacons so the radar stays responsive and readable).
    var stationaryAnchors: [RFEmitter] {
        let now = Date()
        let fresh = emitters.values.filter { emitter in
            emitter.isStationaryAnchor &&
            emitter.position != nil &&
            now.timeIntervalSince(emitter.lastSeen) < 20.0
        }
        return Array(
            fresh.sorted { lhs, rhs in
                if lhs.isUserLocked != rhs.isUserLocked { return lhs.isUserLocked }
                return lhs.lastRSSI > rhs.lastRSSI
            }.prefix(14)
        )
    }

    // MARK: - Private Wiring & Physics Tick

    private func forwardServiceUpdates() {
        bleScanner.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        localNetwork.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        motionGate.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        poseTracker.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        csiBridge.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    private func wireCallbacks() {
        bleScanner.onObservation = { [weak self] obs in
            Task { @MainActor in
                self?.handleLiveBLEObservation(obs)
            }
        }

        poseTracker.onPoseUpdate = { [weak self] floorPt, heading in
            Task { @MainActor in
                guard let self else { return }
                self.receiverPosition = floorPt
                self.receiverHeading = heading
            }
        }

        csiBridge.onPacket = { [weak self] packet in
            Task { @MainActor in
                self?.handleCSIPacket(packet)
            }
        }
    }

    private func handleLiveBLEObservation(_ obs: BLEObservation) {
        let tx = obs.txPowerHint ?? -59.0
        var emitter: RFEmitter
        if let existing = emitters[obs.emitterID] {
            emitter = existing
        } else {
            // Assign a deterministic initial radial estimate from log-distance path loss
            // so live links & RTI render immediately even before walking with ARKit/RoomPlan.
            let initPos = initialRadialEstimate(emitterID: obs.emitterID, rssi: obs.rssi, txPower: tx)
            let autoAnchor = obs.kind.likelyStationary || obs.rssi >= -78.0
            emitter = RFEmitter(
                id: obs.emitterID,
                name: obs.name,
                vendor: obs.vendor,
                kind: obs.kind,
                position: initPos,
                positionUncertaintyMeters: 2.5,
                txPowerAt1m: tx,
                isStationaryAnchor: autoAnchor && obs.kind != .wearable
            )
        }

        emitter.lastRSSI = obs.rssi
        emitter.lastSeen = Date()
        emitter.sampleCount += 1
        if emitter.name.hasPrefix("RF Beacon") && !obs.name.hasPrefix("RF Beacon") {
            emitter.name = obs.name
        }
        emitters[obs.emitterID] = emitter

        if selectedEmitterID == nil {
            selectedEmitterID = obs.emitterID
        }

        // Feed stationary link processor for Fresnel motion & RTI
        linkProcessor.ingest(
            emitterID: obs.emitterID,
            rssi: obs.rssi,
            timestamp: obs.timestamp,
            phoneIsStationary: motionGate.isStationary
        )

        // Record pose-stamped sample for synthetic-aperture localization & RF field painting
        let rfSample = RFSample(
            emitterID: obs.emitterID,
            timestamp: obs.timestamp,
            rssi: obs.rssi,
            receiverPosition: receiverPosition,
            txPowerHint: obs.txPowerHint
        )
        var history = walkSamples[obs.emitterID] ?? []
        if let last = history.last {
            if last.receiverPosition.distance(to: receiverPosition) >= 0.15 || obs.timestamp - last.timestamp >= 0.8 {
                history.append(rfSample)
                if history.count > 120 { history.removeFirst(history.count - 120) }
                walkSamples[obs.emitterID] = history
            }
        } else {
            walkSamples[obs.emitterID] = [rfSample]
        }

        if obs.emitterID == selectedEmitterID {
            let crossings = emitter.position.map { floorPlan.wallCrossings(from: receiverPosition, to: $0).count } ?? 0
            if let lastField = fieldSamples.last, lastField.position.distance(to: receiverPosition) < 0.2 {
                // Avoid spamming identical spots
            } else {
                fieldSamples.append(
                    FieldVoxelSample(
                        position: receiverPosition,
                        meanRSSI: obs.rssi,
                        emitterID: obs.emitterID,
                        wallCrossings: crossings,
                        timestamp: obs.timestamp
                    )
                )
                if fieldSamples.count > 300 { fieldSamples.removeFirst(fieldSamples.count - 300) }
            }
        }

        if obs.timestamp - lastLocalizationRun >= 1.5 {
            lastLocalizationRun = obs.timestamp
            recomputeAllLocalizations(force: false)
        }
    }

    /// Deterministic radial placement from log-distance path loss before AR walk triangulation refines bearing.
    private func initialRadialEstimate(emitterID: String, rssi: Double, txPower: Double) -> Point2D {
        let exponent = 2.4
        let rawDist = pow(10.0, (txPower - rssi) / (10.0 * exponent))
        let clampedDist = max(0.8, min(5.5, rawDist))
        // Deterministic golden-angle spread from emitter UUID hash so initial nodes don't overlap.
        var hash: UInt64 = 1469598103934665603
        for byte in emitterID.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let angle = Double(hash % 3600) * (Double.pi / 1800.0)
        return Point2D(
            x: receiverPosition.x + clampedDist * cos(angle),
            y: receiverPosition.y + clampedDist * sin(angle)
        )
    }

    private func handleCSIPacket(_ packet: CSIPacket) {
        let emitterID = "csi-\(packet.nodeID)"
        if emitters[emitterID] == nil {
            emitters[emitterID] = RFEmitter(
                id: emitterID,
                name: "ESP32-S3 CSI (\(packet.nodeID))",
                vendor: "Espressif CSI",
                kind: .espCSI,
                position: floorPlan.bounds().center,
                positionUncertaintyMeters: 0.2,
                isStationaryAnchor: true,
                isUserLocked: true,
                lastRSSI: packet.rssi
            )
        }
        let effectiveRSSI = packet.rssi - packet.subcarrierEnergy * 0.4
        linkProcessor.ingest(
            emitterID: emitterID,
            rssi: effectiveRSSI,
            timestamp: packet.timestamp,
            phoneIsStationary: true
        )
    }

    private func recomputeAllLocalizations(force: Bool) {
        for (id, var emitter) in emitters {
            if emitter.isUserLocked && !force { continue }
            guard let samples = walkSamples[id], samples.count >= localizer.minSamplesRequired else { continue }
            if let result = localizer.localize(samples: samples, floorPlan: floorPlan) {
                emitter.position = result.position
                emitter.txPowerAt1m = result.txPowerAt1m
                emitter.positionUncertaintyMeters = result.uncertaintyMeters
                if result.isLikelyStationary && emitter.kind != .wearable {
                    emitter.isStationaryAnchor = true
                }
                emitters[id] = emitter
            }
        }
        recomputePathLossFit()
    }

    private func startPhysicsLoop() {
        rtiTimer?.invalidate()
        rtiTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            Task { @MainActor in
                self.physicsTick()
            }
        }
    }

    private func physicsTick() {
        let now = Date().timeIntervalSinceReferenceDate
        let anchors = stationaryAnchors
        let links = linkProcessor.evaluateLinks(
            anchors: anchors,
            receiverPosition: receiverPosition,
            floorPlan: floorPlan,
            now: now
        )
        activeLinks = links

        if !emitters.isEmpty {
            statusBanner = "\(bleScanner.authorizationState) • \(emitters.count) beacons • \(links.count) active links (\(String(format: "%.0f", bleScanner.packetsPerSecond)) pkt/s)"
        } else {
            statusBanner = "\(bleScanner.authorizationState) • Listening for nearby 2.4 GHz BLE beacons…"
        }

        let bounds = effectiveBounds(anchors: anchors)
        let grid = VoxelGrid(bounds: bounds, cellSize: 0.36, maxVoxels: 420)
        rtiFrame = rtiSolver.solve(links: links, grid: grid, mode: rtiMode, timestamp: now)
    }

    private func effectiveBounds(anchors: [RFEmitter]) -> FloorBounds {
        if !floorPlan.walls.isEmpty {
            return floorPlan.bounds(padding: 0.35)
        }
        var minX = receiverPosition.x - 2.5
        var maxX = receiverPosition.x + 2.5
        var minY = receiverPosition.y - 2.5
        var maxY = receiverPosition.y + 2.5
        for a in anchors {
            if let p = a.position {
                minX = min(minX, p.x - 0.6)
                maxX = max(maxX, p.x + 0.6)
                minY = min(minY, p.y - 0.6)
                maxY = max(maxY, p.y + 0.6)
            }
        }
        return FloorBounds(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
    }

    private func rebuildFloorPlanFromManualCorners() {
        guard manualRoomCorners.count >= 2 else { return }
        var walls: [WallSegment] = []
        for i in 0..<(manualRoomCorners.count - 1) {
            walls.append(WallSegment(start: manualRoomCorners[i], end: manualRoomCorners[i + 1], material: .drywall))
        }
        if manualRoomCorners.count >= 3 {
            walls.append(WallSegment(start: manualRoomCorners.last!, end: manualRoomCorners.first!, material: .drywall))
        }
        floorPlan = FloorPlan(name: "ARKit Corner-Mapped Room", walls: walls)
        rtiSolver.invalidateCache()
    }
}
