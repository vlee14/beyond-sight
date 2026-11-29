import Foundation
import Combine
import SwiftUI
import BeyondSightPhysics

/// Central application coordinator linking live iOS sensors, AR room geometry,
/// the `BeyondSightPhysics` localization & RTI engine, and the built-in physics sandbox simulator.
@MainActor
final class AppState: ObservableObject {
    // MARK: - Services
    let bleScanner = BLEScannerService()
    let localNetwork = LocalNetworkService()
    let motionGate = MotionGateService()
    let poseTracker = ARPoseTracker()
    let csiBridge = CSIBridgeClient()

    // MARK: - Core Physics Engines
    private let localizer = EmitterLocalizer(minSamplesRequired: 6, minBaselineMeters: 0.75)
    private let linkProcessor = RFLinkProcessor(varianceWindowSeconds: 3.0)
    private let rtiSolver = RTISolver()
    private var simulator = RFPhysicsSimulator()

    // MARK: - Published UI State
    @Published var isSandboxMode: Bool = true
    @Published var sandboxAutoWalk: Bool = true
    @Published var floorPlan: FloorPlan = .demoTwoRoomApartment()
    @Published var receiverPosition: Point2D = Point2D(x: 1.3, y: 2.5)
    @Published var receiverHeading: Double = 0.0
    @Published var emitters: [String: RFEmitter] = [:]
    @Published var activeLinks: [RFLinkState] = []
    @Published var rtiFrame: RTIFrame?
    @Published var rtiMode: RTIMode = .fused
    @Published var isBaselinesLocked: Bool = false
    @Published var selectedEmitterID: String?
    @Published var fieldSamples: [FieldVoxelSample] = []
    @Published var pathLossFit: PathLossFit?
    @Published var simulatedHumanPosition: Point2D?
    @Published var manualRoomCorners: [Point2D] = []
    @Published var statusBanner: String = "Physics Sandbox active — switch to Live Sensors anytime"

    // Per-emitter walk-around samples for synthetic-aperture localization & path-loss fitting.
    private var walkSamples: [String: [RFSample]] = [:]
    private var rtiTimer: Timer?
    private var lastLocalizationRun: TimeInterval = 0
    private var cancellables: Set<AnyCancellable> = []

    init() {
        forwardServiceUpdates()
        wireCallbacks()
        loadSandboxPreset()
        startPhysicsLoop()
    }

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

    // MARK: - Mode Switching

    func setSandboxMode(_ enabled: Bool) {
        isSandboxMode = enabled
        linkProcessor.reset()
        rtiSolver.invalidateCache()
        isBaselinesLocked = false
        walkSamples.removeAll()
        fieldSamples.removeAll()
        pathLossFit = nil

        if enabled {
            bleScanner.stopScanning()
            localNetwork.stopBrowsing()
            motionGate.stop()
            loadSandboxPreset()
            statusBanner = "Physics Sandbox active — virtual human patrols behind drywall"
        } else {
            simulatedHumanPosition = nil
            emitters.removeAll()
            activeLinks.removeAll()
            rtiFrame = nil
            floorPlan = FloorPlan(name: "Live Space (Scan Room to Populate)", walls: [], doors: [], objects: [])
            receiverPosition = .zero
            bleScanner.startScanning()
            localNetwork.startBrowsing()
            motionGate.start()
            statusBanner = "Live passive 2.4 GHz BLE + Bonjour sensing active"
        }
    }

    func loadSandboxPreset() {
        simulator = RFPhysicsSimulator(
            floorPlan: .demoTwoRoomApartment(),
            receiverPosition: Point2D(x: 1.3, y: 2.5),
            noiseStdDB: 1.0,
            seed: 42
        )
        floorPlan = simulator.floorPlan
        receiverPosition = simulator.receiverPosition
        emitters = Dictionary(uniqueKeysWithValues: simulator.emitters.map { ($0.id, $0) })
        selectedEmitterID = simulator.emitters.first(where: { $0.id == "sim-studio" })?.id ?? simulator.emitters.first?.id
        linkProcessor.reset()
        rtiSolver.invalidateCache()

        // Warm up 15 empty-room baseline samples so Attenuation RTI starts cleanly calibrated.
        simulator.humanPosition = nil
        var t: TimeInterval = 0
        for _ in 0..<15 {
            t += 0.15
            for sample in simulator.sampleAll(at: t) {
                linkProcessor.ingest(emitterID: sample.emitterID, rssi: sample.rssi, timestamp: t, phoneIsStationary: true)
            }
        }
        linkProcessor.lockBaselines()
        isBaselinesLocked = true

        // Pre-seed walk-around samples for the Path-Loss & RF Field Explorer demo tabs.
        seedSandboxFieldSamples()
    }

    // MARK: - Actions

    func calibrateEmptyRoomBaseline() {
        linkProcessor.lockBaselines()
        isBaselinesLocked = true
        statusBanner = "Empty-room RF baseline locked for Attenuation RTI"
    }

    func unlockAdaptiveBaseline() {
        linkProcessor.unlockBaselines()
        isBaselinesLocked = false
        statusBanner = "Adaptive EWMA baseline unlocked"
    }

