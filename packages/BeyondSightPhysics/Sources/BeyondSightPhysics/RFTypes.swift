import Foundation

public enum EmitterKind: String, Codable, Hashable, Sendable, CaseIterable {
    case smartLight = "Smart Light"
    case smartSpeaker = "Smart Speaker"
    case smartTV = "Smart TV"
    case iotPlug = "IoT Plug / Hub"
    case routerBeacon = "Router / Mesh"
    case computer = "Computer"
    case appleDevice = "Apple Device"
    case wearable = "Wearable"
    case espCSI = "ESP32-S3 CSI"
    case unknown = "RF Beacon"

    /// Heuristic prior for whether this device type is likely stationary in a room.
    public var likelyStationary: Bool {
        switch self {
        case .smartLight, .smartSpeaker, .smartTV, .iotPlug, .routerBeacon, .espCSI:
            return true
        case .computer, .appleDevice, .wearable, .unknown:
            return false
        }
    }
}

/// Observed physical mobility state of an RF emitter.
public enum EmitterMobility: String, Codable, Hashable, Sendable {
    case stationary = "Stationary"
    case relocated = "Relocated"
    case mobile = "Moving"
}

/// Persisted per-emitter RF baseline so empty-room calibration survives app restarts.
public struct SavedLinkBaseline: Codable, Hashable, Sendable {
    public var emitterID: String
    public var baselineMean: Double
    public var baselineVariance: Double
    public var isLocked: Bool
    public var savedAt: Date

    public init(
        emitterID: String,
        baselineMean: Double,
        baselineVariance: Double,
        isLocked: Bool,
        savedAt: Date = Date()
    ) {
        self.emitterID = emitterID
        self.baselineMean = baselineMean
        self.baselineVariance = baselineVariance
        self.isLocked = isLocked
        self.savedAt = savedAt
    }
}

/// Complete serializable floorplan map, emitter arrangement, and RF baseline snapshot.
public struct SavedWorkspaceSnapshot: Codable, Sendable {
    public var schemaVersion: Int
    public var savedAt: Date
    public var floorPlan: FloorPlan
    public var receiverPosition: Point2D
    public var emitters: [RFEmitter]
    public var baselines: [SavedLinkBaseline]
    public var baselineSavedAt: Date?

    public init(
        schemaVersion: Int = 1,
        savedAt: Date = Date(),
        floorPlan: FloorPlan,
        receiverPosition: Point2D,
        emitters: [RFEmitter],
        baselines: [SavedLinkBaseline],
        baselineSavedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.savedAt = savedAt
        self.floorPlan = floorPlan
        self.receiverPosition = receiverPosition
        self.emitters = emitters
        self.baselines = baselines
        self.baselineSavedAt = baselineSavedAt
    }
}

/// An ambient wireless emitter discovered passively (BLE, Bonjour, or CSI bridge).
public struct RFEmitter: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var vendor: String
    public var kind: EmitterKind
    public var position: Point2D?
    public var positionUncertaintyMeters: Double
    public var txPowerAt1m: Double
    public var pathLossExponent: Double
    public var isStationaryAnchor: Bool
    public var isUserLocked: Bool
    public var mobility: EmitterMobility
    public var lastRSSI: Double
    public var lastSeen: Date
    public var sampleCount: Int

    public init(
        id: String,
        name: String,
        vendor: String = "Unknown",
        kind: EmitterKind = .unknown,
        position: Point2D? = nil,
        positionUncertaintyMeters: Double = 3.0,
        txPowerAt1m: Double = -59.0,
        pathLossExponent: Double = 2.4,
        isStationaryAnchor: Bool = false,
        isUserLocked: Bool = false,
        mobility: EmitterMobility = .stationary,
        lastRSSI: Double = -85.0,
        lastSeen: Date = Date(),
        sampleCount: Int = 0
    ) {
        self.id = id
        self.name = name
        self.vendor = vendor
        self.kind = kind
        self.position = position
        self.positionUncertaintyMeters = positionUncertaintyMeters
        self.txPowerAt1m = txPowerAt1m
        self.pathLossExponent = pathLossExponent
        self.isStationaryAnchor = isStationaryAnchor
        self.isUserLocked = isUserLocked
        self.mobility = mobility
        self.lastRSSI = lastRSSI
        self.lastSeen = lastSeen
        self.sampleCount = sampleCount
    }
}

/// Single timestamped RF observation linked to the receiver's 2D/3D pose.
public struct RFSample: Codable, Hashable, Sendable {
    public var emitterID: String
    public var timestamp: TimeInterval
    public var rssi: Double
    public var receiverPosition: Point2D
    public var txPowerHint: Double?

    public init(
        emitterID: String,
        timestamp: TimeInterval,
        rssi: Double,
        receiverPosition: Point2D,
        txPowerHint: Double? = nil
    ) {
        self.emitterID = emitterID
        self.timestamp = timestamp
        self.rssi = rssi
        self.receiverPosition = receiverPosition
        self.txPowerHint = txPowerHint
    }
}

/// Live processed state of a single emitter-to-phone RF link.
public struct RFLinkState: Identifiable, Codable, Hashable, Sendable {
    public var id: String { emitterID }
    public var emitterID: String
    public var emitterName: String
    public var emitterPosition: Point2D
    public var receiverPosition: Point2D
    public var rawRSSI: Double
    public var baselineRSSI: Double
    public var attenuationDB: Double
    public var rollingVariance: Double
    public var motionZScore: Double
    public var packetRateHz: Double
    public var wallCrossings: Int
    public var isThroughWall: Bool { wallCrossings > 0 }
    public var recentRSSIHistory: [Double]

