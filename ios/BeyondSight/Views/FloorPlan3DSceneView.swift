import SwiftUI
import SceneKit
import UIKit
import BeyondSightPhysics

/// Hardware-accelerated SceneKit 3D Reconstruction View for Beyond Sight on iPhone.
/// Renders translucent glass RoomPlan walls, 3D furniture, volumetric glowing RTI motion columns,
/// floating anchor beacons, and suspended 3D RF beams penetrating walls with native touch orbit/zoom.
struct FloorPlan3DSceneView: UIViewRepresentable {
    let floorPlan: FloorPlan
    let rtiFrame: RTIFrame?
    let links: [RFLinkState]
    let emitters: [RFEmitter]
    let receiverPosition: Point2D
    let isArmed: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.backgroundColor = UIColor(red: 0.03, green: 0.05, blue: 0.09, alpha: 1.0)
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .multisampling4X
        view.preferredFramesPerSecond = 30

        let scene = SCNScene()
        view.scene = scene

        // Soft ambient + key lighting
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.color = UIColor(red: 0.55, green: 0.72, blue: 0.90, alpha: 1.0)
        ambient.light?.intensity = 450
        scene.rootNode.addChildNode(ambient)

        let keyLight = SCNNode()
        keyLight.light = SCNLight()
        keyLight.light?.type = .directional
        keyLight.light?.color = UIColor.white
        keyLight.light?.intensity = 850
        keyLight.eulerAngles = SCNVector3(-Float.pi / 3.0, Float.pi / 4.0, 0)
        scene.rootNode.addChildNode(keyLight)

        // Elevated 3/4 isometric orbit camera looking at center
        let cameraNode = SCNNode()
        cameraNode.camera = SCNCamera()
        cameraNode.camera?.fieldOfView = 48
        cameraNode.camera?.zNear = 0.1
        cameraNode.camera?.zFar = 80.0
        let bounds = floorPlan.bounds(padding: 0.5)
        let span = max(6.0, max(bounds.width, bounds.height))
        cameraNode.position = SCNVector3(Float(span * 0.55), Float(span * 0.72), Float(span * 0.78))
        cameraNode.look(at: SCNVector3(0, 0.7, 0))
        scene.rootNode.addChildNode(cameraNode)
        view.pointOfView = cameraNode

        let archRoot = SCNNode()
        let rfRoot = SCNNode()
        scene.rootNode.addChildNode(archRoot)
        scene.rootNode.addChildNode(rfRoot)

