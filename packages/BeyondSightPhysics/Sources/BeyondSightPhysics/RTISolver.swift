import Foundation

/// Radio Tomographic Imaging (RTI) and Variance-Based RTI (VRTI) solver.
///
/// Uses the Woodbury push-through dual identity:
///     Pi = (W^T W + alpha * C_x^-1)^-1 W^T = C_x W^T (W C_x W^T + alpha * I_N)^-1
/// This reduces the matrix inversion from M x M (voxels, ~400) to N x N (RF links, ~6..32),
/// eliminating C_x^-1 numerical instability and running in < 2 ms in pure Swift.
public final class RTISolver {
    public struct Configuration: Codable, Hashable, Sendable {
        /// Excess path length lambda (meters) defining the Fresnel ellipse width.
        public var excessPathLengthMeters: Double
        /// Spatial correlation decay constant delta_c (meters) in covariance matrix C_x.
        public var correlationDistanceMeters: Double
        /// Tikhonov regularization factor alpha.
        public var regularizationAlpha: Double
        /// Motion threshold for flagging a peak target / through-wall event.
        public var detectionThreshold: Double

        public init(
            excessPathLengthMeters: Double = 0.28,
            correlationDistanceMeters: Double = 1.25,
            regularizationAlpha: Double = 0.65,
            detectionThreshold: Double = 0.32
        ) {
            self.excessPathLengthMeters = excessPathLengthMeters
            self.correlationDistanceMeters = correlationDistanceMeters
            self.regularizationAlpha = regularizationAlpha
            self.detectionThreshold = detectionThreshold
        }
    }

    public var config: Configuration

    // Cached geometry projection matrix Pi (M x N, row-major) + temporal post-processing state.
    private var cachedGrid: VoxelGrid?
    private var cachedSignature: [String] = []
    private var cachedReceiver: Point2D?
    private var cachedPi: [Double] = []
    private var cachedLinkCount: Int = 0
    private var temporalField: [Double] = []
    private var trackedPos: Point2D?
    private var trackedVel: Point2D = .zero
    private var lastTrackTs: TimeInterval = 0
    private var lastSolveTs: TimeInterval?
    private var consecutiveHits: Int = 0
    private var motionTrail: [Point2D] = []
    private var smoothedMajor: Double = 0.42
    private var smoothedMinor: Double = 0.28
    private var smoothedOrient: Double = 0.0
    private var hasFootprint: Bool = false

    public init(config: Configuration = Configuration()) {
        self.config = config
    }

    public func resetTemporalState() {
        temporalField = []
        trackedPos = nil
        trackedVel = .zero
        lastTrackTs = 0
        lastSolveTs = nil
        consecutiveHits = 0
        motionTrail = []
        hasFootprint = false
    }

    public func invalidateCache() {
        cachedGrid = nil
        cachedSignature = []
        cachedReceiver = nil
        cachedPi = []
        cachedLinkCount = 0
        resetTemporalState()
    }

