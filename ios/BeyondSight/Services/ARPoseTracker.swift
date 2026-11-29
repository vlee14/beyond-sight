import Foundation
import ARKit
import BeyondSightPhysics

/// Tracks the iPhone's 6DoF ARKit world trajectory (cm-level VIO) for synthetic-aperture RF localization.
final class ARPoseTracker: NSObject, ObservableObject, ARSessionDelegate {
    private(set) var currentPosition3D: Point3D = .zero
    private(set) var currentFloorPoint: Point2D = .zero
    private(set) var headingRadians: Double = 0.0
    @Published private(set) var trackingQuality: String = "Idle"
    @Published private(set) var trajectory: [Point2D] = []

    var onPoseUpdate: ((Point2D, Double) -> Void)?
    private var lastPublishedTime: TimeInterval = 0

    func resetTrajectory() {
        DispatchQueue.main.async {
            self.trajectory.removeAll()
        }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let now = frame.timestamp
        guard now - lastPublishedTime >= 0.05 else { return } // 20 Hz UI & sample sync
        lastPublishedTime = now

        let t = frame.camera.transform
        let pos3D = Point3D(
            x: Double(t.columns.3.x),
            y: Double(t.columns.3.y),
            z: Double(t.columns.3.z)
        )
        let floorPt = pos3D.floorPoint

        // Forward vector (-Z in camera space) projected to XZ floor plane.
        let fx = -Double(t.columns.2.x)
        let fz = -Double(t.columns.2.z)
        let heading = atan2(fz, fx)

        let quality: String
        switch frame.camera.trackingState {
        case .normal:
            quality = "ARKit 6DoF Locked"
        case .limited(let reason):
            switch reason {
            case .initializing: quality = "Initializing VIO…"
            case .excessiveMotion: quality = "Slow Down"
            case .insufficientFeatures: quality = "Low Texture"
            case .relocalizing: quality = "Relocalizing…"
            @unknown default: quality = "Limited"
            }
        case .notAvailable:
            quality = "Not Available"
        }

        DispatchQueue.main.async {
            self.currentPosition3D = pos3D
            self.currentFloorPoint = floorPt
            self.headingRadians = heading
            if self.trackingQuality != quality {
                self.trackingQuality = quality
            }

            if let last = self.trajectory.last {
                if last.distance(to: floorPt) >= 0.12 {
                    self.trajectory.append(floorPt)
                    if self.trajectory.count > 400 {
                        self.trajectory.removeFirst(self.trajectory.count - 400)
                    }
                }
            } else {
                self.trajectory.append(floorPt)
            }

            self.onPoseUpdate?(floorPt, heading)
        }
    }
}