        context.coordinator.archRoot = archRoot
        context.coordinator.rfRoot = rfRoot
        context.coordinator.rebuildArchitecture(floorPlan: floorPlan, receiverPosition: receiverPosition)
        context.coordinator.updateDynamicRF(
            rtiFrame: rtiFrame,
            links: links,
            emitters: emitters,
            receiverPosition: receiverPosition,
            isArmed: isArmed
        )
        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        let sig = "\(floorPlan.id.uuidString):\(floorPlan.walls.count):\(floorPlan.objects.count)"
        if context.coordinator.lastArchSignature != sig {
            context.coordinator.rebuildArchitecture(floorPlan: floorPlan, receiverPosition: receiverPosition)
            context.coordinator.lastArchSignature = sig
        }
        let dynSig = "\(rtiFrame?.timestamp ?? -1):\(isArmed):\(Int((receiverPosition.x * 20).rounded())),\(Int((receiverPosition.y * 20).rounded())):\(emitters.count):\(links.count)"
        if context.coordinator.lastDynamicSignature != dynSig {
            context.coordinator.lastDynamicSignature = dynSig
            context.coordinator.updateDynamicRF(
                rtiFrame: rtiFrame,
                links: links,
                emitters: emitters,
                receiverPosition: receiverPosition,
                isArmed: isArmed
            )
        }
    }

    static func dismantleUIView(_ uiView: SCNView, coordinator: Coordinator) {
        uiView.isPlaying = false
        uiView.scene = nil
    }

    final class Coordinator {
        var archRoot = SCNNode()
        var rfRoot = SCNNode()
        var lastArchSignature: String = ""
        var lastDynamicSignature: String = ""
        private var centerOffset = Point2D.zero
        private var alignAngle: Double = 0.0
        private var cosAlign: Double = 1.0
        private var sinAlign: Double = 0.0

        // Reusable node pool & shared quantized materials for up to 420 volumetric RTI columns
        private let voxelRoot = SCNNode()
        private let overlayRoot = SCNNode()
        private var voxelPool: [SCNNode] = []
        private var voxelPoolInitialized = false
        private lazy var heatMats: [SCNMaterial] = {
            let specs: [(UIColor, CGFloat, CGFloat)] = [
                (.cyan, 0.28, 0.38),
                (.systemOrange, 0.42, 0.56),
                (.systemRed, 0.52, 0.70)
            ]
            return specs.map { color, diffA, emitA in
                let m = SCNMaterial()
                m.diffuse.contents = color.withAlphaComponent(diffA)
                m.emission.contents = color.withAlphaComponent(emitA)
                m.writesToDepthBuffer = false
                return m
            }
        }()

        private func toScene(_ pt: Point2D, y: Float = 0) -> SCNVector3 {
            let dx = pt.x - centerOffset.x
            let dy = pt.y - centerOffset.y
            let rx = dx * cosAlign - dy * sinAlign
            let rz = -(dx * sinAlign + dy * cosAlign)
            return SCNVector3(Float(rx), y, Float(rz))
        }

        func rebuildArchitecture(floorPlan: FloorPlan, receiverPosition: Point2D) {
            archRoot.childNodes.forEach { $0.removeFromParentNode() }

            if let longest = floorPlan.walls.max(by: { $0.length < $1.length }), longest.length > 0.5 {
                let angle = -atan2(longest.end.y - longest.start.y, longest.end.x - longest.start.x)
                alignAngle = angle
                cosAlign = cos(angle)
                sinAlign = sin(angle)
                centerOffset = floorPlan.bounds(padding: 0).center
            } else {
                alignAngle = 0.0
                cosAlign = 1.0
                sinAlign = 0.0
                centerOffset = receiverPosition
            }

            // 1. Subtle 3D floor grid plane sized dynamically to the mapped space
            let span = max(11.0, max(floorPlan.bounds(padding: 1.5).width, floorPlan.bounds(padding: 1.5).height))
            let halfGrid = Int((span * 0.5).rounded())
            let floorGeo = SCNPlane(width: CGFloat(span), height: CGFloat(span))
            let floorMat = SCNMaterial()
            floorMat.diffuse.contents = UIColor(red: 0.05, green: 0.09, blue: 0.15, alpha: 0.9)
            floorMat.isDoubleSided = true
            floorGeo.materials = [floorMat]
            let floorNode = SCNNode(geometry: floorGeo)
            floorNode.eulerAngles.x = -Float.pi / 2.0
            floorNode.position = SCNVector3(0, -0.01, 0)
            archRoot.addChildNode(floorNode)

            // Thin 1m grid lines
            let gridMat = SCNMaterial()
            gridMat.diffuse.contents = UIColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 0.12)
            for i in -halfGrid...halfGrid {
                let lineX = SCNBox(width: CGFloat(span), height: 0.004, length: 0.012, chamferRadius: 0)
                lineX.materials = [gridMat]
                let nX = SCNNode(geometry: lineX)
                nX.position = SCNVector3(0, 0.002, Float(i))
                archRoot.addChildNode(nX)

                let lineZ = SCNBox(width: 0.012, height: 0.004, length: CGFloat(span), chamferRadius: 0)
                lineZ.materials = [gridMat]
                let nZ = SCNNode(geometry: lineZ)
                nZ.position = SCNVector3(Float(i), 0.002, 0)
                archRoot.addChildNode(nZ)
            }

            // 2. Translucent glass RoomPlan walls
            let glassMat = SCNMaterial()
            glassMat.diffuse.contents = UIColor(red: 0.58, green: 0.80, blue: 1.0, alpha: 0.16)
            glassMat.emission.contents = UIColor(red: 0.15, green: 0.35, blue: 0.55, alpha: 0.25)
            glassMat.isDoubleSided = true
            glassMat.writesToDepthBuffer = false

            let edgeMat = SCNMaterial()
            edgeMat.diffuse.contents = UIColor(red: 0.85, green: 0.94, blue: 1.0, alpha: 0.85)
            edgeMat.emission.contents = UIColor(red: 0.30, green: 0.80, blue: 0.98, alpha: 0.45)

            for wall in floorPlan.walls {
                let len = wall.length
                guard len > 0.1 else { continue }
                let h = max(1.8, wall.height)
                let p1 = toScene(wall.start, y: 0)
                let p2 = toScene(wall.end, y: 0)
                let mid = SCNVector3((p1.x + p2.x) * 0.5, Float(h * 0.5), (p1.z + p2.z) * 0.5)
                let yaw = -atan2(p2.z - p1.z, p2.x - p1.x)

                let wallBox = SCNBox(width: CGFloat(len), height: CGFloat(h), length: 0.06, chamferRadius: 0.005)
                wallBox.materials = [glassMat]
                let wallNode = SCNNode(geometry: wallBox)
                wallNode.position = mid
                wallNode.eulerAngles.y = yaw
                archRoot.addChildNode(wallNode)

                // Crisp floor & top architectural trim lines
                for trimY in [Float(0.02), Float(h)] {
                    let trim = SCNBox(width: CGFloat(len), height: 0.028, length: 0.065, chamferRadius: 0)
                    trim.materials = [edgeMat]
                    let trimNode = SCNNode(geometry: trim)
                    trimNode.position = SCNVector3(mid.x, trimY, mid.z)
                    trimNode.eulerAngles.y = yaw
                    archRoot.addChildNode(trimNode)
                }
            }

            // 3. 3D Furniture blocks (rotated by yawRadians + floor alignment)
            let objMat = SCNMaterial()
            objMat.diffuse.contents = UIColor(red: 0.35, green: 0.45, blue: 0.58, alpha: 0.35)
            for obj in floorPlan.objects {
                let oh: CGFloat = obj.category.lowercased().contains("chair") ? 0.78 : 0.72
                let box = SCNBox(width: CGFloat(max(0.3, obj.width)), height: oh, length: CGFloat(max(0.3, obj.depth)), chamferRadius: 0.04)
                box.materials = [objMat]
                let node = SCNNode(geometry: box)
                node.position = toScene(obj.center, y: Float(oh * 0.5))
                node.eulerAngles.y = Float(obj.yawRadians + alignAngle)
                archRoot.addChildNode(node)
            }
        }

        private func ensureRFHierarchy() {
            if !voxelPoolInitialized {
                voxelPoolInitialized = true
                rfRoot.addChildNode(voxelRoot)
                rfRoot.addChildNode(overlayRoot)
            }
        }

        func updateDynamicRF(
            rtiFrame: RTIFrame?,
            links: [RFLinkState],
            emitters: [RFEmitter],
            receiverPosition: Point2D,
            isArmed: Bool
        ) {
            ensureRFHierarchy()
            SCNTransaction.begin()
            SCNTransaction.disableActions = true
            defer { SCNTransaction.commit() }

            overlayRoot.childNodes.forEach { $0.removeFromParentNode() }
            let linkY: Float = 0.95

            // 1. iPhone Receiver Beacon
            let rxPos = toScene(receiverPosition, y: linkY)
            addBeacon(at: rxPos, radius: 0.11, color: UIColor.cyan, includeStem: true)

            // 2. Floating 3D Emitters
            for em in emitters {
                guard let pos = em.position else { continue }
                let color: UIColor
                switch em.mobility {
                case .mobile: color = .systemPurple
                case .relocated: color = .systemOrange
                case .stationary: color = em.isUserLocked ? .systemMint : .systemTeal
                }
                addBeacon(at: toScene(pos, y: linkY), radius: 0.08, color: color, includeStem: true)
            }

            // 3. Disrupted 3D RF Beams cutting across walls
            for link in links where link.motionZScore >= 1.8 {
                let p1 = toScene(link.receiverPosition, y: linkY)
                let p2 = toScene(link.emitterPosition, y: linkY)
                let beamColor: UIColor = link.motionZScore >= 2.5
                    ? (link.isThroughWall ? .systemRed : .systemOrange)
                    : .systemYellow
                addBeam(from: p1, to: p2, radius: 0.018, color: beamColor)
            }

            // 4. Pooled Volumetric 3D RTI Energy Columns (reuses SCNNodes + quantized materials)
            var usedVoxels = 0
            if isArmed, let frame = rtiFrame {
                let normDenom = max(0.75, frame.maxIntensity)
                let colR = Float(frame.grid.cellSize * 0.44)
                for idx in 0..<frame.values.count {
                    let v = frame.values[idx]
                    guard v > 0.18 else { continue }
                    let t = min(1.0, v / normDenom)
                    let colH = Float(0.22 + t * 1.5)
                    let matIdx = t < 0.45 ? 0 : (t < 0.75 ? 1 : 2)

                    let node: SCNNode
                    if usedVoxels < voxelPool.count {
                        node = voxelPool[usedVoxels]
                    } else {
                        let cyl = SCNCylinder(radius: 1.0, height: 1.0)
                        cyl.radialSegmentCount = 12
                        node = SCNNode(geometry: cyl)
                        voxelPool.append(node)
                        voxelRoot.addChildNode(node)
                    }
                    node.isHidden = false
                    node.scale = SCNVector3(colR, colH, colR)
                    node.position = toScene(frame.grid.center(at: idx), y: colH * 0.5)
                    node.geometry?.firstMaterial = heatMats[matIdx]
                    usedVoxels += 1
                }

                // 5. 3D Glowing Kalman Motion Trail Ribbon
                if frame.motionTrail.count >= 2 {
                    for i in 1..<frame.motionTrail.count {
                        let frac = Float(i) / Float(frame.motionTrail.count)
                        let a = toScene(frame.motionTrail[i - 1], y: linkY)
                        let b = toScene(frame.motionTrail[i], y: linkY)
                        addBeam(
                            from: a,
                            to: b,
                            radius: CGFloat(0.012 + 0.02 * frac),
                            color: UIColor.systemOrange.withAlphaComponent(CGFloat(0.25 + 0.65 * frac))
                        )
                    }
                }

                // 6. Oriented 3D Target Footprint & Scaled Volumetric Silhouette
                if let peak = frame.peakPosition {
                    let target = frame.target
                    let estH = Float(target?.estimatedHeightMeters ?? 1.68)
                    let semiMaj = Float(target?.semiMajorMeters ?? 0.35)
                    let semiMin = Float(target?.semiMinorMeters ?? 0.26)
                    let orient = Float((target?.orientationRadians ?? 0.0) + alignAngle)
                    let isSmall = target?.classification == "Small / Gesture"
                    let color: UIColor = isSmall ? .systemYellow : .systemRed

                    // Oriented translucent floor footprint ellipse (scaled unit cylinder)
                    let discGeo = SCNCylinder(radius: 1.0, height: 0.03)
                    let discMat = SCNMaterial()
                    discMat.diffuse.contents = color.withAlphaComponent(0.32)
                    discMat.emission.contents = color.withAlphaComponent(0.45)
                    discMat.writesToDepthBuffer = false
                    discGeo.materials = [discMat]
                    let discNode = SCNNode(geometry: discGeo)
                    discNode.position = toScene(peak, y: 0.02)
                    discNode.scale = SCNVector3(semiMaj, 1.0, semiMin)
                    discNode.eulerAngles.y = orient
                    overlayRoot.addChildNode(discNode)

                    // Scaled translucent silhouette shell matching estimated scale
                    let bodyGeo = SCNCapsule(capRadius: 0.5, height: 1.0)
                    let bodyMat = SCNMaterial()
                    bodyMat.diffuse.contents = color.withAlphaComponent(0.18)
                    bodyMat.emission.contents = color.withAlphaComponent(0.30)
                    bodyMat.writesToDepthBuffer = false
                    bodyGeo.materials = [bodyMat]
                    let bodyNode = SCNNode(geometry: bodyGeo)
                    bodyNode.position = toScene(peak, y: estH * 0.5)
                    bodyNode.scale = SCNVector3(semiMaj * 0.85, estH, semiMin * 0.85)
                    bodyNode.eulerAngles.y = orient
                    overlayRoot.addChildNode(bodyNode)

                    let pHead = toScene(peak, y: estH)
                    addBeacon(at: pHead, radius: isSmall ? 0.09 : 0.12, color: color, includeStem: false)
                }
            }
            for i in usedVoxels..<voxelPool.count {
                voxelPool[i].isHidden = true
            }
        }

        private func addBeacon(at pos: SCNVector3, radius: CGFloat, color: UIColor, includeStem: Bool) {
            let sphere = SCNSphere(radius: radius)
            let mat = SCNMaterial()
            mat.diffuse.contents = color
            mat.emission.contents = color.withAlphaComponent(0.65)
            sphere.materials = [mat]
            let node = SCNNode(geometry: sphere)
            node.position = pos
            overlayRoot.addChildNode(node)

            if includeStem && pos.y > 0.05 {
                let stem = SCNCylinder(radius: 0.008, height: CGFloat(pos.y))
                let stemMat = SCNMaterial()
                stemMat.diffuse.contents = color.withAlphaComponent(0.35)
                stem.materials = [stemMat]
                let stemNode = SCNNode(geometry: stem)
                stemNode.position = SCNVector3(pos.x, pos.y * 0.5, pos.z)
                overlayRoot.addChildNode(stemNode)
            }
        }

        private func addBeam(from p1: SCNVector3, to p2: SCNVector3, radius: CGFloat, color: UIColor) {
            let dx = p2.x - p1.x
            let dy = p2.y - p1.y
            let dz = p2.z - p1.z
            let dist = sqrt(dx * dx + dy * dy + dz * dz)
            guard dist > 0.05 else { return }

            let cyl = SCNCylinder(radius: radius, height: CGFloat(dist))
            let mat = SCNMaterial()
            mat.diffuse.contents = color
            mat.emission.contents = color.withAlphaComponent(0.8)
            cyl.materials = [mat]

            let node = SCNNode(geometry: cyl)
            node.position = SCNVector3((p1.x + p2.x) * 0.5, (p1.y + p2.y) * 0.5, (p1.z + p2.z) * 0.5)
            node.look(at: p2, up: SCNVector3(0, 1, 0), localFront: SCNVector3(0, 1, 0))
            overlayRoot.addChildNode(node)
        }
    }
}
