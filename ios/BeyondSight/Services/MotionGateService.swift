import Foundation
import CoreMotion

/// Schmitt-trigger IMU stationarity gate.
/// Drops out of stationary mode immediately upon any phone pickup/walk, and requires
/// 2.5 continuous seconds of desk/table stillness before re-arming stationary RF sensing.
final class MotionGateService: ObservableObject {
    @Published private(set) var isStationary: Bool = false
    @Published private(set) var stillProgress: Double = 0.0
    private(set) var motionMagnitude: Double = 0.0
    private(set) var yawRadians: Double = 0.0

    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private var quietElapsed: TimeInterval = 0.0
    private var lastSampleTs: TimeInterval?
    private var lastPublishedStationary: Bool = false
    private var lastPublishedProgress: Double = -1.0
    private let requiredQuietSeconds: TimeInterval = 2.5

    init() {
        queue.name = "com.beyondsight.imu"
        queue.maxConcurrentOperationCount = 1
    }

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        quietElapsed = 0.0
        lastSampleTs = nil
        manager.deviceMotionUpdateInterval = 0.05 // 20 Hz
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let now = motion.timestamp
            let dt = self.lastSampleTs.map { max(0.0, min(0.5, now - $0)) } ?? 0.05
            self.lastSampleTs = now

            let a = motion.userAcceleration
            let r = motion.rotationRate
            let accelMag = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
            let gyroMag = (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()
            let combined = accelMag + 0.15 * gyroMag

            // Instant release on any walking / hand movement
            let movedNow = accelMag > 0.055 || gyroMag > 0.22
            let strictlyQuiet = accelMag < 0.032 && gyroMag < 0.08

            if movedNow {
                self.quietElapsed = 0.0
            } else if strictlyQuiet {
                self.quietElapsed = min(self.requiredQuietSeconds, self.quietElapsed + dt)
            }
            // Deadband hysteresis: hold quietElapsed constant without advancing or resetting.

            let progress = min(1.0, self.quietElapsed / self.requiredQuietSeconds)
            let stationary = self.quietElapsed >= self.requiredQuietSeconds
            let quantizedProgress = (progress * 20.0).rounded() / 20.0
            let yaw = motion.attitude.yaw

            self.motionMagnitude = combined
            self.yawRadians = yaw

            if stationary != self.lastPublishedStationary || abs(quantizedProgress - self.lastPublishedProgress) >= 0.049 {
                self.lastPublishedStationary = stationary
                self.lastPublishedProgress = quantizedProgress
                DispatchQueue.main.async {
                    self.isStationary = stationary
                    self.stillProgress = quantizedProgress
                }
            }
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
        lastSampleTs = nil
    }
}