    /// Reconstructs a 2D RF attenuation/motion heatmap with 3x3 Gaussian spatial smoothing,
    /// asymmetric temporal persistence, sub-voxel centroid, and Alpha-Beta Kalman target tracking.
    public func solve(
        links: [RFLinkState],
        grid: VoxelGrid,
        mode: RTIMode = .fused,
        timestamp: TimeInterval
    ) -> RTIFrame {
        let m = grid.count
        let n = links.count
        guard n > 0, m > 0 else {
            resetTemporalState()
            return RTIFrame(
                timestamp: timestamp,
                grid: grid,
                values: Array(repeating: 0.0, count: m),
                maxIntensity: 0.0,
                peakPosition: nil,
                throughWallDetected: false,
                activeLinkCount: 0,
                mode: mode,
                confidence: 0.0,
                motionTrail: []
            )
        }

        // Canonicalize link order by emitterID so dynamic motionZScore rank swaps
        // never bust the Woodbury Cholesky projection cache.
        let ordered = links.sorted { $0.emitterID < $1.emitterID }
        let receiverPos = ordered[0].receiverPosition
        let sig = ordered.map { "\($0.emitterID)@\((Int(($0.emitterPosition.x * 20).rounded()))),\((Int(($0.emitterPosition.y * 20).rounded())))" }
        let receiverMoved = cachedReceiver.map { $0.distance(to: receiverPos) > 0.12 } ?? true
        let gridChanged = cachedGrid != grid

        if gridChanged || cachedSignature != sig || receiverMoved || cachedLinkCount != n {
            cachedPi = computeProjectionMatrix(links: ordered, grid: grid)
            cachedGrid = grid
            cachedSignature = sig
            cachedReceiver = receiverPos
            cachedLinkCount = n
            if gridChanged || temporalField.count != m {
                temporalField = []
                lastSolveTs = nil
            }
        }

        // 1. Packet-rate confidence & gentle noise-floor Z-gate weighted measurement vector y in R^N
        var y = Array(repeating: 0.0, count: n)
        for i in 0..<n {
            let link = ordered[i]
            let rateConf = max(0.45, min(1.0, link.packetRateHz / 1.0))
            let zGate = max(0.25, min(1.0, (link.motionZScore - 0.5) / 0.9))
            let raw: Double
            switch mode {
            case .attenuation:
                raw = max(0.0, link.attenuationDB)
            case .variance:
                raw = max(0.0, link.rollingVariance.squareRoot())
            case .fused:
                raw = 0.55 * max(0.0, link.attenuationDB) + 0.45 * max(0.0, link.rollingVariance.squareRoot() * 1.4)
            }
            y[i] = raw * rateConf * zGate
        }

        // Matrix-vector product: x_raw = Pi * y
        var rawValues = Array(repeating: 0.0, count: m)
        for row in 0..<m {
            var acc = 0.0
            let rowOffset = row * n
            for col in 0..<n {
                acc += cachedPi[rowOffset + col] * y[col]
            }
            rawValues[row] = max(0.0, acc)
        }

        // 2. 3x3 separable Gaussian spatial smoothing for smooth continuous thermal contours
        let smoothed = gaussianSmooth2D(rawValues, cols: grid.columns, rows: grid.rows)

        // 3. Frame-rate-invariant asymmetric temporal persistence
        let dtSolve = lastSolveTs.map { timestamp - $0 }
        let isDuplicateTs = dtSolve.map { abs($0) <= 1e-4 } ?? false
        if temporalField.count != m {
            temporalField = smoothed
            lastSolveTs = timestamp
        } else if !isDuplicateTs {
            let dt = max(0.01, min(2.0, dtSolve ?? 0.2))
            let alphaAttack = 1.0 - exp(-dt / 0.30)
            let alphaDecay = 1.0 - exp(-dt / 0.80)
            for i in 0..<m {
                let target = smoothed[i]
                let prev = temporalField[i]
                let alpha = target > prev ? alphaAttack : alphaDecay
                temporalField[i] = prev + alpha * (target - prev)
            }
            lastSolveTs = timestamp
        }

        var maxVal = 0.0
        var maxIdx = -1
        for i in 0..<m {
            if temporalField[i] > maxVal {
                maxVal = temporalField[i]
                maxIdx = i
            }
        }

        // 4. Sub-voxel centroid + Alpha-Beta Kalman target smoother + 2-frame confirmation
        var confirmedPeak: Point2D?
        if maxIdx >= 0 && maxVal >= config.detectionThreshold {
            if !isDuplicateTs || trackedPos == nil {
                consecutiveHits = min(100, consecutiveHits + 1)
                let subPt = subvoxelCentroid(temporalField, grid: grid, peakIndex: maxIdx)
                let rawDt = lastTrackTs > 0 ? (timestamp - lastTrackTs) : 0.2
                let dt = max(0.016, min(1.5, rawDt))
                lastTrackTs = timestamp

                let smoothedPt: Point2D
                if let prev = trackedPos {
                    let predX = prev.x + trackedVel.x * dt
                    let predY = prev.y + trackedVel.y * dt
                    let errX = subPt.x - predX
                    let errY = subPt.y - predY
                    let alphaK = 1.0 - exp(-dt / 0.36)
                    let betaK = max(0.02, min(0.25, alphaK * 0.33))
                    let nx = predX + alphaK * errX
                    let ny = predY + alphaK * errY
                    trackedVel = Point2D(
                        x: max(-2.0, min(2.0, trackedVel.x + (betaK / dt) * errX)),
                        y: max(-2.0, min(2.0, trackedVel.y + (betaK / dt) * errY))
                    )
                    smoothedPt = Point2D(x: nx, y: ny)
                } else {
                    trackedVel = .zero
                    smoothedPt = subPt
                }
                trackedPos = smoothedPt
            }

            if let pt = trackedPos, (consecutiveHits >= 2 || maxVal >= config.detectionThreshold * 1.6) {
                confirmedPeak = pt
                if !isDuplicateTs {
                    if motionTrail.last.map({ $0.distance(to: pt) >= 0.08 }) ?? true {
                        motionTrail.append(pt)
                        if motionTrail.count > 18 {
                            motionTrail.removeFirst(motionTrail.count - 18)
                        }
                    }
                }
            }
        } else if !isDuplicateTs {
            consecutiveHits = max(0, consecutiveHits - 1)
            if consecutiveHits == 0 {
                trackedPos = nil
                trackedVel = .zero
                if !motionTrail.isEmpty {
                    motionTrail.removeFirst()
                }
            }
        }

        let confidence = max(0.0, min(1.0, (maxVal - config.detectionThreshold * 0.5) / (config.detectionThreshold * 2.2)))
        let throughWall = confirmedPeak != nil && links.contains { link in
            link.isThroughWall && link.motionZScore >= 2.5 && (link.attenuationDB >= 3.0 || link.rollingVariance >= 6.0)
        }

        let target: TargetEstimate? = confirmedPeak.map { peak in
            estimateTargetFootprint(
                center: peak,
                maxVal: maxVal,
                grid: grid,
                links: links,
                advanceSmoothing: !isDuplicateTs
            )
        }
        if confirmedPeak == nil && consecutiveHits == 0 {
            hasFootprint = false
        }

        return RTIFrame(
            timestamp: timestamp,
            grid: grid,
            values: temporalField,
            maxIntensity: maxVal,
            peakPosition: confirmedPeak,
            throughWallDetected: throughWall,
            activeLinkCount: n,
            mode: mode,
            confidence: confidence,
            motionTrail: motionTrail,
            target: target
        )
    }

