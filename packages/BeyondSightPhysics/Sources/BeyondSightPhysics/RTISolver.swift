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
            detectionThreshold: Double = 0.35
        ) {
            self.excessPathLengthMeters = excessPathLengthMeters
            self.correlationDistanceMeters = correlationDistanceMeters
            self.regularizationAlpha = regularizationAlpha
            self.detectionThreshold = detectionThreshold
        }
    }

    public var config: Configuration

    // Cached geometry projection matrix Pi (M x N, row-major) so steady-state updates are O(M * N).
    private var cachedGrid: VoxelGrid?
    private var cachedSignature: [String] = []
    private var cachedReceiver: Point2D?
    private var cachedPi: [Double] = []
    private var cachedLinkCount: Int = 0

    public init(config: Configuration = Configuration()) {
        self.config = config
    }

    public func invalidateCache() {
        cachedGrid = nil
        cachedSignature = []
        cachedReceiver = nil
        cachedPi = []
        cachedLinkCount = 0
    }

    /// Reconstructs a 2D RF attenuation/motion heatmap from the active RF links.
    public func solve(
        links: [RFLinkState],
        grid: VoxelGrid,
        mode: RTIMode = .fused,
        timestamp: TimeInterval
    ) -> RTIFrame {
        let m = grid.count
        let n = links.count
        guard n > 0, m > 0 else {
            return RTIFrame(
                timestamp: timestamp,
                grid: grid,
                values: Array(repeating: 0.0, count: m),
                maxIntensity: 0.0,
                peakPosition: nil,
                throughWallDetected: false,
                activeLinkCount: 0,
                mode: mode
            )
        }

        let receiverPos = links[0].receiverPosition
        let sig = links.map { "\($0.emitterID)@\((Int(($0.emitterPosition.x * 20).rounded()))),\((Int(($0.emitterPosition.y * 20).rounded())))" }
        let receiverMoved = cachedReceiver.map { $0.distance(to: receiverPos) > 0.12 } ?? true

        if cachedGrid != grid || cachedSignature != sig || receiverMoved || cachedLinkCount != n {
            cachedPi = computeProjectionMatrix(links: links, grid: grid)
            cachedGrid = grid
            cachedSignature = sig
            cachedReceiver = receiverPos
            cachedLinkCount = n
        }

        // Build link measurement vector y in R^N depending on imaging mode.
        var y = Array(repeating: 0.0, count: n)
        for i in 0..<n {
            let link = links[i]
            switch mode {
            case .attenuation:
                y[i] = max(0.0, link.attenuationDB)
            case .variance:
                y[i] = max(0.0, link.rollingVariance.squareRoot())
            case .fused:
                y[i] = 0.55 * max(0.0, link.attenuationDB) + 0.45 * max(0.0, link.rollingVariance.squareRoot() * 1.4)
            }
        }

        // Matrix-vector product: x = Pi * y
        var x = Array(repeating: 0.0, count: m)
        var maxVal = 0.0
        var maxIdx = -1

        for row in 0..<m {
            var acc = 0.0
            let rowOffset = row * n
            for col in 0..<n {
                acc += cachedPi[rowOffset + col] * y[col]
            }
            let clamped = max(0.0, acc)
            x[row] = clamped
            if clamped > maxVal {
                maxVal = clamped
                maxIdx = row
            }
        }

        let peakPos = (maxIdx >= 0 && maxVal >= config.detectionThreshold) ? grid.center(at: maxIdx) : nil
        let throughWall = links.contains { link in
            link.isThroughWall && link.motionZScore >= 2.5 && (link.attenuationDB >= 3.0 || link.rollingVariance >= 6.0)
        }

        return RTIFrame(
            timestamp: timestamp,
            grid: grid,
            values: x,
            maxIntensity: maxVal,
            peakPosition: peakPos,
            throughWallDetected: throughWall,
            activeLinkCount: n,
            mode: mode
        )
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
