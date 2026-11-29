import Foundation

/// Processes raw per-emitter RF RSSI streams into 3-sample median-filtered baselines,
/// attenuation shadows, short-window variance (VRTI), and normalized motion Z-scores
/// calibrated for real 2.4 GHz BLE channel-37/38/39 hopping noise.
public final class RFLinkProcessor {
    private struct LinkBuffer {
        var rawTriplet: [Double] = []
        var samples: [(timestamp: TimeInterval, rssi: Double)] = []
        var baselineMean: Double
        var baselineVariance: Double
        var isBaselineLocked: Bool = false
    }

    private var buffers: [String: LinkBuffer] = [:]
    private var defaultBaselinesLocked: Bool = false
    public let varianceWindowSeconds: TimeInterval
    public let maxHistoryPoints: Int
    public let baselineAlpha: Double

    public init(
        varianceWindowSeconds: TimeInterval = 3.0,
        maxHistoryPoints: Int = 80,
        baselineAlpha: Double = 0.025
    ) {
        self.varianceWindowSeconds = varianceWindowSeconds
        self.maxHistoryPoints = maxHistoryPoints
        self.baselineAlpha = baselineAlpha
    }

    public func reset() {
        buffers.removeAll()
        defaultBaselinesLocked = false
    }

    /// Locks all current EWMA baselines as the empty-room reference (for Attenuation RTI).
    public func lockBaselines() {
        defaultBaselinesLocked = true
        for key in buffers.keys {
            buffers[key]?.isBaselineLocked = true
        }
    }

    /// Unlocks baselines so they adapt slowly over time.
    public func unlockBaselines() {
        defaultBaselinesLocked = false
        for key in buffers.keys {
            buffers[key]?.isBaselineLocked = false
        }
    }

    /// Re-baselines a single emitter (e.g., after a moved phone/tablet settles in a new location).
    public func rebaseline(emitterID: String, toMean mean: Double, variance: Double = 1.5) {
        if var buf = buffers[emitterID] {
            guard !buf.isBaselineLocked else { return }
            buf.baselineMean = mean
            buf.baselineVariance = max(0.5, variance)
            buffers[emitterID] = buf
        }
    }

    /// Exports all calibrated baselines for on-disk persistence across launches.
    public func exportBaselines() -> [SavedLinkBaseline] {
        let now = Date()
        return buffers.map { key, buf in
            SavedLinkBaseline(
                emitterID: key,
                baselineMean: buf.baselineMean,
                baselineVariance: buf.baselineVariance,
                isLocked: buf.isBaselineLocked,
                savedAt: now
            )
        }
    }

    /// Restores previously saved baselines from disk.
    public func restoreBaselines(_ saved: [SavedLinkBaseline]) {
        defaultBaselinesLocked = saved.contains(where: \.isLocked)
        for item in saved {
            if var existing = buffers[item.emitterID] {
                existing.baselineMean = item.baselineMean
                existing.baselineVariance = max(0.35, item.baselineVariance)
                existing.isBaselineLocked = item.isLocked
                buffers[item.emitterID] = existing
            } else {
                buffers[item.emitterID] = LinkBuffer(
                    samples: [],
                    baselineMean: item.baselineMean,
                    baselineVariance: max(0.35, item.baselineVariance),
                    isBaselineLocked: item.isLocked
                )
            }
        }
    }

