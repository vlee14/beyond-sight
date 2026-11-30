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
            // Project ARKit right-handed (X right, -Z forward) into 2D floorplan (X right, +Y forward)
            let pt = Point2D(x: Double(t.columns.3.x), y: Double(-t.columns.3.z))
            let heading = atan2(Double(t.columns.2.z), -Double(t.columns.2.x))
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

    // MARK: - Geometry Conversion & Architectural Cleanup

    private func convertCapturedRoom(_ room: CapturedRoom) -> FloorPlan {
        var rawWalls: [WallSegment] = []
        for wall in room.walls {
            let (start, end) = endpointsForSurface(transform: wall.transform, width: wall.dimensions.x)
            let seg = WallSegment(
                start: start,
                end: end,
                height: Double(wall.dimensions.y),
                material: .drywall
            )
            if seg.length >= 0.35 {
                rawWalls.append(seg)
            }
        }
        let walls = mergeCollinearWalls(rawWalls)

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
            guard obj.dimensions.x >= 0.25 && obj.dimensions.z >= 0.25 else { continue }
            let center = Point2D(
                x: Double(obj.transform.columns.3.x),
                y: Double(-obj.transform.columns.3.z)
            )
            let yaw = atan2(Double(-obj.transform.columns.0.z), Double(obj.transform.columns.0.x))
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

    /// Merges fragmented collinear RoomPlan wall segments within 10 deg and 0.25 m lateral offset
    /// so multi-room scans stay clean and don't over-count wall crossings.
    private func mergeCollinearWalls(_ input: [WallSegment]) -> [WallSegment] {
        var remaining = input.sorted { $0.length > $1.length }
        var merged: [WallSegment] = []

        while !remaining.isEmpty {
            var base = remaining.removeFirst()
            var changed = true
            while changed {
                changed = false
                let dx = base.end.x - base.start.x
                let dy = base.end.y - base.start.y
                let len = max(1e-6, hypot(dx, dy))
                let ux = dx / len
                let uy = dy / len

                var idx = 0
                while idx < remaining.count {
                    let cand = remaining[idx]
                    let cdx = cand.end.x - cand.start.x
                    let cdy = cand.end.y - cand.start.y
                    let clen = max(1e-6, hypot(cdx, cdy))
                    let dot = abs((cdx / clen) * ux + (cdy / clen) * uy)
                    guard dot >= 0.985 else { idx += 1; continue } // ~10 degrees

                    // Perpendicular distance from candidate endpoints to base line
                    let perp1 = abs((cand.start.x - base.start.x) * (-uy) + (cand.start.y - base.start.y) * ux)
                    let perp2 = abs((cand.end.x - base.start.x) * (-uy) + (cand.end.y - base.start.y) * ux)
                    guard max(perp1, perp2) <= 0.25 else { idx += 1; continue }

                    // 1D projection along base axis
                    let t1 = (cand.start.x - base.start.x) * ux + (cand.start.y - base.start.y) * uy
                    let t2 = (cand.end.x - base.start.x) * ux + (cand.end.y - base.start.y) * uy
                    let cMin = min(t1, t2)
                    let cMax = max(t1, t2)
                    // Overlap or gap <= 0.45 m
                    guard cMax >= -0.45 && cMin <= len + 0.45 else { idx += 1; continue }

                    let newMin = min(0.0, cMin)
                    let newMax = max(len, cMax)
                    base = WallSegment(
                        id: base.id,
                        start: Point2D(x: base.start.x + newMin * ux, y: base.start.y + newMin * uy),
                        end: Point2D(x: base.start.x + newMax * ux, y: base.start.y + newMax * uy),
                        height: max(base.height, cand.height),
                        material: base.material
                    )
                    remaining.remove(at: idx)
                    changed = true
                }
            }
            merged.append(base)
        }
        return merged
    }

    private func endpointsForSurface(transform: simd_float4x4, width: Float) -> (Point2D, Point2D) {
        let halfW = width * 0.5
        let leftLocal = SIMD4<Float>(-halfW, 0, 0, 1)
        let rightLocal = SIMD4<Float>(halfW, 0, 0, 1)
        let leftWorld = transform * leftLocal
        let rightWorld = transform * rightLocal
        return (
            Point2D(x: Double(leftWorld.x), y: Double(-leftWorld.z)),
            Point2D(x: Double(rightWorld.x), y: Double(-rightWorld.z))
        )
    }
}
