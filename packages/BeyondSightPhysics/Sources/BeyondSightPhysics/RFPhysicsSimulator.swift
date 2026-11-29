import Foundation

/// Deterministic SplitMix64 PRNG so physics demos and unit tests are reproducible.
public struct SeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    public mutating func nextUnitDouble() -> Double {
        Double(next() >> 11) * (1.0 / Double(1 << 53))
    }

    /// Standard Gaussian sample via Box-Muller transform.
    public mutating func nextGaussian(stdDev: Double = 1.0) -> Double {
        let u1 = max(1e-12, nextUnitDouble())
        let u2 = nextUnitDouble()
        let z0 = (-2.0 * log(u1)).squareRoot() * cos(2.0 * Double.pi * u2)
        return z0 * stdDev
    }
}

/// Self-contained 2.4 GHz Fresnel + multipath RF physics simulator for demos and automated tests.
public final class RFPhysicsSimulator {
    public let floorPlan: FloorPlan
    public let emitters: [RFEmitter]
    public var receiverPosition: Point2D
    public var humanPosition: Point2D?
    public var humanMotionSpeed: Double = 0.0
    public var noiseStdDB: Double
    private var rng: SeededGenerator
    private var simTime: TimeInterval = 0.0

    public init(
        floorPlan: FloorPlan = .demoTwoRoomApartment(),
        receiverPosition: Point2D = Point2D(x: 1.3, y: 2.5),
        noiseStdDB: Double = 1.1,
        seed: UInt64 = 42
    ) {
        self.floorPlan = floorPlan
        self.receiverPosition = receiverPosition
        self.noiseStdDB = noiseStdDB
        self.rng = SeededGenerator(seed: seed)

        // 8 realistic ambient IoT BLE beacons spanning both rooms (including behind the drywall at x=4).
        self.emitters = [
            RFEmitter(id: "sim-tv", name: "Living Room TV", vendor: "Samsung", kind: .smartTV, position: Point2D(x: 0.4, y: 4.5), positionUncertaintyMeters: 0.25, txPowerAt1m: -56, isStationaryAnchor: true, isUserLocked: true),
            RFEmitter(id: "sim-bulb-1", name: "Floor Lamp Bulb", vendor: "Philips Hue", kind: .smartLight, position: Point2D(x: 0.6, y: 0.6), positionUncertaintyMeters: 0.25, txPowerAt1m: -60, isStationaryAnchor: true, isUserLocked: true),
            RFEmitter(id: "sim-speaker", name: "Shelf Speaker", vendor: "Sonos", kind: .smartSpeaker, position: Point2D(x: 3.4, y: 0.5), positionUncertaintyMeters: 0.25, txPowerAt1m: -58, isStationaryAnchor: true, isUserLocked: true),
            RFEmitter(id: "sim-router", name: "Hallway Mesh Node", vendor: "Ubiquiti", kind: .routerBeacon, position: Point2D(x: 3.5, y: 4.4), positionUncertaintyMeters: 0.25, txPowerAt1m: -54, isStationaryAnchor: true, isUserLocked: true),
            // Behind the drywall partition (x > 4.0) — creates through-wall RF sensing links!
            RFEmitter(id: "sim-desk", name: "Office Smart Plug", vendor: "Matter / Eve", kind: .iotPlug, position: Point2D(x: 7.4, y: 0.7), positionUncertaintyMeters: 0.30, txPowerAt1m: -58, isStationaryAnchor: true, isUserLocked: true),
            RFEmitter(id: "sim-studio", name: "Office Speaker", vendor: "Apple HomePod", kind: .smartSpeaker, position: Point2D(x: 7.5, y: 2.5), positionUncertaintyMeters: 0.30, txPowerAt1m: -57, isStationaryAnchor: true, isUserLocked: true),
            RFEmitter(id: "sim-lamp-2", name: "Office Ceiling Light", vendor: "LIFX", kind: .smartLight, position: Point2D(x: 7.3, y: 4.4), positionUncertaintyMeters: 0.30, txPowerAt1m: -59, isStationaryAnchor: true, isUserLocked: true),
            RFEmitter(id: "sim-hub", name: "Back Wall IoT Hub", vendor: "Aqara", kind: .iotPlug, position: Point2D(x: 5.7, y: 0.4), positionUncertaintyMeters: 0.30, txPowerAt1m: -60, isStationaryAnchor: true, isUserLocked: true)
        ]
    }

    /// Advances the virtual human along a realistic two-room patrol path (including behind the drywall!).
    public func advanceHuman(dt: TimeInterval, autoWalk: Bool = true) {
        simTime += dt
        guard autoWalk else { return }

        // Smooth figure-8 patrol primarily in the adjacent room (x in 4.6..6.8) behind the drywall at x=4!
        let prev = humanPosition
        let t = simTime * 0.42
        let hx = 5.6 + 1.15 * sin(t)
        let hy = 2.5 + 1.45 * sin(t * 0.7 + 0.5)
        let nextPos = Point2D(x: hx, y: hy)
        if let p = prev, dt > 1e-4 {
            humanMotionSpeed = p.distance(to: nextPos) / dt
        } else {
            humanMotionSpeed = 0.8
        }
        humanPosition = nextPos
    }

    /// Synthesizes one tick of noisy RSSI samples across all emitters at the current receiver & human state.
    public func sampleAll(at timestamp: TimeInterval? = nil) -> [RFSample] {
        let ts = timestamp ?? simTime
        var out: [RFSample] = []
        out.reserveCapacity(emitters.count)

        for emitter in emitters {
            guard let ePos = emitter.position else { continue }
            let rssi = simulateRSSI(emitter: emitter, emitterPos: ePos, receiverPos: receiverPosition)
            out.append(
                RFSample(
                    emitterID: emitter.id,
                    timestamp: ts,
                    rssi: rssi,
                    receiverPosition: receiverPosition,
                    txPowerHint: emitter.txPowerAt1m
                )
            )
        }
        return out
    }

    /// Simulates RSSI at any arbitrary receiver position (useful for testing synthetic-aperture walks).
    public func simulateRSSI(emitter: RFEmitter, emitterPos: Point2D, receiverPos: Point2D) -> Double {
        let dist = max(0.25, emitterPos.distance(to: receiverPos))
        let wallLoss = floorPlan.estimatedWallAttenuationDB(from: emitterPos, to: receiverPos)
        var rssi = emitter.txPowerAt1m - 10.0 * emitter.pathLossExponent * log10(dist) - wallLoss

        // Human Fresnel-zone shadowing + motion-induced multipath fading.
        if let human = humanPosition {
            let excess = emitterPos.distance(to: human) + receiverPos.distance(to: human) - dist
            let fresnelMargin = 0.35
            if excess < fresnelMargin {
                let proximity = max(0.0, 1.0 - excess / fresnelMargin)
                // Core Fresnel shadow dip up to ~8.5 dB when directly crossing the line of sight.
                let bodyShadowDB = 8.5 * proximity * proximity
                // Motion induces extra rapid multipath fluctuation (variance spike).
                let multipathBoost = (1.5 + 2.8 * min(1.5, humanMotionSpeed)) * proximity
                rssi -= bodyShadowDB
                rssi += rng.nextGaussian(stdDev: multipathBoost)
            }
        }

        // Ambient receiver thermal + background multipath jitter.
        rssi += rng.nextGaussian(stdDev: noiseStdDB)
        return rssi
    }
}
