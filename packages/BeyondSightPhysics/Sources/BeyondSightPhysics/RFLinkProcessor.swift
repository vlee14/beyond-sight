import Foundation

/// Processes raw per-emitter RF RSSI streams through a 4-stage cleanup pipeline:
///   1. Zero-latency 120ms BLE ch 37/38/39 burst diversity combining
///   2. 5-sample Hampel MAD outlier rejection (2.2*MAD)
///   3. Adaptive 1D Kalman smoothing (tight on stationary ripple, fast on body shadowing)
///   4. Huber-Winsorized rolling variance + STA/LTA Z-score normalization
public final class RFLinkProcessor {
    private struct LinkBuffer {
        var burstStartTs: TimeInterval = -.infinity
        var burstValues: [Double] = []
        var rawTriplet: [Double] = []
        var kfX: Double
        var kfP: Double = 4.0
        var kfTs: TimeInterval = 0
        var kfInit: Bool = false
        var prevKfX: Double
        var prevKfP: Double = 4.0
        var prevKfTs: TimeInterval = 0
        var prevKfInit: Bool = false
        var samples: [(timestamp: TimeInterval, rssi: Double)] = []
        var baselineMean: Double
        var baselineVariance: Double
        var isBaselineLocked: Bool = false

        init(baselineMean: Double, baselineVariance: Double, isBaselineLocked: Bool) {
            self.kfX = baselineMean
            self.prevKfX = baselineMean
            self.baselineMean = baselineMean
            self.baselineVariance = max(1.2, baselineVariance)
            self.isBaselineLocked = isBaselineLocked
        }

        func combineBurst() -> Double {
            guard !burstValues.isEmpty else { return baselineMean }
            if burstValues.count == 1 { return burstValues[0] }
            let sorted = burstValues.sorted()
            if sorted.count == 2 {
                return 0.65 * sorted[1] + 0.35 * sorted[0]
            }
            let start = sorted.count / 2
            let slice = sorted[start...]
            return slice.reduce(0.0, +) / Double(slice.count)
        }

        mutating func applyKalman(cleaned: Double, timestamp: TimeInterval, fromPrev: Bool) -> Double {
            let initFlag = fromPrev ? prevKfInit : kfInit
            let x0 = fromPrev ? prevKfX : kfX
            let p0 = fromPrev ? prevKfP : kfP
            let ts0 = fromPrev ? prevKfTs : kfTs

            if !initFlag {
                kfX = cleaned
                kfP = 4.0
                kfTs = timestamp
                kfInit = true
                return cleaned
            }

            let dt = max(0.05, min(2.0, timestamp - ts0))
            let innov = cleaned - x0
            let qRate = abs(innov) < 3.5 ? 1.8 : 6.5
            let pPred = p0 + qRate * dt
            let k = pPred / (pPred + 4.5)
            let xNew = x0 + k * innov
            kfX = xNew
            kfP = (1.0 - k) * pPred
            kfTs = timestamp
            kfInit = true
            return xNew
        }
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
                    baselineMean: item.baselineMean,
                    baselineVariance: max(1.2, item.baselineVariance),
                    isBaselineLocked: item.isLocked
                )
            }
        }
    }

    /// Ingests a new RSSI reading through 120ms burst diversity combining, 5-sample Hampel MAD
    /// outlier rejection, and adaptive 1D Kalman smoothing.
    public func ingest(
        emitterID: String,
        rssi: Double,
        timestamp: TimeInterval,
        phoneIsStationary: Bool = true
    ) {
        guard rssi > -115.0 && rssi < 0.0 else { return }

        if var buf = buffers[emitterID] {
            let sameBurst = (timestamp - buf.burstStartTs) >= 0.0
                && (timestamp - buf.burstStartTs) <= 0.12
                && !buf.burstValues.isEmpty
                && !buf.samples.isEmpty

            if sameBurst {
                if buf.burstValues.count < 6 {
                    buf.burstValues.append(rssi)
                }
                let combined = buf.combineBurst()
                if buf.rawTriplet.isEmpty {
                    buf.rawTriplet.append(combined)
                } else {
                    buf.rawTriplet[buf.rawTriplet.count - 1] = combined
                }
                let hampel = Self.hampelFilter(buf.rawTriplet, latest: combined)
                let smooth = buf.applyKalman(cleaned: hampel, timestamp: timestamp, fromPrev: true)
                buf.samples[buf.samples.count - 1] = (timestamp, smooth)
                buffers[emitterID] = buf
                return
            }

            buf.prevKfInit = buf.kfInit
            buf.prevKfX = buf.kfX
            buf.prevKfP = buf.kfP
            buf.prevKfTs = buf.kfTs
            buf.burstStartTs = timestamp
            buf.burstValues = [rssi]

            buf.rawTriplet.append(rssi)
            if buf.rawTriplet.count > 5 {
                buf.rawTriplet.removeFirst(buf.rawTriplet.count - 5)
            }
            let hampel = Self.hampelFilter(buf.rawTriplet, latest: rssi)
            let filtered = buf.applyKalman(cleaned: hampel, timestamp: timestamp, fromPrev: false)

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
            var buf = LinkBuffer(
                baselineMean: rssi,
                baselineVariance: 2.5,
                isBaselineLocked: defaultBaselinesLocked
            )
            buf.burstStartTs = timestamp
            buf.burstValues = [rssi]
            buf.rawTriplet = [rssi]
            _ = buf.applyKalman(cleaned: rssi, timestamp: timestamp, fromPrev: false)
            buf.samples = [(timestamp, rssi)]
            buffers[emitterID] = buf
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
        let mad = max(1.2, median(devs) * 1.4826)
        if abs(latest - med) > 2.2 * mad {
            return med
        }
        return 0.55 * latest + 0.45 * med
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
                let clipDB = max(5.0, max(1.6, buf.baselineVariance.squareRoot()) * 3.0)
                let sq = windowValues.reduce(0.0) { acc, r in
                    let d = max(-clipDB, min(clipDB, r - mean))
                    return acc + d * d
                }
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
