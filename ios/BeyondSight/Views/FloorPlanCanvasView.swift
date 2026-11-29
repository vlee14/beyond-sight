import SwiftUI
import BeyondSightPhysics

/// High-FPS SwiftUI Canvas rendering the RoomPlan floorplan, live RTI heatmap,
/// 2.4 GHz Fresnel link ellipses, IoT emitter pins, receiver pose, and optional tap-to-interact.
struct FloorPlanCanvasView: View {
    let floorPlan: FloorPlan
    let rtiFrame: RTIFrame?
    let links: [RFLinkState]
    let emitters: [RFEmitter]
    let receiverPosition: Point2D
    let trajectory: [Point2D]
    let fieldSamples: [FieldVoxelSample]
    let simulatedHuman: Point2D?
    let showHeatmap: Bool
    let showFresnelZones: Bool
    let showFieldDots: Bool
    let showGroundTruthHuman: Bool
    var onTapFloorPoint: ((Point2D) -> Void)?

    private struct ViewportTransform {
        let scale: Double
        let offsetX: Double
        let offsetY: Double
        let bounds: FloorBounds
        let canvasHeight: Double

        func toScreen(_ pt: Point2D) -> CGPoint {
            let sx = (pt.x - bounds.minX) * scale + offsetX
            let sy = canvasHeight - ((pt.y - bounds.minY) * scale + offsetY)
            return CGPoint(x: sx, y: sy)
        }

        func toWorld(_ screen: CGPoint) -> Point2D {
            let wx = (Double(screen.x) - offsetX) / scale + bounds.minX
            let wy = ((canvasHeight - Double(screen.y)) - offsetY) / scale + bounds.minY
            return Point2D(x: wx, y: wy)
        }
    }

    private func makeTransform(size: CGSize) -> ViewportTransform {
        let bounds = floorPlan.bounds(padding: 0.45)
        let pad: Double = 18.0
        let availW = max(10.0, Double(size.width) - pad * 2)
        let availH = max(10.0, Double(size.height) - pad * 2)
        let scale = min(availW / bounds.width, availH / bounds.height)
        let contentW = bounds.width * scale
        let contentH = bounds.height * scale
        let offsetX = (Double(size.width) - contentW) * 0.5
        let offsetY = (Double(size.height) - contentH) * 0.5
        return ViewportTransform(scale: scale, offsetX: offsetX, offsetY: offsetY, bounds: bounds, canvasHeight: Double(size.height))
    }

