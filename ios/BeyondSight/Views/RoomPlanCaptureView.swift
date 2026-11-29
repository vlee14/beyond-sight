import SwiftUI
import RoomPlan
import ARKit
import simd
import BeyondSightPhysics

/// SwiftUI wrapper around Apple's LiDAR `RoomCaptureView` (iOS 17+ Pro iPhones/iPads).
/// Streams live 6DoF camera poses during the scan so BLE samples align directly with the captured walls,
/// then exports walls, doors, openings, and furniture into Beyond Sight's `FloorPlan` model.
struct RoomPlanCaptureView: UIViewRepresentable {
    @Binding var isScanning: Bool
    var onPoseSample: (Point2D, Double) -> Void
    var onFloorPlanCaptured: (FloorPlan) -> Void
    var onError: (String) -> Void

    static var isLiDARRoomPlanSupported: Bool {
        RoomCaptureSession.isSupported
    }

    func makeCoordinator() -> BeyondSightRoomCaptureCoordinator {
        BeyondSightRoomCaptureCoordinator(
            onPoseSample: onPoseSample,
            onFloorPlanCaptured: onFloorPlanCaptured,
            onError: onError
        )
    }

    func makeUIView(context: Context) -> RoomCaptureView {
        let captureView = RoomCaptureView(frame: .zero)
        captureView.delegate = context.coordinator
        context.coordinator.attach(captureView: captureView)
        if isScanning {
            context.coordinator.startSession()
        }
        return captureView
    }

    func updateUIView(_ uiView: RoomCaptureView, context: Context) {
        context.coordinator.updateCallbacks(
            onPoseSample: onPoseSample,
            onFloorPlanCaptured: onFloorPlanCaptured,
            onError: onError
        )
        if isScanning {
            context.coordinator.startSession()
        } else {
            context.coordinator.stopSession()
        }
    }

    static func dismantleUIView(_ uiView: RoomCaptureView, coordinator: BeyondSightRoomCaptureCoordinator) {
        coordinator.teardown()
    }
}

@objc(BeyondSightRoomCaptureCoordinator)
final class BeyondSightRoomCaptureCoordinator: NSObject, RoomCaptureViewDelegate {
    private var onPoseSample: ((Point2D, Double) -> Void)?
    private var onFloorPlanCaptured: ((FloorPlan) -> Void)?
    private var onError: ((String) -> Void)?

    private weak var captureView: RoomCaptureView?
    private var poseTimer: Timer?
    private var sessionActive: Bool = false
    private var isCancelled: Bool = false

    func updateCallbacks(
        onPoseSample: @escaping (Point2D, Double) -> Void,
        onFloorPlanCaptured: @escaping (FloorPlan) -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.onPoseSample = onPoseSample
        self.onFloorPlanCaptured = onFloorPlanCaptured
        self.onError = onError
    }

    init(
        onPoseSample: @escaping (Point2D, Double) -> Void,
        onFloorPlanCaptured: @escaping (FloorPlan) -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.onPoseSample = onPoseSample
        self.onFloorPlanCaptured = onFloorPlanCaptured
        self.onError = onError
        super.init()
    }

    required init?(coder: NSCoder) {
        super.init()
    }

    func encode(with coder: NSCoder) {
        // Stateless coordinator; required by RoomCaptureViewDelegate : NSCoding.
    }

    func attach(captureView: RoomCaptureView) {
        self.captureView = captureView
    }

    func startSession() {
        guard !sessionActive, let captureView else { return }
        sessionActive = true
        let config = RoomCaptureSession.Configuration()
        captureView.captureSession.run(configuration: config)

        // Poll RoomPlan's internal ARSession frame without replacing its private ARSessionDelegate.
        poseTimer?.invalidate()
        poseTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            guard let self, let frame = self.captureView?.captureSession.arSession.currentFrame else { return }
            let t = frame.camera.transform
            let pt = Point2D(x: Double(t.columns.3.x), y: Double(t.columns.3.z))
            let heading = atan2(-Double(t.columns.2.z), -Double(t.columns.2.x))
            self.onPoseSample?(pt, heading)
        }
    }

    func stopSession() {
        guard sessionActive else { return }
        sessionActive = false
        poseTimer?.invalidate()
        poseTimer = nil
        captureView?.captureSession.stop()
    }

    func teardown() {
        isCancelled = true
        poseTimer?.invalidate()
        poseTimer = nil
        if sessionActive {
            sessionActive = false
            captureView?.captureSession.stop()
        }
    }

    // MARK: - RoomCaptureViewDelegate

    func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: (any Error)?) -> Bool {
        if isCancelled { return false }
        if let error {
            DispatchQueue.main.async {
                self.onError?(error.localizedDescription)
            }
            return false
        }
        return true
    }

    func captureView(didPresent processedResult: CapturedRoom, error: (any Error)?) {
        if isCancelled { return }
        if let error {
            DispatchQueue.main.async {
                self.onError?(error.localizedDescription)
            }
            return
        }
        let plan = convertCapturedRoom(processedResult)
        DispatchQueue.main.async {
            guard !self.isCancelled else { return }
            self.onFloorPlanCaptured?(plan)
        }
    }

    // MARK: - Geometry Conversion

    private func convertCapturedRoom(_ room: CapturedRoom) -> FloorPlan {
        var walls: [WallSegment] = []
        for wall in room.walls {
            let (start, end) = endpointsForSurface(transform: wall.transform, width: wall.dimensions.x)
            walls.append(
                WallSegment(
                    start: start,
                    end: end,
                    height: Double(wall.dimensions.y),
                    material: .drywall
                )
            )
        }

        var doors: [DoorOpening] = []
        for door in room.doors {
            let (start, end) = endpointsForSurface(transform: door.transform, width: door.dimensions.x)
            doors.append(DoorOpening(start: start, end: end))
        }
        for opening in room.openings {
            let (start, end) = endpointsForSurface(transform: opening.transform, width: opening.dimensions.x)
            doors.append(DoorOpening(start: start, end: end))
        }

        var objects: [RoomObject] = []
        for obj in room.objects {
            let center = Point2D(
                x: Double(obj.transform.columns.3.x),
                y: Double(obj.transform.columns.3.z)
            )
            let yaw = atan2(Double(obj.transform.columns.0.z), Double(obj.transform.columns.0.x))
            objects.append(
                RoomObject(
                    category: String(describing: obj.category).capitalized,
                    center: center,
                    width: Double(obj.dimensions.x),
                    depth: Double(obj.dimensions.z),
                    yawRadians: yaw
                )
            )
        }

        return FloorPlan(
            name: "LiDAR RoomPlan Scan",
            walls: walls,
            doors: doors,
            objects: objects
        )
    }

    private func endpointsForSurface(transform: simd_float4x4, width: Float) -> (Point2D, Point2D) {
        let halfW = width * 0.5
        let leftLocal = SIMD4<Float>(-halfW, 0, 0, 1)
        let rightLocal = SIMD4<Float>(halfW, 0, 0, 1)
        let leftWorld = transform * leftLocal
        let rightWorld = transform * rightLocal
        return (
            Point2D(x: Double(leftWorld.x), y: Double(leftWorld.z)),
            Point2D(x: Double(rightWorld.x), y: Double(rightWorld.z))
        )
    }
}
