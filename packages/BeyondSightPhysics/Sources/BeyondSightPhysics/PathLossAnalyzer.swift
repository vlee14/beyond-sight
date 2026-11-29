import Foundation

/// Result of fitting the log-distance + wall-attenuation model to walk-around RF readings.
public struct PathLossFit: Codable, Hashable, Sendable {
    /// Fitted reference RSSI at 1 meter (dBm).
    public var p0At1m: Double
    /// Fitted path-loss exponent n (2.0 = free space, 2.2-3.2 = indoor).
    public var pathLossExponent: Double
    /// Fitted empirical attenuation per wall crossing (dB).
    public var wallAttenuationDB: Double
    /// Root-mean-square error of the fit (dB).
    public var rmseDB: Double
    /// Number of samples used in the regression.
    public var sampleCount: Int

    public init(
        p0At1m: Double,
        pathLossExponent: Double,
        wallAttenuationDB: Double,
        rmseDB: Double,
        sampleCount: Int
    ) {
        self.p0At1m = p0At1m
        self.pathLossExponent = pathLossExponent
        self.wallAttenuationDB = wallAttenuationDB
        self.rmseDB = rmseDB
        self.sampleCount = sampleCount
    }

    public func predictedRSSI(distanceMeters: Double, wallCrossings: Int) -> Double {
        let d = max(0.25, distanceMeters)
        return p0At1m - 10.0 * pathLossExponent * log10(d) - wallAttenuationDB * Double(wallCrossings)
    }
}

/// Fits empirical indoor RF propagation curves P(d) = P0 - 10*n*log10(d) - L_w * N_walls
/// via ordinary least squares so users can directly measure indoor path loss and drywall attenuation.
public enum PathLossAnalyzer {
    public static func fit(
        samples: [RFSample],
        emitterPosition: Point2D,
        floorPlan: FloorPlan
    ) -> PathLossFit? {
        guard samples.count >= 4 else { return nil }

        // Design matrix columns: [1, -10*log10(d), -N_walls]
        var hasWallVariation = false
        var firstWalls: Int?
        var rows: [(x1: Double, x2: Double, y: Double)] = []
        rows.reserveCapacity(samples.count)

        for s in samples {
            let d = max(0.25, s.receiverPosition.distance(to: emitterPosition))
            let walls = floorPlan.wallCrossings(from: s.receiverPosition, to: emitterPosition).count
            if let fw = firstWalls {
                if fw != walls { hasWallVariation = true }
            } else {
                firstWalls = walls
            }
            rows.append((-10.0 * log10(d), -Double(walls), s.rssi))
        }

        let p0: Double
        let n: Double
        let lw: Double

        if hasWallVariation && samples.count >= 6 {
            // 3-parameter OLS
            var s00 = Double(rows.count), s01 = 0.0, s02 = 0.0
            var s11 = 0.0, s12 = 0.0, s22 = 0.0
            var b0 = 0.0, b1 = 0.0, b2 = 0.0

            for r in rows {
                s01 += r.x1; s02 += r.x2
                s11 += r.x1 * r.x1; s12 += r.x1 * r.x2; s22 += r.x2 * r.x2
                b0 += r.y; b1 += r.x1 * r.y; b2 += r.x2 * r.y
            }

            // Ridge guard against collinearity
            s11 += 1e-4
            s22 += 1e-4

            let det =
                s00 * (s11 * s22 - s12 * s12) -
                s01 * (s01 * s22 - s12 * s02) +
                s02 * (s01 * s12 - s11 * s02)

            if abs(det) > 1e-9 {
                let d1 = s00 * (b1 * s22 - s12 * b2) - b0 * (s01 * s22 - s12 * s02) + s02 * (s01 * b2 - b1 * s02)
                let d2 = s00 * (s11 * b2 - b1 * s12) - s01 * (s01 * b2 - b1 * s02) + b0 * (s01 * s12 - s11 * s02)
                n = max(1.2, min(4.5, d1 / det))
                lw = max(0.0, min(20.0, d2 / det))
                // Recompute p0 consistently against the clamped slopes
                let invCount = 1.0 / Double(rows.count)
                p0 = (b0 - n * s01 - lw * s02) * invCount
            } else {
                (p0, n) = fit2Param(rows: rows)
                lw = 3.0
            }
        } else {
            (p0, n) = fit2Param(rows: rows)
            lw = 3.0
        }

        var sqErr = 0.0
        for r in rows {
            let pred = p0 + n * r.x1 + lw * r.x2
            let e = r.y - pred
            sqErr += e * e
        }
        let rmse = (sqErr / Double(rows.count)).squareRoot()

        return PathLossFit(
            p0At1m: p0,
            pathLossExponent: n,
            wallAttenuationDB: lw,
            rmseDB: rmse,
            sampleCount: rows.count
        )
    }

    private static func fit2Param(rows: [(x1: Double, x2: Double, y: Double)]) -> (Double, Double) {
        let count = Double(rows.count)
        let meanX = rows.reduce(0.0) { $0 + $1.x1 } / count
        let meanY = rows.reduce(0.0) { $0 + $1.y } / count
        var num = 0.0
        var den = 0.0
        for r in rows {
            let dx = r.x1 - meanX
            num += dx * (r.y - meanY)
            den += dx * dx
        }
        let slope = den > 1e-6 ? max(1.2, min(4.5, num / den)) : 2.4
        let intercept = meanY - slope * meanX
        return (intercept, slope)
    }
}
