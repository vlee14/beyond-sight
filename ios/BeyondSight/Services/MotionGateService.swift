import Foundation
import CoreMotion

/// Monitors iPhone IMU acceleration and rotation to gate stationary Radio Tomographic Imaging.
final class MotionGateService: ObservableObject {
    @Published private(set) var isStationary: Bool = true
    @Published private(set) var motionMagnitude: Double = 0.0
    @Published private(set) var yawRadians: Double = 0.0

    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private var recentMagnitudes: [Double] = []

    init() {
        queue.name = "com.beyondsight.imu"
        queue.maxConcurrentOperationCount = 1
    }

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 0.05 // 20 Hz
        manager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let a = motion.userAcceleration
            let r = motion.rotationRate
            let accelMag = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
            let gyroMag = (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()
            let combined = accelMag + 0.18 * gyroMag

            self.recentMagnitudes.append(combined)
            if self.recentMagnitudes.count > 16 {
                self.recentMagnitudes.removeFirst(self.recentMagnitudes.count - 16)
            }
            let avgMag = self.recentMagnitudes.reduce(0, +) / Double(self.recentMagnitudes.count)
            let stationary = avgMag < 0.075
            let yaw = motion.attitude.yaw

            DispatchQueue.main.async {
                self.motionMagnitude = avgMag
                self.isStationary = stationary
                self.yawRadians = yaw
            }
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
    }
}
