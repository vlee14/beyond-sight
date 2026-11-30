import Foundation
import Combine
import SwiftUI
import BeyondSightPhysics

/// Thread-safe cache box for background `LocalSyncServer` reads without crossing `@MainActor`.
private final class SyncPayloadCache: @unchecked Sendable {
    private let lock = NSLock()
    private var statusJSON: Data = Data("{\"status\":\"starting\"}\n".utf8)
    private var liveJSON: Data = Data("{}\n".utf8)
    private var snapshotJSON: Data = Data("{}\n".utf8)

    func readStatus() -> Data { lock.lock(); defer { lock.unlock() }; return statusJSON }
    func readLive() -> Data { lock.lock(); defer { lock.unlock() }; return liveJSON }
    func readSnapshot() -> Data { lock.lock(); defer { lock.unlock() }; return snapshotJSON }

    func writeLive(_ data: Data) { lock.lock(); liveJSON = data; lock.unlock() }
    func writeStatusAndSnapshot(status: Data, snapshot: Data) {
        lock.lock()
        statusJSON = status
        snapshotJSON = snapshot
        lock.unlock()
    }
}

/// Central application coordinator linking live iOS sensors, persistent space maps & baselines,
/// dynamic moving-emitter arrangement tracking, the RTI physics engine, and local Wi-Fi log sync.
@MainActor
final class AppState: ObservableObject {
    // MARK: - Live Sensor & Sync Services
    let bleScanner = BLEScannerService()
    let localNetwork = LocalNetworkService()
    let motionGate = MotionGateService()
    let poseTracker = ARPoseTracker()
    let csiBridge = CSIBridgeClient()
    let telemetryLogger = TelemetryLoggerService()
    let syncServer = LocalSyncServer(port: 8787)
    private let persistence = PersistenceService()

    // MARK: - Core Physics Engines
    private let localizer = EmitterLocalizer(minSamplesRequired: 6, minBaselineMeters: 0.75)
    private let linkProcessor = RFLinkProcessor(varianceWindowSeconds: 3.0)
    private let arrangementTracker = EmitterArrangementTracker()
    private let rtiSolver = RTISolver()

    // MARK: - Published UI State
    @Published var floorPlan: FloorPlan = FloorPlan(name: "My Space")
    @Published var receiverPosition: Point2D = .zero
    var receiverHeading: Double = 0.0
    @Published var emitters: [String: RFEmitter] = [:]
    @Published var activeLinks: [RFLinkState] = []
    @Published var rtiFrame: RTIFrame?
    @Published var rtiMode: RTIMode = .variance
    @Published var isBaselinesLocked: Bool = false
    @Published var baselineCountdownSeconds: Int? = nil
    @Published var baselineSavedAt: Date?
    @Published var mapSavedAt: Date?
    @Published var selectedEmitterID: String?
    @Published var fieldSamples: [FieldVoxelSample] = []
    @Published var pathLossFit: PathLossFit?
    @Published var manualRoomCorners: [Point2D] = []
    @Published var toastMessage: String?

    // Internal high-frequency emitter table flushed to `@Published emitters` on the 6.7 Hz physics tick
    // so 100+ Hz BLE packet arrivals never trigger a SwiftUI redraw storm.
    private var liveEmitters: [String: RFEmitter] = [:]
    private var emittersDirty: Bool = false
    private var localizationInFlight: Bool = false

    // Per-emitter walk-around samples for synthetic-aperture localization & path-loss fitting.
    private var walkSamples: [String: [RFSample]] = [:]
    private var rtiTimer: Timer?
    private var baselineCountdownTask: Task<Void, Never>?
    private var lastLocalizationRun: TimeInterval = 0
    private var lastRTILogTime: TimeInterval = 0
    private var cancellables: Set<AnyCancellable> = []

    // Background JSON serialization queue + thread-safe payload cache for LocalSyncServer.
    private let syncCache = SyncPayloadCache()
    private let syncEncodeQueue = DispatchQueue(label: "com.beyondsight.syncencode", qos: .utility)
    private let liveEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let prettyEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    init() {
        forwardServiceUpdates()
        restoreSavedWorkspace()
        wireCallbacks()
        wireSyncServer()
        startLiveSensors()
        startPhysicsLoop()
    }

    // MARK: - Live Sensor Lifecycle

    func startLiveSensors() {
        bleScanner.startScanning()
        localNetwork.startBrowsing()
        motionGate.start()
        syncServer.start()
    }

