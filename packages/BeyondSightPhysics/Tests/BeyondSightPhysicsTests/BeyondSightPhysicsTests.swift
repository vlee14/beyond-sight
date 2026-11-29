import XCTest
@testable import BeyondSightPhysics

final class BeyondSightPhysicsTests: XCTestCase {

    func testWallCrossingsAndDoorwayExclusion() {
        let plan = FloorPlan.demoTwoRoomApartment()
        // Crossing solid drywall partition at x=4, y=2.0
        let solidHits = plan.wallCrossings(from: Point2D(x: 1.5, y: 2.0), to: Point2D(x: 6.5, y: 2.0))
        XCTAssertEqual(solidHits.count, 1)
        XCTAssertEqual(plan.estimatedWallAttenuationDB(from: Point2D(x: 1.5, y: 2.0), to: Point2D(x: 6.5, y: 2.0)), 3.0, accuracy: 0.01)

        // Passing through the doorway at x=4, y=4.1
        let doorHits = plan.wallCrossings(from: Point2D(x: 1.5, y: 4.1), to: Point2D(x: 6.5, y: 4.1))
        XCTAssertEqual(doorHits.count, 0)

        // Same room (no crossings)
        let sameRoom = plan.wallCrossings(from: Point2D(x: 1.0, y: 1.0), to: Point2D(x: 3.0, y: 3.5))
        XCTAssertEqual(sameRoom.count, 0)
    }

    func testSyntheticApertureLocalizationAccuracy() {
        let plan = FloorPlan.demoTwoRoomApartment()
        let sim = RFPhysicsSimulator(floorPlan: plan, noiseStdDB: 1.5, seed: 101)
        let targetEmitter = sim.emitters[1] // Floor Lamp Bulb at (0.6, 0.6)
        guard let truePos = targetEmitter.position else {
            XCTFail("Missing emitter position")
            return
        }

        // Simulate walking a loop around Room A (x in 0.8..3.4, y in 0.8..4.2)
        var samples: [RFSample] = []
        for i in 0..<28 {
            let angle = Double(i) * (2.0 * Double.pi / 28.0)
            let rx = Point2D(x: 2.1 + 1.2 * cos(angle), y: 2.3 + 1.4 * sin(angle))
            let rssi = sim.simulateRSSI(emitter: targetEmitter, emitterPos: truePos, receiverPos: rx)
            samples.append(RFSample(emitterID: targetEmitter.id, timestamp: Double(i) * 0.25, rssi: rssi, receiverPosition: rx, txPowerHint: targetEmitter.txPowerAt1m))
        }

        let localizer = EmitterLocalizer()
        guard let result = localizer.localize(samples: samples, floorPlan: plan) else {
            XCTFail("Localization failed to converge")
            return
        }

        let errorMeters = result.position.distance(to: truePos)
        XCTAssertLessThan(errorMeters, 0.75, "Expected localization error < 0.75m, got \(errorMeters)m")
        XCTAssertTrue(result.isLikelyStationary)
    }

    func testThroughWallRTIDetectionAndLocalization() {
        let plan = FloorPlan.demoTwoRoomApartment()
        let sim = RFPhysicsSimulator(floorPlan: plan, receiverPosition: Point2D(x: 1.3, y: 2.5), noiseStdDB: 0.9, seed: 77)
        let processor = RFLinkProcessor(varianceWindowSeconds: 3.0)
        let solver = RTISolver()
        let grid = VoxelGrid(bounds: plan.bounds(padding: 0.2), cellSize: 0.4)

        // 1. Warm up empty-room baseline for 20 ticks (no human present).
        sim.humanPosition = nil
        var t = 0.0
        for _ in 0..<25 {
            t += 0.2
            for s in sim.sampleAll(at: t) {
                processor.ingest(emitterID: s.emitterID, rssi: s.rssi, timestamp: t, phoneIsStationary: true)
            }
        }
        processor.lockBaselines()

        let quietLinks = processor.evaluateLinks(anchors: sim.emitters, receiverPosition: sim.receiverPosition, floorPlan: plan, now: t)
        let quietFrame = solver.solve(links: quietLinks, grid: grid, mode: .fused, timestamp: t)
        XCTAssertFalse(quietFrame.throughWallDetected, "Quiet room should not trigger through-wall detection")

        // 2. Place a moving human BEHIND the drywall at (5.6, 2.5) directly on the Fresnel path to Office Speaker (7.5, 2.5).
        sim.humanPosition = Point2D(x: 5.6, y: 2.5)
        sim.humanMotionSpeed = 0.9
        for _ in 0..<15 {
            t += 0.2
            for s in sim.sampleAll(at: t) {
                processor.ingest(emitterID: s.emitterID, rssi: s.rssi, timestamp: t, phoneIsStationary: true)
            }
        }

        let activeLinks = processor.evaluateLinks(anchors: sim.emitters, receiverPosition: sim.receiverPosition, floorPlan: plan, now: t)
        _ = solver.solve(links: activeLinks, grid: grid, mode: .fused, timestamp: t - 0.45)
        _ = solver.solve(links: activeLinks, grid: grid, mode: .fused, timestamp: t - 0.30)
        _ = solver.solve(links: activeLinks, grid: grid, mode: .fused, timestamp: t - 0.15)
        let activeFrame = solver.solve(links: activeLinks, grid: grid, mode: .fused, timestamp: t)

        XCTAssertTrue(activeFrame.throughWallDetected, "Human behind drywall should trigger through-wall Fresnel motion")
        XCTAssertGreaterThan(activeFrame.maxIntensity, quietFrame.maxIntensity * 1.5 + 0.25)
        XCTAssertNotNil(activeFrame.peakPosition)

        if let peak = activeFrame.peakPosition {
            // Peak should fall along the disrupted Fresnel corridor near y ~= 2.5.
            XCTAssertLessThan(abs(peak.y - 2.5), 1.5, "Expected peak near y=2.5, got \(peak)")
        }
    }

