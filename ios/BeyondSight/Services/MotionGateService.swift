import Foundation
import CoreMotion

/// Schmitt-trigger IMU stationarity gate.
/// Drops out of stationary mode immediately upon any phone pickup/walk, and requires
/// 2.5 continuous seconds of desk/table stillness before re-arming stationary RF sensing.
final class MotionGateService: ObservableObject {
    @Published private(set) var isStationary: Bool = false
    @Published private(set) var stillProgress: Double = 0.0
    @Published private(set) var motionMagnitude: Double = 0.0
    @Published private(set) var yawRadians: Double = 0.0

    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private var quietSince: TimeInterval?
    private let requiredQuietSeconds: TimeInterval = 2.5

    init() {
        queue.name = "com.beyondsight.imu"
        queue.maxConcurrentOperationCount = 1
    }

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 0.05 // 20 Hz
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let now = Date().timeIntervalSinceReferenceDate
            let a = motion.userAcceleration
            let r = motion.rotationRate
            let accelMag = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
            let gyroMag = (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()
            let combined = accelMag + 0.15 * gyroMag

            // Instant release on any walking / hand movement
            let movedNow = accelMag > 0.055 || gyroMag > 0.22
            let strictlyQuiet = accelMag < 0.032 && gyroMag < 0.08

            let stationary: Bool
            let progress: Double

            if movedNow {
                self.quietSince = nil
                stationary = false
                progress = 0.0
            } else if strictlyQuiet {
                if self.quietSince == nil {
                    self.quietSince = now
                }
                let elapsed = now - (self.quietSince ?? now)
                progress = min(1.0, elapsed / self.requiredQuietSeconds)
                stationary = elapsed >= self.requiredQuietSeconds
            } else {
                // Deadband hysteresis: keep current state without advancing quiet timer
                let elapsed = self.quietSince.map { now - $0 } ?? 0.0
                stationary = elapsed >= self.requiredQuietSeconds
                progress = min(1.0, elapsed / self.requiredQuietSeconds)
            }

            let yaw = motion.attitude.yaw
            DispatchQueue.main.async {
                self.motionMagnitude = combined
                self.isStationary = stationary
                self.stillProgress = progress
                self.yawRadians = yaw
            }
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
    }
}
