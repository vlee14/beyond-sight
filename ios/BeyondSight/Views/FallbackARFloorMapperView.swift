import SwiftUI
import ARKit
import SceneKit
import BeyondSightPhysics

/// Fallback ARKit 6DoF room mapper for non-LiDAR iPhones (or quick manual wall tracing).
/// Tracks camera pose in real time and lets the user tap "Drop Corner" as they walk room corners.
struct FallbackARFloorMapperView: UIViewRepresentable {
    let poseTracker: ARPoseTracker
    @Binding var isRunning: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(poseTracker: poseTracker)
    }

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.automaticallyUpdatesLighting = true
        view.session.delegate = poseTracker
        view.debugOptions = [.showFeaturePoints]

        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal, .vertical]
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])
        context.coordinator.arView = view
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {
        if !isRunning {
            uiView.session.pause()
            context.coordinator.isSessionRunning = false
        } else if !context.coordinator.isSessionRunning {
            let config = ARWorldTrackingConfiguration()
            config.planeDetection = [.horizontal, .vertical]
            if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
                config.sceneReconstruction = .mesh
            }
            uiView.session.run(config)
            context.coordinator.isSessionRunning = true
        }
    }

    static func dismantleUIView(_ uiView: ARSCNView, coordinator: Coordinator) {
        uiView.session.pause()
        uiView.session.delegate = nil
        coordinator.isSessionRunning = false
    }

    final class Coordinator: NSObject {
        let poseTracker: ARPoseTracker
        weak var arView: ARSCNView?
        var isSessionRunning: Bool = true

        init(poseTracker: ARPoseTracker) {
            self.poseTracker = poseTracker
        }
    }
}