    var body: some View {
        GeometryReader { geo in
            let vp = makeTransform(size: geo.size)
            Canvas { context, size in
                // 1. Background radar grid
                drawGrid(context: &context, size: size, vp: vp)

                // 2. RTI Heatmap layer
                if showHeatmap, let frame = rtiFrame {
                    drawRTIHeatmap(context: &context, frame: frame, vp: vp)
                }

                // 3. Optional RF Field walk-around dots
                if showFieldDots {
                    drawFieldDots(context: &context, vp: vp)
                }

                // 4. Room furniture outlines
                drawObjects(context: &context, vp: vp)

                // 5. RF links & Fresnel zones
                if showFresnelZones {
                    drawLinksAndFresnel(context: &context, vp: vp)
                }

                // 6. Architectural walls & doorways
                drawWallsAndDoors(context: &context, vp: vp)

                // 7. Walked trajectory
                if trajectory.count >= 2 {
                    var path = Path()
                    path.move(to: vp.toScreen(trajectory[0]))
                    for pt in trajectory.dropFirst() {
                        path.addLine(to: vp.toScreen(pt))
                    }
                    context.stroke(path, with: .color(.cyan.opacity(0.45)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                }

                // 8. Stationary IoT emitters
                drawEmitters(context: &context, vp: vp)

                // 9. Peak RTI detection reticle
                if showHeatmap, let peak = rtiFrame?.peakPosition {
                    let p = vp.toScreen(peak)
                    let r: CGFloat = 15
                    let reticle = Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
                    context.stroke(reticle, with: .color(.orange), style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                }

                // 10. Optional Sandbox ground-truth human marker
                if showGroundTruthHuman, let human = simulatedHuman {
                    let hp = vp.toScreen(human)
                    let outer = Path(ellipseIn: CGRect(x: hp.x - 10, y: hp.y - 10, width: 20, height: 20))
                    context.fill(outer, with: .color(.white.opacity(0.22)))
                    context.stroke(outer, with: .color(.white), lineWidth: 1.8)
                    let label = Text("SIM HUMAN").font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundColor(.white)
                    context.draw(label, at: CGPoint(x: hp.x, y: hp.y - 16))
                }

                // 11. iPhone receiver position
                let rx = vp.toScreen(receiverPosition)
                let rxRing = Path(ellipseIn: CGRect(x: rx.x - 11, y: rx.y - 11, width: 22, height: 22))
                context.fill(rxRing, with: .color(.cyan.opacity(0.25)))
                context.stroke(rxRing, with: .color(.cyan), lineWidth: 2)
                let rxCore = Path(ellipseIn: CGRect(x: rx.x - 4.5, y: rx.y - 4.5, width: 9, height: 9))
                context.fill(rxCore, with: .color(.cyan))
                let phoneText = Text("iPhone").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundColor(.cyan)
                context.draw(phoneText, at: CGPoint(x: rx.x, y: rx.y + 17))
            }
            .background(Color(red: 0.04, green: 0.06, blue: 0.10))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(Color.cyan.opacity(0.25), lineWidth: 1)
            )
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture()
                    .onEnded { value in
                        let worldPt = vp.toWorld(value.location)
                        onTapFloorPoint?(worldPt)
                    }
            )
        }
    }

    // MARK: - Drawing Helpers

    private func drawGrid(context: inout GraphicsContext, size: CGSize, vp: ViewportTransform) {
        let startX = Int(floor(vp.bounds.minX))
        let endX = Int(ceil(vp.bounds.maxX))
        let startY = Int(floor(vp.bounds.minY))
        let endY = Int(ceil(vp.bounds.maxY))

        var gridPath = Path()
        for gx in startX...endX {
            let p1 = vp.toScreen(Point2D(x: Double(gx), y: vp.bounds.minY))
            let p2 = vp.toScreen(Point2D(x: Double(gx), y: vp.bounds.maxY))
            gridPath.move(to: p1)
            gridPath.addLine(to: p2)
        }
        for gy in startY...endY {
            let p1 = vp.toScreen(Point2D(x: vp.bounds.minX, y: Double(gy)))
            let p2 = vp.toScreen(Point2D(x: vp.bounds.maxX, y: Double(gy)))
            gridPath.move(to: p1)
            gridPath.addLine(to: p2)
        }
        context.stroke(gridPath, with: .color(.white.opacity(0.06)), lineWidth: 0.8)
    }

    private func drawRTIHeatmap(context: inout GraphicsContext, frame: RTIFrame, vp: ViewportTransform) {
        let normDenom = max(0.85, frame.maxIntensity)
        let radius = CGFloat(frame.grid.cellSize * vp.scale * 0.92)

        for idx in 0..<frame.values.count {
            let v = frame.values[idx]
            guard v > 0.06 else { continue }
            let intensity = min(1.0, v / normDenom)
            let pt = vp.toScreen(frame.grid.center(at: idx))
            let rect = CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)
            let color = heatmapColor(intensity: intensity)
            context.fill(Path(ellipseIn: rect), with: .color(color.opacity(0.16 + 0.52 * intensity)))
        }
    }

    private func heatmapColor(intensity: Double) -> Color {
        if intensity < 0.35 {
            return Color(red: 0.05, green: 0.55, blue: 0.95)
        } else if intensity < 0.68 {
            return Color(red: 0.98, green: 0.65, blue: 0.12)
        } else {
            return Color(red: 1.0, green: 0.22, blue: 0.22)
        }
    }

    private func drawFieldDots(context: inout GraphicsContext, vp: ViewportTransform) {
        for sample in fieldSamples {
            let p = vp.toScreen(sample.position)
            // Normalize RSSI from -92 dBm (weak) to -45 dBm (strong)
            let norm = max(0.0, min(1.0, (sample.meanRSSI + 92.0) / 47.0))
            let color = Color(hue: 0.62 - 0.52 * norm, saturation: 0.88, brightness: 0.95)
            let dot = Path(ellipseIn: CGRect(x: p.x - 9, y: p.y - 9, width: 18, height: 18))
            context.fill(dot, with: .color(color.opacity(0.45)))
            context.stroke(dot, with: .color(color.opacity(0.85)), lineWidth: 1)
        }
    }