    func resetMapAndBaselines() {
        persistence.clear()
        linkProcessor.reset()
        arrangementTracker.reset()
        rtiSolver.invalidateCache()
        isBaselinesLocked = false
        baselineSavedAt = nil
        mapSavedAt = nil
        floorPlan = FloorPlan(name: "My Space")
        liveEmitters.removeAll()
        emitters.removeAll()
        emittersDirty = false
        activeLinks.removeAll()
        walkSamples.removeAll()
        fieldSamples.removeAll()
        manualRoomCorners.removeAll()
        pathLossFit = nil
        selectedEmitterID = nil
        rtiFrame = nil
        poseTracker.resetTrajectory()
        showToast("Cleared saved map & baselines")
    }

    // MARK: - Persistence & Baseline Calibration

    func saveWorkspaceToDisk() {
        let now = Date()
        let snapshot = SavedWorkspaceSnapshot(
            savedAt: now,
            floorPlan: floorPlan,
            receiverPosition: receiverPosition,
            emitters: Array(liveEmitters.values),
            baselines: linkProcessor.exportBaselines(),
            baselineSavedAt: baselineSavedAt
        )
        persistence.save(snapshot)
        mapSavedAt = now
        refreshCachedSyncPayloads()
    }

    func beginBaselineCountdown(seconds: Int = 5) {
        baselineCountdownTask?.cancel()
        baselineCountdownSeconds = seconds
        showToast("Step away — locking baseline in \(seconds)s")
        baselineCountdownTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for remaining in stride(from: seconds, through: 1, by: -1) {
                self.baselineCountdownSeconds = remaining
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
            }
            self.baselineCountdownSeconds = nil
            self.saveAndLockBaseline()
        }
    }

    func saveAndLockBaseline() {
        baselineCountdownTask?.cancel()
        baselineCountdownTask = nil
        baselineCountdownSeconds = nil
        linkProcessor.lockBaselines()
        isBaselinesLocked = true
        baselineSavedAt = Date()
        if rtiMode == .variance {
            rtiMode = .fused
        }
        // Seed arrangement tracker with the newly locked baselines so sustained shifts trigger relocation.
        for b in linkProcessor.exportBaselines() {
            arrangementTracker.seedBaseline(emitterID: b.emitterID, mean: b.baselineMean)
        }
        saveWorkspaceToDisk()
        showToast("Baseline saved to device")
    }

    func unlockAdaptiveBaseline() {
        baselineCountdownTask?.cancel()
        baselineCountdownTask = nil
        baselineCountdownSeconds = nil
        linkProcessor.unlockBaselines()
        isBaselinesLocked = false
        saveWorkspaceToDisk()
        showToast("Switched to adaptive baseline")
    }

    /// Manually sets where the stationary phone is resting on the mapped floorplan so all RF
    /// Fresnel links and 2D/3D motion reconstructions align with the phone's actual spot.
    func setPhonePosition(at point: Point2D) {
        receiverPosition = point
        rtiSolver.invalidateCache()
        recomputePathLossFit()
        saveWorkspaceToDisk()
        showToast("Phone position updated")
    }

    func applyScannedFloorPlan(_ plan: FloorPlan) {
        floorPlan = plan
        rtiSolver.invalidateCache()
        recomputeAllLocalizations(force: true)
        saveWorkspaceToDisk()
        showToast("Saved room map (\(plan.walls.count) walls)")
    }

    func addManualRoomCorner() {
        manualRoomCorners.append(receiverPosition)
        rebuildFloorPlanFromManualCorners()
        saveWorkspaceToDisk()
    }

    func clearManualRoomCorners() {
        manualRoomCorners.removeAll()
        floorPlan = FloorPlan(name: "My Space")
        rtiSolver.invalidateCache()
        saveWorkspaceToDisk()
    }

    /// Manually pins or moves an emitter to a specific 2D floorplan coordinate and locks it as a stationary anchor.
    func pinEmitter(id: String, at point: Point2D) {
        guard var emitter = liveEmitters[id] ?? emitters[id] else { return }
        emitter.position = point
        emitter.positionUncertaintyMeters = 0.25
        emitter.isStationaryAnchor = true
        emitter.isUserLocked = true
        emitter.mobility = .stationary
        liveEmitters[id] = emitter
        emitters[id] = emitter
        rtiSolver.invalidateCache()
        recomputePathLossFit()
        saveWorkspaceToDisk()
        showToast("Pinned \(emitter.name)")
    }

    func toggleAnchorStatus(id: String) {
        guard var emitter = liveEmitters[id] ?? emitters[id] else { return }
        emitter.isStationaryAnchor.toggle()
        liveEmitters[id] = emitter
        emitters[id] = emitter
        rtiSolver.invalidateCache()
        saveWorkspaceToDisk()
    }

    func recomputePathLossFit() {
        guard let eid = selectedEmitterID,
              let emitter = liveEmitters[eid] ?? emitters[eid],
              let pos = emitter.position,
              let samples = walkSamples[eid] else {
            pathLossFit = nil
            return
        }
        pathLossFit = PathLossAnalyzer.fit(samples: samples, emitterPosition: pos, floorPlan: floorPlan)
    }

    /// Reads the latest pre-serialized snapshot JSON without triggering synchronous main-thread encoding.
    func exportSessionJSON() -> String {
        String(data: syncCache.readSnapshot(), encoding: .utf8) ?? "{}"
    }

    var sortedEmitters: [RFEmitter] {
        emitters.values.sorted { lhs, rhs in
            if lhs.isUserLocked != rhs.isUserLocked { return lhs.isUserLocked }
            if lhs.isStationaryAnchor != rhs.isStationaryAnchor { return lhs.isStationaryAnchor }
            return lhs.lastRSSI > rhs.lastRSSI
        }
    }

    /// Stationary in-space anchors fed into RTI.
    /// Filters out distant weak beacons (< -78 dBm) or out-of-bounds relics unless explicitly pinned,
    /// and prefers high-rate named smart-home devices over sparse anonymous BLE MACs.
    var stationaryAnchors: [RFEmitter] {
        let now = Date()
        let mapBounds = floorPlan.walls.isEmpty ? nil : floorPlan.bounds(padding: 4.0)
        let fresh = emitters.values.filter { emitter in
            let isStrongNearby = emitter.lastRSSI >= -78.0 && emitter.sampleCount >= 4
            let inBounds: Bool
            if let b = mapBounds, let p = emitter.position, !emitter.isUserLocked {
                inBounds = p.x >= b.minX && p.x <= b.maxX && p.y >= b.minY && p.y <= b.maxY
            } else {
                inBounds = emitter.position != nil
            }
            let eligible = emitter.isUserLocked || (emitter.isStationaryAnchor && isStrongNearby && inBounds)
            return eligible &&
                emitter.mobility != .mobile &&
                now.timeIntervalSince(emitter.lastSeen) < 20.0
        }
        return Array(
            fresh.sorted { lhs, rhs in
                if lhs.isUserLocked != rhs.isUserLocked { return lhs.isUserLocked }
                let lhsNamed = !lhs.name.hasPrefix("RF Beacon") && !lhs.name.hasPrefix("BLE 0x")
                let rhsNamed = !rhs.name.hasPrefix("RF Beacon") && !rhs.name.hasPrefix("BLE 0x")
                if lhsNamed != rhsNamed { return lhsNamed }
                if abs(lhs.sampleCount - rhs.sampleCount) >= 5 {
                    return lhs.sampleCount > rhs.sampleCount
                }
                return lhs.lastRSSI > rhs.lastRSSI
            }.prefix(10)
        )
    }

    /// All visible emitters to draw on the map (top nearby anchors + recently moved strong devices).
    var visibleMapEmitters: [RFEmitter] {
        let now = Date()
        var byID: [String: RFEmitter] = [:]
        for a in stationaryAnchors { byID[a.id] = a }
        for e in emitters.values where e.position != nil && now.timeIntervalSince(e.lastSeen) < 25.0 {
            if e.isUserLocked || (e.mobility != .stationary && e.lastRSSI >= -75.0) {
                byID[e.id] = e
            }
        }
        return Array(byID.values)
    }

    var relocatedOrMobileEmitters: [RFEmitter] {
        let now = Date()
        return emitters.values
            .filter { $0.mobility != .stationary && $0.lastRSSI >= -76.0 && now.timeIntervalSince($0.lastSeen) < 30.0 }
            .sorted { $0.lastRSSI > $1.lastRSSI }
    }

    // MARK: - Private Setup & Callbacks

    private func restoreSavedWorkspace() {
        guard let saved = persistence.load() else { return }
        floorPlan = saved.floorPlan
        receiverPosition = saved.receiverPosition
        mapSavedAt = saved.savedAt
        baselineSavedAt = saved.baselineSavedAt
        // Restore saved emitters & softly clamp any legacy out-of-bounds coordinates
        let fpBounds = saved.floorPlan.walls.isEmpty ? nil : saved.floorPlan.bounds(padding: 3.0)
        liveEmitters = Dictionary(uniqueKeysWithValues: saved.emitters.map { em in
            var copy = em
            if let b = fpBounds, let p = copy.position, !copy.isUserLocked {
                copy.position = Point2D(
                    x: max(b.minX, min(b.maxX, p.x)),
                    y: max(b.minY, min(b.maxY, p.y))
                )
            }
            // Clear stale "Moving" state on fixed infrastructure from older captures
            if copy.kind.likelyStationary && copy.mobility == .mobile {
                copy.mobility = .stationary
            }
            return (copy.id, copy)
        })
        emitters = liveEmitters
        linkProcessor.restoreBaselines(saved.baselines)
        isBaselinesLocked = saved.baselines.contains(where: \.isLocked)
        if isBaselinesLocked {
            rtiMode = .fused
        }
        for b in saved.baselines {
            arrangementTracker.seedBaseline(emitterID: b.emitterID, mean: b.baselineMean)
        }
        selectedEmitterID = saved.emitters.first(where: \.isUserLocked)?.id ?? saved.emitters.first?.id
    }

    private func forwardServiceUpdates() {
        // Only forward low-frequency state-change publishers (all high-frequency properties
        // were moved off @Published or throttled inside their services).
        bleScanner.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        localNetwork.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        motionGate.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        poseTracker.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        csiBridge.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        telemetryLogger.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        syncServer.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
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

    private func wireSyncServer() {
        let cache = syncCache
        let logger = telemetryLogger
        syncServer.statusProvider = { cache.readStatus() }
        syncServer.liveProvider = { cache.readLive() }
        syncServer.snapshotProvider = { cache.readSnapshot() }
        syncServer.logsProvider = { logger.exportJSONL() }
        syncServer.onClearLogs = { logger.clear() }
    }

    private func handleLiveBLEObservation(_ obs: BLEObservation) {
        let tx = obs.txPowerHint ?? -59.0
        var emitter: RFEmitter
        if let existing = liveEmitters[obs.emitterID] {
            emitter = existing
        } else {
            let initPos = initialRadialEstimate(emitterID: obs.emitterID, rssi: obs.rssi, txPower: tx)
            let autoAnchor = obs.kind.likelyStationary || obs.rssi >= -76.0
            emitter = RFEmitter(
                id: obs.emitterID,
                name: obs.name,
                vendor: obs.vendor,
                kind: obs.kind,
                position: initPos,
                positionUncertaintyMeters: 2.4,
                txPowerAt1m: tx,
                isStationaryAnchor: autoAnchor && obs.kind != .wearable
            )
            if motionGate.isStationary {
                arrangementTracker.seedBaseline(emitterID: obs.emitterID, mean: obs.rssi)
            }
        }

        emitter.lastRSSI = obs.rssi
        emitter.lastSeen = Date()
        emitter.sampleCount += 1
        if emitter.name.hasPrefix("RF Beacon") && !obs.name.hasPrefix("RF Beacon") {
            emitter.name = obs.name
        }

        // Log raw BLE packet to flight recorder
        telemetryLogger.logBLE(
            emitterID: obs.emitterID,
            name: emitter.name,
            vendor: emitter.vendor,
            kind: emitter.kind.rawValue,
            rssi: obs.rssi,
            txPower: obs.txPowerHint,
            phonePos: receiverPosition,
            imuStill: motionGate.isStationary
        )

        // Check if a movable emitter (phone/tablet/laptop) relocated or is actively moving
        if let update = arrangementTracker.observe(
            emitter: emitter,
            rssi: obs.rssi,
            receiverPosition: receiverPosition,
            timestamp: obs.timestamp,
            phoneIsStationary: motionGate.isStationary
        ) {
            emitter.mobility = update.mobility
            if let newPos = update.updatedPosition, !emitter.isUserLocked {
                emitter.position = newPos
                emitter.positionUncertaintyMeters = max(1.2, emitter.positionUncertaintyMeters)
                rtiSolver.invalidateCache()
            }
            if let newMean = update.newBaselineMean {
                linkProcessor.rebaseline(emitterID: emitter.id, toMean: newMean)
            }
            if let reason = update.reason {
                telemetryLogger.logArrangementUpdate(
                    emitterID: emitter.id,
                    name: emitter.name,
                    mobility: update.mobility,
                    position: emitter.position,
                    reason: reason
                )
                if update.mobility == .relocated {
                    showToast("\(emitter.name) moved — arrangement updated")
                }
            }
        }

        liveEmitters[obs.emitterID] = emitter
        emittersDirty = true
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

        // Record pose-stamped sample for synthetic-aperture localization & RF field fitting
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
                // Skip duplicate point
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

    private func initialRadialEstimate(emitterID: String, rssi: Double, txPower: Double) -> Point2D {
        let rawDist = pow(10.0, (txPower - rssi) / 24.0)
        let clampedDist = max(0.9, min(5.5, rawDist))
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
        var emitter = liveEmitters[emitterID] ?? RFEmitter(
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
        emitter.lastRSSI = packet.rssi
        emitter.lastSeen = Date()
        emitter.sampleCount += 1
        liveEmitters[emitterID] = emitter
        emittersDirty = true

        let effectiveRSSI = packet.rssi - packet.subcarrierEnergy * 0.4
        // Stamp with Apple ReferenceDate epoch to stay aligned with BLE & physicsTick()
        let nowTs = Date().timeIntervalSinceReferenceDate
        linkProcessor.ingest(
            emitterID: emitterID,
            rssi: effectiveRSSI,
            timestamp: nowTs,
            phoneIsStationary: true
        )
    }

    private func recomputeAllLocalizations(force: Bool) {
        guard !localizationInFlight || force else { return }
        // Snapshot unlocked emitters with sufficient samples and run LM off @MainActor.
        var jobs: [(id: String, samples: [RFSample])] = []
        for (id, emitter) in liveEmitters {
            if emitter.isUserLocked { continue }
            guard let samples = walkSamples[id], samples.count >= localizer.minSamplesRequired else { continue }
            jobs.append((id, samples))
        }
        guard !jobs.isEmpty else { return }

        localizationInFlight = true
        let localizerCopy = localizer
        let planCopy = floorPlan

        Task.detached(priority: .utility) { [weak self] in
            var results: [(String, LocalizationResult)] = []
            results.reserveCapacity(jobs.count)
            for (id, samples) in jobs {
                if let res = localizerCopy.localize(samples: samples, floorPlan: planCopy) {
                    results.append((id, res))
                }
            }
            await MainActor.run {
                guard let self else { return }
                self.localizationInFlight = false
                var changed = false
                for (id, res) in results {
                    guard var em = self.liveEmitters[id], !em.isUserLocked else { continue }
                    em.position = res.position
                    em.txPowerAt1m = res.txPowerAt1m
                    em.positionUncertaintyMeters = res.uncertaintyMeters
                    if res.isLikelyStationary && em.kind != .wearable {
                        em.isStationaryAnchor = true
                    }
                    self.liveEmitters[id] = em
                    changed = true
                }
                if changed {
                    self.emittersDirty = true
                    self.recomputePathLossFit()
                }
            }
        }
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
        if emittersDirty {
            emitters = liveEmitters
            emittersDirty = false
        }

        let anchors = stationaryAnchors
        let visible = computeVisibleMapEmitters(anchors: anchors)
        let links = linkProcessor.evaluateLinks(
            anchors: anchors,
            receiverPosition: receiverPosition,
            floorPlan: floorPlan,
            now: now
        )
        activeLinks = links

        let bounds = effectiveBounds(anchors: visible)
        let grid = VoxelGrid(bounds: bounds, cellSize: 0.35, maxVoxels: 420)
        let frame: RTIFrame
        if motionGate.isStationary {
            frame = rtiSolver.solve(links: links, grid: grid, mode: rtiMode, timestamp: now)
        } else {
            // Reset temporal/tracker state while walking so stale artifacts never bleed in on stop.
            rtiSolver.resetTemporalState()
            frame = RTIFrame(
                timestamp: now,
                grid: grid,
                values: Array(repeating: 0.0, count: grid.count),
                maxIntensity: 0.0,
                peakPosition: nil,
                throughWallDetected: false,
                activeLinkCount: links.count,
                mode: rtiMode
            )
        }
        rtiFrame = frame
        refreshLiveStreamPayload(frame: frame, links: links, visibleEmitters: visible)

        if now - lastRTILogTime >= 1.0 {
            lastRTILogTime = now
            telemetryLogger.logRTISummary(frame: frame, topLinks: links)
            refreshCachedSyncPayloads()
        }
    }

    private func computeVisibleMapEmitters(anchors: [RFEmitter]) -> [RFEmitter] {
        let now = Date()
        var byID: [String: RFEmitter] = [:]
        for a in anchors { byID[a.id] = a }
        for e in emitters.values where e.position != nil && now.timeIntervalSince(e.lastSeen) < 25.0 {
            if e.isUserLocked || (e.mobility != .stationary && e.lastRSSI >= -75.0) {
                byID[e.id] = e
            }
        }
        return Array(byID.values)
    }

    private func refreshLiveStreamPayload(frame: RTIFrame, links: [RFLinkState], visibleEmitters: [RFEmitter]) {
        struct LiveDTO: Codable, Sendable {
            let timestamp: Date
            let imuStationary: Bool
            let floorPlan: FloorPlan
            let receiverPosition: Point2D
            let emitters: [RFEmitter]
            let activeLinks: [RFLinkState]
            let rtiFrame: RTIFrame
        }
        let dto = LiveDTO(
            timestamp: Date(),
            imuStationary: motionGate.isStationary,
            floorPlan: floorPlan,
            receiverPosition: receiverPosition,
            emitters: visibleEmitters,
            activeLinks: links,
            rtiFrame: frame
        )
        let cache = syncCache
        let enc = liveEncoder
        syncEncodeQueue.async {
            if let data = try? enc.encode(dto) {
                cache.writeLive(data)
            }
        }
    }

    private func refreshCachedSyncPayloads() {
        struct StatusDTO: Codable, Sendable {
            let ok: Bool
            let coreVersion: String
            let timestamp: Date
            let bleState: String
            let packetsPerSecond: Double
            let emitterCount: Int
            let activeLinkCount: Int
            let wallCount: Int
            let baselineLocked: Bool
            let baselineSavedAt: Date?
            let loggedEvents: Int
            let maxRTIIntensity: Double
            let throughWallDetected: Bool
        }
        struct SnapshotDTO: Codable, Sendable {
            let exportedAt: Date
            let floorPlan: FloorPlan
            let receiverPosition: Point2D
            let emitters: [RFEmitter]
            let baselines: [SavedLinkBaseline]
            let activeLinks: [RFLinkState]
            let pathLossFit: PathLossFit?
            let fieldSampleCount: Int
        }

        let status = StatusDTO(
            ok: true,
            coreVersion: beyondSightCoreVersion(),
            timestamp: Date(),
            bleState: bleScanner.authorizationState,
            packetsPerSecond: bleScanner.packetsPerSecond,
            emitterCount: liveEmitters.count,
            activeLinkCount: activeLinks.count,
            wallCount: floorPlan.walls.count,
            baselineLocked: isBaselinesLocked,
            baselineSavedAt: baselineSavedAt,
            loggedEvents: telemetryLogger.eventCount,
            maxRTIIntensity: rtiFrame?.maxIntensity ?? 0.0,
            throughWallDetected: rtiFrame?.throughWallDetected ?? false
        )
        let snapshot = SnapshotDTO(
            exportedAt: Date(),
            floorPlan: floorPlan,
            receiverPosition: receiverPosition,
            emitters: Array(liveEmitters.values),
            baselines: linkProcessor.exportBaselines(),
            activeLinks: activeLinks,
            pathLossFit: pathLossFit,
            fieldSampleCount: fieldSamples.count
        )

        let cache = syncCache
        let enc = prettyEncoder
        syncEncodeQueue.async {
            let sData = (try? enc.encode(status)) ?? Data("{\"ok\":true}".utf8)
            let snapData = (try? enc.encode(snapshot)) ?? Data("{}".utf8)
            cache.writeStatusAndSnapshot(status: sData, snapshot: snapData)
        }
    }

    private func effectiveBounds(anchors: [RFEmitter]) -> FloorBounds {
        if !floorPlan.walls.isEmpty {
            return floorPlan.bounds(padding: 0.45)
        }
        var minX = receiverPosition.x - 2.8
        var maxX = receiverPosition.x + 2.8
        var minY = receiverPosition.y - 2.8
        var maxY = receiverPosition.y + 2.8
        for a in anchors {
            if let p = a.position {
                minX = min(minX, p.x - 0.7)
                maxX = max(maxX, p.x + 0.7)
                minY = min(minY, p.y - 0.7)
                maxY = max(maxY, p.y + 0.7)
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
        floorPlan = FloorPlan(name: "Mapped Room", walls: walls)
        rtiSolver.invalidateCache()
    }

    private func showToast(_ message: String) {
        toastMessage = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [weak self] in
            if self?.toastMessage == message {
                self?.toastMessage = nil
            }
        }
    }
}
