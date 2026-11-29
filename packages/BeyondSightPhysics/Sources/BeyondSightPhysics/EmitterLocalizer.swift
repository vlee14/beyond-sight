import Foundation

/// Output of synthetic-aperture RF emitter localization from a walked trajectory.
public struct LocalizationResult: Codable, Hashable, Sendable {
    public var position: Point2D
    public var txPowerAt1m: Double
    public var pathLossExponent: Double
    public var residualRMSE: Double
    public var uncertaintyMeters: Double
    public var spatialBaselineMeters: Double
    public var isLikelyStationary: Bool

    public init(
        position: Point2D,
        txPowerAt1m: Double,
        pathLossExponent: Double,
        residualRMSE: Double,
        uncertaintyMeters: Double,
        spatialBaselineMeters: Double,
        isLikelyStationary: Bool
    ) {
        self.position = position
        self.txPowerAt1m = txPowerAt1m
        self.pathLossExponent = pathLossExponent
        self.residualRMSE = residualRMSE
        self.uncertaintyMeters = uncertaintyMeters
        self.spatialBaselineMeters = spatialBaselineMeters
        self.isLikelyStationary = isLikelyStationary
    }
}

/// Synthetic-aperture emitter localizer using damped Gauss-Newton (Levenberg-Marquardt)
/// over log-distance path loss + RoomPlan wall attenuation priors.
public final class EmitterLocalizer: Sendable {
    public let minSamplesRequired: Int
    public let minBaselineMeters: Double

    public init(minSamplesRequired: Int = 6, minBaselineMeters: Double = 0.8) {
        self.minSamplesRequired = minSamplesRequired
        self.minBaselineMeters = minBaselineMeters
    }