    private func drawObjects(context: inout GraphicsContext, vp: ViewportTransform) {
        for obj in floorPlan.objects {
            let center = vp.toScreen(obj.center)
            let w = CGFloat(obj.width * vp.scale)
            let h = CGFloat(obj.depth * vp.scale)
            let rect = CGRect(x: center.x - w * 0.5, y: center.y - h * 0.5, width: w, height: h)
            let path = Path(roundedRect: rect, cornerRadius: 4)
            context.fill(path, with: .color(.white.opacity(0.06)))
            context.stroke(path, with: .color(.white.opacity(0.18)), lineWidth: 1)
            let text = Text(obj.category).font(.system(size: 8, design: .monospaced)).foregroundColor(.white.opacity(0.45))
            context.draw(text, at: center)
        }
    }

    private func drawLinksAndFresnel(context: inout GraphicsContext, vp: ViewportTransform) {
        for link in links {
            let p1 = vp.toScreen(link.receiverPosition)
            let p2 = vp.toScreen(link.emitterPosition)

            let color: Color
            let width: CGFloat
            if link.motionZScore >= 2.3 {
                color = link.isThroughWall ? .red : .orange
                width = 2.4
            } else if link.motionZScore >= 1.3 {
                color = .yellow
                width = 1.6
            } else {
                color = .cyan.opacity(0.42)
                width = 1.0
            }

            // Draw Fresnel ellipse envelope
            let mid = CGPoint(x: (p1.x + p2.x) * 0.5, y: (p1.y + p2.y) * 0.5)
            let dx = p2.x - p1.x
            let dy = p2.y - p1.y
            let length = hypot(dx, dy)
            let angle = atan2(dy, dx)
            let minorAxis = CGFloat(max(8.0, link.maxFresnelRadiusMeters * 2.0 * vp.scale))

            var ellipseCtx = context
            ellipseCtx.translateBy(x: mid.x, y: mid.y)
            ellipseCtx.rotate(by: Angle(radians: Double(angle)))
            let ellipseRect = CGRect(x: -length * 0.5, y: -minorAxis * 0.5, width: length, height: minorAxis)
            let ellipsePath = Path(ellipseIn: ellipseRect)
            ellipseCtx.fill(ellipsePath, with: .color(color.opacity(link.motionZScore >= 2.0 ? 0.16 : 0.04)))
            ellipseCtx.stroke(ellipsePath, with: .color(color.opacity(0.32)), style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))

            // Draw link centerline
            var line = Path()
            line.move(to: p1)
            line.addLine(to: p2)
            context.stroke(line, with: .color(color.opacity(0.85)), lineWidth: width)
        }
    }

    private func drawWallsAndDoors(context: inout GraphicsContext, vp: ViewportTransform) {
        for wall in floorPlan.walls {
            var path = Path()
            path.move(to: vp.toScreen(wall.start))
            path.addLine(to: vp.toScreen(wall.end))
            context.stroke(path, with: .color(.white.opacity(0.88)), style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
        }

        for door in floorPlan.doors {
            var path = Path()
            path.move(to: vp.toScreen(door.start))
            path.addLine(to: vp.toScreen(door.end))
            context.stroke(path, with: .color(Color(red: 0.04, green: 0.06, blue: 0.10)), lineWidth: 4.5)
            context.stroke(path, with: .color(.cyan.opacity(0.6)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        }
    }

    private func drawEmitters(context: inout GraphicsContext, vp: ViewportTransform) {
        for emitter in emitters {
            guard let pos = emitter.position else { continue }
            let pt = vp.toScreen(pos)
            let color: Color = emitter.isStationaryAnchor ? .mint : .gray

            // Position uncertainty ring
            let uncR = CGFloat(min(32.0, max(7.0, emitter.positionUncertaintyMeters * vp.scale * 0.35)))
            let ring = Path(ellipseIn: CGRect(x: pt.x - uncR, y: pt.y - uncR, width: uncR * 2, height: uncR * 2))
            context.stroke(ring, with: .color(color.opacity(0.35)), lineWidth: 1)

            // Emitter node dot
            let node = Path(ellipseIn: CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9, height: 9))
            context.fill(node, with: .color(color))

            let shortName = emitter.name.count > 16 ? String(emitter.name.prefix(15)) + "…" : emitter.name
            let label = Text(shortName).font(.system(size: 8.5, weight: .semibold, design: .monospaced)).foregroundColor(.white.opacity(0.85))
            context.draw(label, at: CGPoint(x: pt.x, y: pt.y - 12))
        }
    }
}
