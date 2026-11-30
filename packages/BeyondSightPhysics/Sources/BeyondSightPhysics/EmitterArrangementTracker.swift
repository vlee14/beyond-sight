import Foundation

/// Outcome of evaluating whether an emitter stayed stationary, relocated to a new resting spot,
/// or is actively moving (e.g. a carried phone/tablet/watch).
public struct ArrangementUpdate: Sendable {
    public var emitterID: String
    public var mobility: EmitterMobility
    public var updatedPosition: Point2D?
    public var newBaselineMean: Double?
    public var reason: String?

    public init(
        emitterID: String,
        mobility: EmitterMobility,
        updatedPosition: Point2D? = nil,
        newBaselineMean: Double? = nil,
        reason: String? = nil
    ) {
        self.emitterID = emitterID
        self.mobility = mobility
        self.updatedPosition = updatedPosition
        self.newBaselineMean = newBaselineMean
        self.reason = reason
    }
}

/// Tracks multi-timescale RSSI shifts per emitter so that when a movable emitter
/// (phone, tablet, laptop) changes position in the mapped space, Beyond Sight detects the
/// sustained shift, updates its estimated map placement, and re-baselines it without
/// confusing it with a transient human Fresnel-zone crossing.
public final class EmitterArrangementTracker {
    private struct TrackState {
        var referenceMean: Double
        var shiftedSince: TimeInterval?
        var highVarianceSince: TimeInterval?
        var calmSince: TimeInterval?
        var recentSamples: [(timestamp: TimeInterval, rssi: Double)] = []
    }

    private var states: [String: TrackState] = [:]

    /// Sustained shift magnitude (dB) required to classify an emitter as relocated.
    public let relocationThresholdDB: Double
    /// How long (seconds) the new steady RSSI must persist before updating arrangement.
    public let relocationHoldSeconds: TimeInterval
    /// Sustained std-dev (dB) indicating active continuous device movement.
    public let activeMotionStdThresholdDB: Double

    public init(
        relocationThresholdDB: Double = 8.5,
        relocationHoldSeconds: TimeInterval = 12.0,
        activeMotionStdThresholdDB: Double = 6.5
    ) {
        self.relocationThresholdDB = relocationThresholdDB
        self.relocationHoldSeconds = relocationHoldSeconds
        self.activeMotionStdThresholdDB = activeMotionStdThresholdDB
    }

    public func reset() {
        states.removeAll()
    }

    public func seedBaseline(emitterID: String, mean: Double) {
        if var st = states[emitterID] {
            st.referenceMean = mean
            st.shiftedSince = nil
            states[emitterID] = st
        } else {
            states[emitterID] = TrackState(referenceMean: mean)
        }
    }

    /// Evaluates an incoming stationary-phone RSSI sample and detects relocation or continuous mobility.
    public func observe(
        emitter: RFEmitter,
        rssi: Double,
        receiverPosition: Point2D,
        timestamp: TimeInterval,
        phoneIsStationary: Bool
    ) -> ArrangementUpdate? {
        guard phoneIsStationary, !emitter.isUserLocked, rssi > -115.0 && rssi < 0.0 else { return nil }

        var st = states[emitter.id] ?? TrackState(referenceMean: rssi)
        st.recentSamples.append((timestamp, rssi))
        let cutoff = timestamp - 10.0
        st.recentSamples.removeAll { $0.timestamp < cutoff }

        guard st.recentSamples.count >= 4 else {
            states[emitter.id] = st
            return nil
        }

        let vals = st.recentSamples.map(\.rssi)
        let mean = vals.reduce(0, +) / Double(vals.count)
        let variance = vals.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(max(1, vals.count - 1))
        let stdDev = variance.squareRoot()
        let shiftDB = mean - st.referenceMean

        // 1. Continuous high variance => emitter is actively moving (carried phone/watch/tablet).
        // Fixed smart-home infrastructure (TVs, speakers, lights, hubs, APs) never walks around on its own;
        // high RSSI volatility on those links is human motion crossing the Fresnel zone.
        let isFixedInfra: Bool = {
            switch emitter.kind {
            case .smartTV, .smartSpeaker, .smartLight, .iotPlug, .router, .wifiAP, .espCSI:
                return true
            case .computer, .appleDevice, .wearable, .unknown:
                return false
            }
        }()
        if !isFixedInfra && stdDev >= 10.5 {
            st.calmSince = nil
            if st.highVarianceSince == nil {
                st.highVarianceSince = timestamp
            }
            if let since = st.highVarianceSince, timestamp - since >= 10.0 {
                st.shiftedSince = nil
                states[emitter.id] = st
                if emitter.mobility != .mobile {
                    return ArrangementUpdate(
                        emitterID: emitter.id,
                        mobility: .mobile,
                        reason: "Continuous RSSI volatility (σ=\(String(format: "%.1f", stdDev)) dB)"
                    )
                }
                return nil
            }
        } else {
            st.highVarianceSince = nil
        }

        // 2. Sustained steady shift => emitter relocated to a new resting spot!
        if abs(shiftDB) >= relocationThresholdDB && stdDev < activeMotionStdThresholdDB {
            st.calmSince = nil
            if st.shiftedSince == nil {
                st.shiftedSince = timestamp
            }
            if let since = st.shiftedSince, timestamp - since >= relocationHoldSeconds {
                // Estimate updated radial distance from log-distance ratio: d_new = d_old * 10^(-shiftDB / (10 * n))
                let updatedPos = estimateRelocatedPosition(
                    emitter: emitter,
                    receiverPosition: receiverPosition,
                    deltaRSSI: shiftDB
                )
                st.referenceMean = mean
                st.shiftedSince = nil
                states[emitter.id] = st

                return ArrangementUpdate(
                    emitterID: emitter.id,
                    mobility: .relocated,
                    updatedPosition: updatedPos,
                    newBaselineMean: mean,
                    reason: String(format: "Sustained %+.1f dB shift — updated estimated position", shiftDB)
                )
            }
        } else {
            st.shiftedSince = nil
            // If previously marked mobile or relocated and now calm for 5+ seconds, settle back to stationary.
            if (emitter.mobility == .mobile || emitter.mobility == .relocated) && stdDev < 2.0 {
                if st.calmSince == nil {
                    st.calmSince = timestamp
                }
                if let calmStart = st.calmSince, timestamp - calmStart >= 5.0 {
                    st.referenceMean = mean
                    st.calmSince = nil
                    states[emitter.id] = st
                    return ArrangementUpdate(
                        emitterID: emitter.id,
                        mobility: .stationary,
                        newBaselineMean: mean,
                        reason: "Device settled"
                    )
                }
            } else {
                st.calmSince = nil
            }
        }

        states[emitter.id] = st
        return nil
    }

    private func estimateRelocatedPosition(
        emitter: RFEmitter,
        receiverPosition: Point2D,
        deltaRSSI: Double
    ) -> Point2D? {
        guard let oldPos = emitter.position else { return nil }
        let vx = oldPos.x - receiverPosition.x
        let vy = oldPos.y - receiverPosition.y
        let oldDist = max(0.4, (vx * vx + vy * vy).squareRoot())
        let n = max(1.8, min(3.5, emitter.pathLossExponent))

        // Positive deltaRSSI means emitter moved closer; negative means moved farther.
        let scaleFactor = pow(10.0, -deltaRSSI / (10.0 * n))
        let newDist = max(0.5, min(9.0, oldDist * scaleFactor))
        let ux = vx / oldDist
        let uy = vy / oldDist
        return Point2D(x: receiverPosition.x + ux * newDist, y: receiverPosition.y + uy * newDist)
    }
}