    private func estimateTargetFootprint(
        center: Point2D,
        maxVal: Double,
        grid: VoxelGrid,
        links: [RFLinkState],
        advanceSmoothing: Bool
    ) -> TargetEstimate {
        let thresh = max(maxVal * 0.42, config.detectionThreshold * 0.6)
        var sumW = 0.0
        var cxx = 0.0
        var cxy = 0.0
        var cyy = 0.0

        for idx in 0..<temporalField.count {
            let v = temporalField[idx]
            guard v >= thresh else { continue }
            let pt = grid.center(at: idx)
            let dx = pt.x - center.x
            let dy = pt.y - center.y
            guard dx * dx + dy * dy <= 3.24 else { continue }
            let w = v * v
            sumW += w
            cxx += w * dx * dx
            cxy += w * dx * dy
            cyy += w * dy * dy
        }

        let rawMajor: Double
        let rawMinor: Double
        let rawOrient: Double
        if sumW > 1e-9 {
            let sxx = cxx / sumW
            let sxy = cxy / sumW
            let syy = cyy / sumW
            let tr = sxx + syy
            let disc = ((sxx - syy) * (sxx - syy) + 4.0 * sxy * sxy).squareRoot()
            let lam1 = max(0.0, 0.5 * (tr + disc))
            let lam2 = max(0.0, 0.5 * (tr - disc))
            rawMajor = max(0.18, min(1.35, 1.5 * lam1.squareRoot()))
            rawMinor = max(0.15, min(rawMajor, 1.5 * lam2.squareRoot()))
            rawOrient = 0.5 * atan2(2.0 * sxy, sxx - syy)
        } else {
            rawMajor = max(0.22, min(0.45, grid.cellSize * 0.85))
            rawMinor = rawMajor * 0.78
            rawOrient = 0.0
        }

        if !hasFootprint {
            smoothedMajor = rawMajor
            smoothedMinor = rawMinor
            smoothedOrient = rawOrient
            hasFootprint = true
        } else if advanceSmoothing {
            smoothedMajor += 0.35 * (rawMajor - smoothedMajor)
            smoothedMinor += 0.35 * (rawMinor - smoothedMinor)
            var dAng = rawOrient - smoothedOrient
            while dAng > Double.pi * 0.5 { dAng -= Double.pi }
            while dAng < -Double.pi * 0.5 { dAng += Double.pi }
            smoothedOrient += 0.30 * dAng
        }

        let semiMajor = smoothedMajor
        let semiMinor = min(semiMajor, smoothedMinor)
        let area = Double.pi * semiMajor * semiMinor
        let speed = hypot(trackedVel.x, trackedVel.y)
        let heading = atan2(trackedVel.y, trackedVel.x)

        var disruptedCount = 0
        var peakAtten = 0.0
        for l in links where l.motionZScore >= 1.8 {
            disruptedCount += 1
            if l.attenuationDB > peakAtten { peakAtten = l.attenuationDB }
        }
        let trailSpan: Double
        if let first = motionTrail.first, let last = motionTrail.last, motionTrail.count >= 2 {
            trailSpan = first.distance(to: last)
        } else {
            trailSpan = 0.0
        }

        let classification: String
        let estHeight: Double
        if disruptedCount >= 4 && area >= 1.45 {
            classification = "Broad / Multi-Target"
            estHeight = 1.72
        } else if disruptedCount <= 1 && peakAtten < 4.0 && area < 0.45 && speed < 0.35 && trailSpan < 0.4 {
            classification = "Small / Gesture"
            estHeight = 0.85
        } else if speed >= 0.25 || trailSpan >= 0.45 {
            classification = "Person (Moving)"
            estHeight = 1.70
        } else {
            classification = "Person (Stationary)"
            estHeight = 1.65
        }

        return TargetEstimate(
            center: center,
            semiMajorMeters: semiMajor,
            semiMinorMeters: semiMinor,
            orientationRadians: smoothedOrient,
            footprintAreaM2: area,
            estimatedHeightMeters: estHeight,
            speedMps: speed,
            headingRadians: heading,
            classification: classification
        )
    }