    /// Estimates an emitter's 2D floorplan location from a collection of trajectory-stamped RSSI samples.
    public func localize(
        samples: [RFSample],
        floorPlan: FloorPlan? = nil,
        defaultTxPower: Double = -59.0,
        fixedPathLossExponent: Double = 2.4
    ) -> LocalizationResult? {
        guard samples.count >= minSamplesRequired else { return nil }

        // Compute spatial spread (aperture baseline) of receiver positions.
        var minX = Double.infinity, maxX = -Double.infinity
        var minY = Double.infinity, maxY = -Double.infinity
        for s in samples {
            minX = min(minX, s.receiverPosition.x)
            maxX = max(maxX, s.receiverPosition.x)
            minY = min(minY, s.receiverPosition.y)
            maxY = max(maxY, s.receiverPosition.y)
        }
        let baseline = ((maxX - minX) * (maxX - minX) + (maxY - minY) * (maxY - minY)).squareRoot()
        guard baseline >= minBaselineMeters else { return nil }

        // Weighted initial guess biased toward strongest RSSI readings.
        let maxRSSI = samples.map(\.rssi).max() ?? -60.0
        var sumW = 0.0
        var initX = 0.0
        var initY = 0.0
        for s in samples {
            let w = exp((s.rssi - maxRSSI) / 6.0)
            sumW += w
            initX += w * s.receiverPosition.x
            initY += w * s.receiverPosition.y
        }
        var x = sumW > 1e-9 ? initX / sumW : (minX + maxX) * 0.5
        var y = sumW > 1e-9 ? initY / sumW : (minY + maxY) * 0.5

        // Use advertised TX power hint if available, otherwise optimize P0 jointly.
        let txHint = samples.compactMap(\.txPowerHint).first
        var p0 = txHint ?? max(defaultTxPower, maxRSSI + 3.0)
        let n = max(1.6, min(4.0, fixedPathLossExponent))
        let ln10 = log(10.0)

        // Multi-start around strongest observation + weighted centroid to avoid local minima.
        let strongest = samples.max(by: { $0.rssi < $1.rssi })!.receiverPosition
        let clampBounds: FloorBounds = {
            if let fp = floorPlan, !fp.walls.isEmpty {
                return fp.bounds(padding: 2.5)
            }
            return FloorBounds(minX: minX - 6.0, maxX: maxX + 6.0, minY: minY - 6.0, maxY: maxY + 6.0)
        }()
        let seeds: [Point2D] = [
            Point2D(x: x, y: y),
            strongest,
            Point2D(x: strongest.x + 0.7, y: strongest.y),
            Point2D(x: strongest.x - 0.7, y: strongest.y),
            Point2D(x: strongest.x, y: strongest.y + 0.7),
            Point2D(x: strongest.x, y: strongest.y - 0.7)
        ]

        let priorW = txHint != nil ? 0.5 : 0.06
        let priorTarget = txHint ?? defaultTxPower
        var bestState = (x: x, y: y, p0: p0, cost: Double.infinity)

        for seed in seeds {
            var cx = max(clampBounds.minX, min(clampBounds.maxX, seed.x))
            var cy = max(clampBounds.minY, min(clampBounds.maxY, seed.y))
            var cp0 = p0
            var lambda = 0.1
            var currentCost = evaluateCost(
                x: cx, y: cy, p0: cp0, n: n,
                priorW: priorW, priorTarget: priorTarget,
                samples: samples, floorPlan: floorPlan
            )

            for _ in 0..<30 {
                // Solve 3x3 normal equations (J^T J + lambda * diag) * delta = J^T r
                var h00 = 0.0, h01 = 0.0, h02 = 0.0
                var h11 = 0.0, h12 = 0.0, h22 = 0.0
                var g0 = 0.0, g1 = 0.0, g2 = 0.0

                let candidatePt = Point2D(x: cx, y: cy)
                for s in samples {
                    let dx = cx - s.receiverPosition.x
                    let dy = cy - s.receiverPosition.y
                    let distSq = dx * dx + dy * dy + 0.04 // smooth floor at 20 cm
                    let dist = distSq.squareRoot()
                    let wallLoss = floorPlan?.estimatedWallAttenuationDB(from: s.receiverPosition, to: candidatePt) ?? 0.0
                    let predicted = cp0 - 10.0 * n * log10(dist) - wallLoss
                    let residual = s.rssi - predicted

                    // Weight stronger samples slightly higher (less multipath noise floor).
                    let w = 1.0 / (1.0 + max(0.0, (-55.0 - s.rssi) / 25.0))

                    // Partial derivatives of predicted RSSI w.r.t. (x, y, p0)
                    let coeff = -(10.0 * n) / (ln10 * distSq)
                    let jx = coeff * dx
                    let jy = coeff * dy
                    let jp = 1.0

                    h00 += w * jx * jx
                    h01 += w * jx * jy
                    h02 += w * jx * jp
                    h11 += w * jy * jy
                    h12 += w * jy * jp
                    h22 += w * jp * jp

                    g0 += w * jx * residual
                    g1 += w * jy * residual
                    g2 += w * jp * residual
                }

                // Weak prior on P0 around typical BLE TX power (-59 dBm) to prevent distance/power ambiguity.
                h22 += priorW
                g2 += priorW * (priorTarget - cp0)

                let a00 = h00 + lambda * max(1.0, h00)
                let a11 = h11 + lambda * max(1.0, h11)
                let a22 = h22 + lambda * max(1.0, h22)

                guard let step = solve3x3(
                    a00: a00, a01: h01, a02: h02,
                    a11: a11, a12: h12, a22: a22,
                    b0: g0, b1: g1, b2: g2
                ) else {
                    lambda *= 10.0
                    continue
                }

                let nx = max(clampBounds.minX, min(clampBounds.maxX, cx + max(-1.5, min(1.5, step.0))))
                let ny = max(clampBounds.minY, min(clampBounds.maxY, cy + max(-1.5, min(1.5, step.1))))
                let np0 = max(-78.0, min(-38.0, cp0 + max(-4.0, min(4.0, step.2))))

                let newCost = evaluateCost(
                    x: nx, y: ny, p0: np0, n: n,
                    priorW: priorW, priorTarget: priorTarget,
                    samples: samples, floorPlan: floorPlan
                )
                if newCost < currentCost {
                    let improvement = currentCost - newCost
                    cx = nx
                    cy = ny
                    cp0 = np0
                    currentCost = newCost
                    lambda = max(1e-4, lambda * 0.4)
                    if improvement < 1e-5 { break }
                } else {
                    lambda = min(1e4, lambda * 4.0)
                }
            }

            if currentCost < bestState.cost {
                bestState = (cx, cy, cp0, currentCost)
            }
        }

        x = bestState.x
        y = bestState.y
        p0 = bestState.p0

        // Compute unweighted RMSE in dB.
        let estPt = Point2D(x: x, y: y)
        var sqErr = 0.0
        for s in samples {
            let d = max(0.2, estPt.distance(to: s.receiverPosition))
            let wallLoss = floorPlan?.estimatedWallAttenuationDB(from: s.receiverPosition, to: estPt) ?? 0.0
            let pred = p0 - 10.0 * n * log10(d) - wallLoss
            let err = s.rssi - pred
            sqErr += err * err
        }
        let rmse = (sqErr / Double(samples.count)).squareRoot()

        // Uncertainty shrinks with baseline and sample count, grows with fit residual.
        let uncertainty = max(0.25, min(4.0, (rmse / 3.5) * (2.2 / max(0.8, baseline)) * (8.0 / Double(samples.count)).squareRoot()))
        let stationary = rmse < 6.5 && uncertainty < 2.2

        return LocalizationResult(
            position: estPt,
            txPowerAt1m: p0,
            pathLossExponent: n,
            residualRMSE: rmse,
            uncertaintyMeters: uncertainty,
            spatialBaselineMeters: baseline,
            isLikelyStationary: stationary
        )
    }