    func applyScannedFloorPlan(_ plan: FloorPlan) {
        floorPlan = plan
        rtiSolver.invalidateCache()
        recomputeAllLocalizations(force: true)
        statusBanner = "RoomPlan captured: \(plan.walls.count) walls, \(plan.doors.count) doors"
    }

    func addManualRoomCorner() {
        manualRoomCorners.append(receiverPosition)
        rebuildFloorPlanFromManualCorners()
    }

    func clearManualRoomCorners() {
        manualRoomCorners.removeAll()
        if !isSandboxMode {
            floorPlan = FloorPlan(name: "Live Space", walls: [], doors: [], objects: [])
            rtiSolver.invalidateCache()
        }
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
        statusBanner = "Pinned \(emitter.name) at (\(String(format: "%.1f", point.x))m, \(String(format: "%.1f", point.y))m)"
    }

    func toggleAnchorStatus(id: String) {
        guard var emitter = emitters[id] else { return }
        emitter.isStationaryAnchor.toggle()
        emitters[id] = emitter
        rtiSolver.invalidateCache()
    }

    func setSimulatedHuman(at point: Point2D?) {
        guard isSandboxMode else { return }
        sandboxAutoWalk = false
        simulator.humanPosition = point
        simulator.humanMotionSpeed = point == nil ? 0.0 : 0.85
        simulatedHumanPosition = point
    }

    func setReceiverPosition(_ point: Point2D) {
        receiverPosition = point
        if isSandboxMode {
            simulator.receiverPosition = point
        }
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
            let isSandboxMode: Bool
            let floorPlan: FloorPlan
            let receiverPosition: Point2D
            let emitters: [RFEmitter]
            let activeLinks: [RFLinkState]
            let fieldSampleCount: Int
        }
        let payload = ExportPayload(
            exportedAt: Date(),
            isSandboxMode: isSandboxMode,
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
            if lhs.isStationaryAnchor != rhs.isStationaryAnchor {
                return lhs.isStationaryAnchor
            }
            return lhs.lastRSSI > rhs.lastRSSI
        }
    }

    var stationaryAnchors: [RFEmitter] {
        emitters.values.filter { $0.isStationaryAnchor && $0.position != nil }
    }

    // MARK: - Private Wiring & Physics Tick

    private func wireCallbacks() {
        bleScanner.onObservation = { [weak self] obs in
            Task { @MainActor in
                self?.handleLiveBLEObservation(obs)
            }
        }

        poseTracker.onPoseUpdate = { [weak self] floorPt, heading in
            Task { @MainActor in
                guard let self, !self.isSandboxMode else { return }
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
        guard !isSandboxMode else { return }

        var emitter = emitters[obs.emitterID] ?? RFEmitter(
            id: obs.emitterID,
            name: obs.name,
            vendor: obs.vendor,
            kind: obs.kind,
            txPowerAt1m: obs.txPowerHint ?? -59.0,
            isStationaryAnchor: obs.kind.likelyStationary
        )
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
        // Inject CSI subcarrier energy scaled into equivalent dB perturbation for RTI fusion.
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
        let now: TimeInterval
        if isSandboxMode {
            simulator.advanceHuman(dt: 0.15, autoWalk: sandboxAutoWalk)
            simulatedHumanPosition = simulator.humanPosition
            now = Date().timeIntervalSinceReferenceDate
            for sample in simulator.sampleAll(at: now) {
                linkProcessor.ingest(emitterID: sample.emitterID, rssi: sample.rssi, timestamp: now, phoneIsStationary: true)
                if var em = emitters[sample.emitterID] {
                    em.lastRSSI = sample.rssi
                    em.lastSeen = Date()
                    em.sampleCount += 1
                    emitters[sample.emitterID] = em
                }
            }
        } else {
            now = Date().timeIntervalSinceReferenceDate
        }

        let anchors = stationaryAnchors
        let links = linkProcessor.evaluateLinks(
            anchors: anchors,
            receiverPosition: receiverPosition,
            floorPlan: floorPlan,
            now: now
        )
        activeLinks = links

        let grid = VoxelGrid(bounds: floorPlan.bounds(padding: 0.25), cellSize: 0.36, maxVoxels: 420)
        rtiFrame = rtiSolver.solve(links: links, grid: grid, mode: rtiMode, timestamp: now)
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

    private func seedSandboxFieldSamples() {
        guard let target = simulator.emitters.first(where: { $0.id == "sim-studio" }),
              let ePos = target.position else { return }
        var samples: [RFSample] = []
        var field: [FieldVoxelSample] = []

        for ix in 0..<8 {
            for iy in 0..<5 {
                let pt = Point2D(x: 0.6 + Double(ix) * 0.95, y: 0.6 + Double(iy) * 0.95)
                let rssi = simulator.simulateRSSI(emitter: target, emitterPos: ePos, receiverPos: pt)
                let walls = floorPlan.wallCrossings(from: pt, to: ePos).count
                samples.append(RFSample(emitterID: target.id, timestamp: Double(samples.count), rssi: rssi, receiverPosition: pt))
                field.append(FieldVoxelSample(position: pt, meanRSSI: rssi, emitterID: target.id, wallCrossings: walls, timestamp: Double(field.count)))
            }
        }
        walkSamples[target.id] = samples
        fieldSamples = field
        pathLossFit = PathLossAnalyzer.fit(samples: samples, emitterPosition: ePos, floorPlan: floorPlan)
    }
}