    private func gaussianSmooth2D(_ values: [Double], cols: Int, rows: Int) -> [Double] {
        guard cols >= 3, rows >= 3, values.count == cols * rows else { return values }
        var temp = Array(repeating: 0.0, count: values.count)
        for r in 0..<rows {
            let base = r * cols
            for c in 0..<cols {
                let l = c > 0 ? values[base + c - 1] : values[base + c]
                let m = values[base + c]
                let ri = c + 1 < cols ? values[base + c + 1] : values[base + c]
                temp[base + c] = 0.15 * l + 0.70 * m + 0.15 * ri
            }
        }
        var out = Array(repeating: 0.0, count: values.count)
        for r in 0..<rows {
            for c in 0..<cols {
                let u = r > 0 ? temp[(r - 1) * cols + c] : temp[r * cols + c]
                let m = temp[r * cols + c]
                let d = r + 1 < rows ? temp[(r + 1) * cols + c] : temp[r * cols + c]
                out[r * cols + c] = 0.15 * u + 0.70 * m + 0.15 * d
            }
        }
        return out
    }

    private func subvoxelCentroid(_ values: [Double], grid: VoxelGrid, peakIndex: Int) -> Point2D {
        let pr = peakIndex / grid.columns
        let pc = peakIndex % grid.columns
        var sumW = 0.0
        var sx = 0.0
        var sy = 0.0
        for r in max(0, pr - 1)...min(grid.rows - 1, pr + 1) {
            for c in max(0, pc - 1)...min(grid.columns - 1, pc + 1) {
                let idx = r * grid.columns + c
                let w = max(0.0, values[idx])
                let w2 = w * w
                let pt = grid.center(at: idx)
                sumW += w2
                sx += w2 * pt.x
                sy += w2 * pt.y
            }
        }
        return sumW > 1e-9 ? Point2D(x: sx / sumW, y: sy / sumW) : grid.center(at: peakIndex)
    }