    /// Ingests a new RSSI reading for an emitter; applies a 3-packet median filter to suppress
    /// single-channel BLE 37/38/39 deep fades while preserving genuine human body shadowing.
    public func ingest(
        emitterID: String,
        rssi: Double,
        timestamp: TimeInterval,
        phoneIsStationary: Bool = true
    ) {
        guard rssi > -115.0 && rssi < 0.0 else { return }

        if var buf = buffers[emitterID] {
            buf.rawTriplet.append(rssi)
            if buf.rawTriplet.count > 5 {
                buf.rawTriplet.removeFirst(buf.rawTriplet.count - 5)
            }
            let filtered = Self.hampelFilter(buf.rawTriplet, latest: rssi)

            buf.samples.append((timestamp, filtered))
            if buf.samples.count > maxHistoryPoints {
                buf.samples.removeFirst(buf.samples.count - maxHistoryPoints)
            }

            if !buf.isBaselineLocked && phoneIsStationary {
                let delta = filtered - buf.baselineMean
                let effectiveAlpha = abs(delta) > 4.0 ? baselineAlpha * 0.12 : baselineAlpha
                buf.baselineMean += effectiveAlpha * delta
                let instVar = delta * delta
                buf.baselineVariance = (1.0 - effectiveAlpha) * buf.baselineVariance + effectiveAlpha * min(instVar, 36.0)
                buf.baselineVariance = max(1.2, buf.baselineVariance)
            }
            buffers[emitterID] = buf
        } else {
            buffers[emitterID] = LinkBuffer(
                rawTriplet: [rssi],
                samples: [(timestamp, rssi)],
                baselineMean: rssi,
                baselineVariance: 2.5,
                isBaselineLocked: defaultBaselinesLocked
            )
        }
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return -80.0 }
        return sorted[sorted.count / 2]
    }

    /// 5-sample Hampel MAD outlier filter suppressing BLE ch 37/38/39 spikes while keeping body shadow steps.
    private static func hampelFilter(_ window: [Double], latest: Double) -> Double {
        guard window.count >= 3 else { return latest }
        let med = median(window)
        let devs = window.map { abs($0 - med) }
        let mad = max(1.5, median(devs) * 1.4826)
        if abs(latest - med) > 2.5 * mad {
            return med
        }
        return 0.6 * latest + 0.4 * med
    }

    /// Evaluates current RF link states for all positioned stationary anchors.
    public func evaluateLinks(
        anchors: [RFEmitter],
        receiverPosition: Point2D,
        floorPlan: FloorPlan,
        now: TimeInterval
    ) -> [RFLinkState] {
        var states: [RFLinkState] = []

        let staleCutoff = now - 30.0
        for anchor in anchors {
            guard let emitterPos = anchor.position,
                  let buf = buffers[anchor.id],
                  let latest = buf.samples.last,
                  latest.timestamp >= staleCutoff else {
                continue
            }

            let cutoff = now - varianceWindowSeconds
            let recent = buf.samples.filter { $0.timestamp >= cutoff }
            let activeWindow = recent.isEmpty ? [latest] : recent

            let windowValues = activeWindow.map(\.rssi)
            let mean = windowValues.reduce(0, +) / Double(windowValues.count)
            let variance: Double
            if windowValues.count >= 2 {
                let sq = windowValues.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) }
                variance = sq / Double(windowValues.count - 1)
            } else {
                variance = 0.0
            }

            // Positive attenuation means signal dropped below baseline (human body shadowing).
            let attenuation = max(0.0, buf.baselineMean - mean)
            let noiseStd = max(1.6, buf.baselineVariance.squareRoot())
            let shadowZ = attenuation / noiseStd
            let staLta = variance.squareRoot() / noiseStd

            let duration: TimeInterval
            if let firstTs = activeWindow.first?.timestamp, activeWindow.count >= 2 {
                duration = max(0.2, latest.timestamp - firstTs)
            } else {
                duration = varianceWindowSeconds
            }
            let rate = Double(activeWindow.count) / duration
            let rateConfidence = max(0.45, min(1.0, rate / 1.2))
            let motionZ = max(shadowZ, staLta * 1.08) * rateConfidence
            let crossings = floorPlan.wallCrossings(from: emitterPos, to: receiverPosition).count

            states.append(
                RFLinkState(
                    emitterID: anchor.id,
                    emitterName: anchor.name,
                    emitterPosition: emitterPos,
                    receiverPosition: receiverPosition,
                    rawRSSI: latest.rssi,
                    baselineRSSI: buf.baselineMean,
                    attenuationDB: attenuation,
                    rollingVariance: variance,
                    motionZScore: motionZ,
                    packetRateHz: rate,
                    wallCrossings: crossings,
                    recentRSSIHistory: buf.samples.suffix(48).map(\.rssi)
                )
            )
        }

        return states.sorted { $0.motionZScore > $1.motionZScore }
    }
}