    func testPathLossAndWallAttenuationFit() {
        let plan = FloorPlan.demoTwoRoomApartment()
        let emitterPos = Point2D(x: 1.0, y: 2.5)
        var samples: [RFSample] = []

        // Synthetic noiseless-ish samples across both rooms (0 walls and 1 wall)
        let testPoints: [Point2D] = [
            Point2D(x: 2.0, y: 2.5),
            Point2D(x: 3.0, y: 2.5),
            Point2D(x: 3.5, y: 1.5),
            Point2D(x: 2.2, y: 1.0),
            Point2D(x: 5.0, y: 2.5),
            Point2D(x: 6.2, y: 2.5),
            Point2D(x: 7.0, y: 1.8),
            Point2D(x: 5.5, y: 1.2)
        ]

        let trueP0 = -58.0
        let trueN = 2.5
        let trueWallLoss = 3.2
        for (idx, pt) in testPoints.enumerated() {
            let d = pt.distance(to: emitterPos)
            let walls = plan.wallCrossings(from: pt, to: emitterPos).count
            let rssi = trueP0 - 10.0 * trueN * log10(d) - trueWallLoss * Double(walls)
            samples.append(RFSample(emitterID: "e1", timestamp: Double(idx), rssi: rssi, receiverPosition: pt))
        }

        guard let fit = PathLossAnalyzer.fit(samples: samples, emitterPosition: emitterPos, floorPlan: plan) else {
            XCTFail("PathLossAnalyzer failed to fit")
            return
        }

        XCTAssertEqual(fit.p0At1m, trueP0, accuracy: 0.25)
        XCTAssertEqual(fit.pathLossExponent, trueN, accuracy: 0.15)
        XCTAssertEqual(fit.wallAttenuationDB, trueWallLoss, accuracy: 0.35)
        XCTAssertLessThan(fit.rmseDB, 0.2)
    }

    func testBaselinePersistenceAndEmitterRelocationUpdate() {
        let processor = RFLinkProcessor()
        processor.ingest(emitterID: "tablet-1", rssi: -68.0, timestamp: 1.0, phoneIsStationary: true)
        processor.lockBaselines()
        let saved = processor.exportBaselines()
        XCTAssertEqual(saved.count, 1)

        let restoredProcessor = RFLinkProcessor()
        restoredProcessor.restoreBaselines(saved)
        let reExported = restoredProcessor.exportBaselines()
        XCTAssertEqual(reExported.first?.baselineMean ?? 0, -68.0, accuracy: 0.01)
        XCTAssertEqual(reExported.first?.isLocked, true)

        // Test detecting a tablet moving much closer (+10 dB sustained shift for 10 seconds)
        let tracker = EmitterArrangementTracker(relocationThresholdDB: 6.0, relocationHoldSeconds: 6.0)
        let emitter = RFEmitter(
            id: "tablet-1",
            name: "iPad",
            kind: .appleDevice,
            position: Point2D(x: 4.0, y: 0.0),
            pathLossExponent: 2.4
        )
        tracker.seedBaseline(emitterID: emitter.id, mean: -72.0)

        var lastUpdate: ArrangementUpdate?
        for step in 0..<20 {
            let t = Double(step) * 0.5
            if let upd = tracker.observe(
                emitter: emitter,
                rssi: -60.0 + (step % 2 == 0 ? 0.3 : -0.3),
                receiverPosition: .zero,
                timestamp: t,
                phoneIsStationary: true
            ) {
                lastUpdate = upd
            }
        }

        XCTAssertEqual(lastUpdate?.mobility, .relocated)
        XCTAssertNotNil(lastUpdate?.updatedPosition)
        if let newPos = lastUpdate?.updatedPosition {
            XCTAssertLessThan(newPos.distance(to: .zero), 2.5, "Closer +12 dB shift should pull emitter inward")
        }
    }
}