    /// Computes Pi = C_x W^T (W C_x W^T + alpha * I_N)^-1 in row-major M x N storage.
    private func computeProjectionMatrix(links: [RFLinkState], grid: VoxelGrid) -> [Double] {
        let n = links.count
        let m = grid.count
        let centers = grid.allCenters

        // 1. Build Fresnel-ellipse weight matrix W (N x M, row-major).
        var wMat = Array(repeating: 0.0, count: n * m)
        let lambdaExcess = config.excessPathLengthMeters

        for i in 0..<n {
            let e = links[i].emitterPosition
            let r = links[i].receiverPosition
            let d = max(0.25, e.distance(to: r))
            let baseWeight = 1.0 / d.squareRoot()
            let rowOffset = i * m
            var hitCount = 0

            for j in 0..<m {
                let v = centers[j]
                let excess = e.distance(to: v) + r.distance(to: v) - d
                if excess <= lambdaExcess {
                    // Smooth cosine taper across the Fresnel ellipse cross-section.
                    let taper = 0.5 * (1.0 + cos(Double.pi * max(0.0, excess) / max(1e-6, lambdaExcess)))
                    wMat[rowOffset + j] = baseWeight * (0.35 + 0.65 * taper)
                    hitCount += 1
                }
            }

            // Guarantee at least the midpoint voxel has weight for very short links.
            if hitCount == 0 {
                let mid = Point2D(x: (e.x + r.x) * 0.5, y: (e.y + r.y) * 0.5)
                var bestJ = 0
                var bestDist = Double.infinity
                for j in 0..<m {
                    let dd = centers[j].squaredDistance(to: mid)
                    if dd < bestDist {
                        bestDist = dd
                        bestJ = j
                    }
                }
                wMat[rowOffset + bestJ] = baseWeight
            }
        }

        // 2. Compute B = C_x * W^T (M x N, row-major) without storing M x M matrix explicitly.
        //    B[j, i] = sum_k exp(-dist(v_j, v_k) / delta_c) * W[i, k]
        let invDelta = 1.0 / max(0.15, config.correlationDistanceMeters)
        var bMat = Array(repeating: 0.0, count: m * n)

        // Pre-collect non-zero indices per link row for huge speedup.
        var nonZeroIndices: [[(Int, Double)]] = Array(repeating: [], count: n)
        for i in 0..<n {
            let rowOffset = i * m
            for k in 0..<m {
                let val = wMat[rowOffset + k]
                if val > 0.0 {
                    nonZeroIndices[i].append((k, val))
                }
            }
        }

        for j in 0..<m {
            let vj = centers[j]
            let bRow = j * n
            for i in 0..<n {
                var sum = 0.0
                for (k, wik) in nonZeroIndices[i] {
                    let dist = vj.distance(to: centers[k])
                    sum += exp(-dist * invDelta) * wik
                }
                bMat[bRow + i] = sum
            }
        }

        // 3. Compute S = W * B + alpha * I_N (N x N symmetric positive-definite).
        var sMat = Array(repeating: 0.0, count: n * n)
        for i in 0..<n {
            for col in 0..<n {
                var sum = 0.0
                for (k, wik) in nonZeroIndices[i] {
                    sum += wik * bMat[k * n + col]
                }
                if i == col {
                    sum += config.regularizationAlpha
                }
                sMat[i * n + col] = sum
            }
        }

        // 4. Cholesky factorize S = L L^T and invert S to get S^-1.
        guard let sInv = invertSymmetricPositiveDefinite(sMat, size: n) else {
            return Array(repeating: 0.0, count: m * n)
        }

        // 5. Compute Pi = B * S^-1 (M x N).
        var pi = Array(repeating: 0.0, count: m * n)
        for j in 0..<m {
            let bRow = j * n
            let piRow = j * n
            for col in 0..<n {
                var sum = 0.0
                for k in 0..<n {
                    sum += bMat[bRow + k] * sInv[k * n + col]
                }
                pi[piRow + col] = sum
            }
        }

        return pi
    }

    /// Computes inverse of an n x n symmetric positive-definite matrix using Cholesky decomposition.
    private func invertSymmetricPositiveDefinite(_ a: [Double], size n: Int) -> [Double]? {
        var l = Array(repeating: 0.0, count: n * n)

        for i in 0..<n {
            for j in 0...i {
                var sum = a[i * n + j]
                for k in 0..<j {
                    sum -= l[i * n + k] * l[j * n + k]
                }
                if i == j {
                    if sum <= 1e-12 { return nil }
                    l[i * n + j] = sum.squareRoot()
                } else {
                    l[i * n + j] = sum / l[j * n + j]
                }
            }
        }

        // Solve S * X = I column by column using forward + back substitution.
        var inv = Array(repeating: 0.0, count: n * n)
        var y = Array(repeating: 0.0, count: n)
        var x = Array(repeating: 0.0, count: n)

        for col in 0..<n {
            // Forward substitution: L * y = e_col
            for i in 0..<n {
                var sum = (i == col) ? 1.0 : 0.0
                for k in 0..<i {
                    sum -= l[i * n + k] * y[k]
                }
                y[i] = sum / l[i * n + i]
            }
            // Back substitution: L^T * x = y
            for i in stride(from: n - 1, through: 0, by: -1) {
                var sum = y[i]
                for k in (i + 1)..<n {
                    sum -= l[k * n + i] * x[k]
                }
                x[i] = sum / l[i * n + i]
            }
            for row in 0..<n {
                inv[row * n + col] = x[row]
            }
        }

        return inv
    }
}