    private func evaluateCost(
        x: Double,
        y: Double,
        p0: Double,
        n: Double,
        priorW: Double,
        priorTarget: Double,
        samples: [RFSample],
        floorPlan: FloorPlan?
    ) -> Double {
        let pt = Point2D(x: x, y: y)
        let dp = p0 - priorTarget
        var cost = priorW * dp * dp
        for s in samples {
            let dx = x - s.receiverPosition.x
            let dy = y - s.receiverPosition.y
            let d = (dx * dx + dy * dy + 0.04).squareRoot()
            let wallLoss = floorPlan?.estimatedWallAttenuationDB(from: s.receiverPosition, to: pt) ?? 0.0
            let pred = p0 - 10.0 * n * log10(d) - wallLoss
            let r = s.rssi - pred
            let w = 1.0 / (1.0 + max(0.0, (-55.0 - s.rssi) / 25.0))
            cost += w * r * r
        }
        return cost
    }

    /// Solves a symmetric 3x3 linear system via Cramer's rule with determinant guard.
    private func solve3x3(
        a00: Double, a01: Double, a02: Double,
        a11: Double, a12: Double, a22: Double,
        b0: Double, b1: Double, b2: Double
    ) -> (Double, Double, Double)? {
        let det =
            a00 * (a11 * a22 - a12 * a12) -
            a01 * (a01 * a22 - a12 * a02) +
            a02 * (a01 * a12 - a11 * a02)
        guard abs(det) > 1e-12 else { return nil }

        let dx =
            b0 * (a11 * a22 - a12 * a12) -
            a01 * (b1 * a22 - a12 * b2) +
            a02 * (b1 * a12 - a11 * b2)
        let dy =
            a00 * (b1 * a22 - a12 * b2) -
            b0 * (a01 * a22 - a12 * a02) +
            a02 * (a01 * b2 - b1 * a02)
        let dz =
            a00 * (a11 * b2 - b1 * a12) -
            a01 * (a01 * b2 - b1 * a02) +
            b0 * (a01 * a12 - a11 * a02)

        return (dx / det, dy / det, dz / det)
    }
}