    public init(
        emitterID: String,
        emitterName: String,
        emitterPosition: Point2D,
        receiverPosition: Point2D,
        rawRSSI: Double,
        baselineRSSI: Double,
        attenuationDB: Double,
        rollingVariance: Double,
        motionZScore: Double,
        packetRateHz: Double,
        wallCrossings: Int,
        recentRSSIHistory: [Double] = []
    ) {
        self.emitterID = emitterID
        self.emitterName = emitterName
        self.emitterPosition = emitterPosition
        self.receiverPosition = receiverPosition
        self.rawRSSI = rawRSSI
        self.baselineRSSI = baselineRSSI
        self.attenuationDB = attenuationDB
        self.rollingVariance = rollingVariance
        self.motionZScore = motionZScore
        self.packetRateHz = packetRateHz
        self.wallCrossings = wallCrossings
        self.recentRSSIHistory = recentRSSIHistory
    }

    public var linkDistanceMeters: Double {
        emitterPosition.distance(to: receiverPosition)
    }

    /// Maximum radius of the 2.44 GHz First Fresnel Zone at the midpoint of the link (in meters).
    public var maxFresnelRadiusMeters: Double {
        let wavelength = 0.1229 // c / 2.44 GHz
        let d = max(0.2, linkDistanceMeters)
        return (wavelength * d * 0.25).squareRoot()
    }
}

public enum RTIMode: String, Codable, Hashable, Sendable, CaseIterable {
    case fused = "Fused (Shadow + Variance)"
    case variance = "Variance RTI (No Cal Needed)"
    case attenuation = "Attenuation RTI (Shadow)"
}

/// Coarse target spatial footprint & motion classification inferred purely from scalar RF RTI fields.
public struct TargetEstimate: Codable, Hashable, Sendable {
    public var center: Point2D
    public var semiMajorMeters: Double
    public var semiMinorMeters: Double
    public var orientationRadians: Double
    public var footprintAreaM2: Double
    public var estimatedHeightMeters: Double
    public var speedMps: Double
    public var headingRadians: Double
    public var classification: String

    public init(
        center: Point2D,
        semiMajorMeters: Double,
        semiMinorMeters: Double,
        orientationRadians: Double,
        footprintAreaM2: Double,
        estimatedHeightMeters: Double,
        speedMps: Double,
        headingRadians: Double,
        classification: String
    ) {
        self.center = center
        self.semiMajorMeters = semiMajorMeters
        self.semiMinorMeters = semiMinorMeters
        self.orientationRadians = orientationRadians
        self.footprintAreaM2 = footprintAreaM2
        self.estimatedHeightMeters = estimatedHeightMeters
        self.speedMps = speedMps
        self.headingRadians = headingRadians
        self.classification = classification
    }
}

/// Reconstructed 2D Radio Tomographic Imaging frame.
public struct RTIFrame: Codable, Hashable, Sendable {
    public var timestamp: TimeInterval
    public var grid: VoxelGrid
    public var values: [Double]
    public var maxIntensity: Double
    public var peakPosition: Point2D?
    public var throughWallDetected: Bool
    public var activeLinkCount: Int
    public var mode: RTIMode
    public var confidence: Double
    public var motionTrail: [Point2D]
    public var target: TargetEstimate?

    public init(
        timestamp: TimeInterval,
        grid: VoxelGrid,
        values: [Double],
        maxIntensity: Double,
        peakPosition: Point2D?,
        throughWallDetected: Bool,
        activeLinkCount: Int,
        mode: RTIMode,
        confidence: Double = 0.0,
        motionTrail: [Point2D] = [],
        target: TargetEstimate? = nil
    ) {
        self.timestamp = timestamp
        self.grid = grid
        self.values = values
        self.maxIntensity = maxIntensity
        self.peakPosition = peakPosition
        self.throughWallDetected = throughWallDetected
        self.activeLinkCount = activeLinkCount
        self.mode = mode
        self.confidence = confidence
        self.motionTrail = motionTrail
        self.target = target
    }
}

/// Spatial sample collected during walk-around RF field painting.
public struct FieldVoxelSample: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var position: Point2D
    public var meanRSSI: Double
    public var emitterID: String
    public var wallCrossings: Int
    public var timestamp: TimeInterval

    public init(
        id: UUID = UUID(),
        position: Point2D,
        meanRSSI: Double,
        emitterID: String,
        wallCrossings: Int,
        timestamp: TimeInterval
    ) {
        self.id = id
        self.position = position
        self.meanRSSI = meanRSSI
        self.emitterID = emitterID
        self.wallCrossings = wallCrossings
        self.timestamp = timestamp
    }
}

/// Optional Tier-2 ESP32-S3 Wi-Fi CSI packet ingested over local WebSocket/UDP.
public struct CSIPacket: Codable, Hashable, Sendable {
    public var nodeID: String
    public var timestamp: TimeInterval
    public var rssi: Double
    public var amplitudes: [Double]
    public var phases: [Double]?

    public init(
        nodeID: String,
        timestamp: TimeInterval,
        rssi: Double,
        amplitudes: [Double],
        phases: [Double]? = nil
    ) {
        self.nodeID = nodeID
        self.timestamp = timestamp
        self.rssi = rssi
        self.amplitudes = amplitudes
        self.phases = phases
    }

    /// Scalar perturbation metric derived from subcarrier amplitude variance.
    public var subcarrierEnergy: Double {
        guard !amplitudes.isEmpty else { return 0 }
        let mean = amplitudes.reduce(0, +) / Double(amplitudes.count)
        let variance = amplitudes.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(amplitudes.count)
        return variance.squareRoot()
    }
}
