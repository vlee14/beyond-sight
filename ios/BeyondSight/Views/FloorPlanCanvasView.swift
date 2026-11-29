import SwiftUI
import BeyondSightPhysics

/// High-clarity interactive Radar & Floorplan Canvas with pinch-to-zoom, drag-to-pan,
/// live animated radar pulse rings, smooth thermal RTI glow, decluttered links, and mobility badges.
struct FloorPlanCanvasView: View {
    let floorPlan: FloorPlan
    let rtiFrame: RTIFrame?
    let links: [RFLinkState]
    let emitters: [RFEmitter]
    let receiverPosition: Point2D
    let trajectory: [Point2D]
    let showHeatmap: Bool
    let showFresnelZones: Bool
    let showAllLabels: Bool
    let showRadarPulse: Bool
    var onTapFloorPoint: ((Point2D) -> Void)?

    @State private var zoomScale: CGFloat = 1.0
    @State private var committedZoom: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var committedPan: CGSize = .zero

    private struct ViewportTransform {
        let scale: Double
        let offsetX: Double
        let offsetY: Double
        let bounds: FloorBounds
        let canvasHeight: Double
        let pivot: Point2D
        let cosA: Double
        let sinA: Double

        private func rotateToDisplay(_ pt: Point2D) -> Point2D {
            let dx = pt.x - pivot.x
            let dy = pt.y - pivot.y
            return Point2D(
                x: pivot.x + dx * cosA - dy * sinA,
                y: pivot.y + dx * sinA + dy * cosA
            )
        }

        private func rotateToWorld(_ pt: Point2D) -> Point2D {
            let dx = pt.x - pivot.x
            let dy = pt.y - pivot.y
            return Point2D(
                x: pivot.x + dx * cosA + dy * sinA,
                y: pivot.y - dx * sinA + dy * cosA
            )
        }

        func displayToScreen(_ r: Point2D) -> CGPoint {
            let sx = (r.x - bounds.minX) * scale + offsetX
            let sy = canvasHeight - ((r.y - bounds.minY) * scale + offsetY)
            return CGPoint(x: sx, y: sy)
        }

        func toScreen(_ pt: Point2D) -> CGPoint {
            displayToScreen(rotateToDisplay(pt))
        }

        func toWorld(_ screen: CGPoint) -> Point2D {
            let rx = (Double(screen.x) - offsetX) / scale + bounds.minX
            let ry = ((canvasHeight - Double(screen.y)) - offsetY) / scale + bounds.minY
            return rotateToWorld(Point2D(x: rx, y: ry))
        }
    }

    /// Computes alignment angle so the longest scanned RoomPlan wall renders cleanly horizontal.
    private func alignmentAngleRadians() -> Double {
        guard let longest = floorPlan.walls.max(by: { $0.length < $1.length }), longest.length > 0.5 else {
            return 0.0
        }
        let dx = longest.end.x - longest.start.x
        let dy = longest.end.y - longest.start.y
        return -atan2(dy, dx)
    }

    private func makeTransform(size: CGSize) -> ViewportTransform {
        let angle = alignmentAngleRadians()
        let cosA = cos(angle)
        let sinA = sin(angle)
        let rawBounds = floorPlan.walls.isEmpty ? FloorBounds(minX: receiverPosition.x - 2.8, maxX: receiverPosition.x + 2.8, minY: receiverPosition.y - 2.8, maxY: receiverPosition.y + 2.8) : floorPlan.bounds(padding: 0.0)
        let pivot = rawBounds.center

        func rot(_ pt: Point2D) -> Point2D {
            let dx = pt.x - pivot.x
            let dy = pt.y - pivot.y
            return Point2D(x: pivot.x + dx * cosA - dy * sinA, y: pivot.y + dx * sinA + dy * cosA)
        }

        var xs: [Double] = []
        var ys: [Double] = []
        if !floorPlan.walls.isEmpty {
            for w in floorPlan.walls {
                let a = rot(w.start); let b = rot(w.end)
                xs.append(a.x); xs.append(b.x)
                ys.append(a.y); ys.append(b.y)
            }
            for o in floorPlan.objects {
                let c = rot(o.center)
                xs.append(c.x); ys.append(c.y)
            }
        } else {
            let r = rot(receiverPosition)
            xs.append(r.x - 2.8); xs.append(r.x + 2.8)
            ys.append(r.y - 2.8); ys.append(r.y + 2.8)
            for e in emitters {
                if let p = e.position {
                    let rp = rot(p)
                    xs.append(rp.x); ys.append(rp.y)
                }
            }
        }

        let padMeters = 0.75
        let bounds = FloorBounds(
            minX: (xs.min() ?? -3.0) - padMeters,
            maxX: (xs.max() ?? 3.0) + padMeters,
            minY: (ys.min() ?? -3.0) - padMeters,
            maxY: (ys.max() ?? 3.0) + padMeters
        )

        let pad: Double = 20.0
        let availW = max(10.0, Double(size.width) - pad * 2)
        let availH = max(10.0, Double(size.height) - pad * 2)
        let baseScale = min(availW / bounds.width, availH / bounds.height)
        let scale = baseScale * Double(zoomScale)
        let contentW = bounds.width * scale
        let contentH = bounds.height * scale
        let offsetX = (Double(size.width) - contentW) * 0.5 + Double(panOffset.width)
        let offsetY = (Double(size.height) - contentH) * 0.5 - Double(panOffset.height)
        return ViewportTransform(
            scale: scale,
            offsetX: offsetX,
            offsetY: offsetY,
            bounds: bounds,
            canvasHeight: Double(size.height),
            pivot: pivot,
            cosA: cosA,
            sinA: sinA
        )
    }

    var body: some View {
        GeometryReader { geo in
            let vp = makeTransform(size: geo.size)
            ZStack(alignment: .bottomLeading) {
                TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !showRadarPulse)) { timeline in
                    let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.0) / 3.0
                    Canvas { context, size in
                        drawGrid(context: &context, vp: vp)
                        if showRadarPulse {
                            drawRadarRings(context: &context, vp: vp, phase: phase)
                        }
                        if showHeatmap, let frame = rtiFrame {
                            drawRTIHeatmap(context: &context, frame: frame, vp: vp)
                        }
                        drawObjects(context: &context, vp: vp)
                        drawLinks(context: &context, vp: vp)
                        drawWallsAndDoors(context: &context, vp: vp)
                        drawTrajectory(context: &context, vp: vp)
                        drawEmitters(context: &context, vp: vp)
                        if showHeatmap, let frame = rtiFrame {
                            drawMotionTrail(context: &context, trail: frame.motionTrail, vp: vp)
                            if let peak = frame.peakPosition {
                                drawPeakReticle(
                                    context: &context,
                                    peak: peak,
                                    target: frame.target,
                                    confidence: frame.confidence,
                                    vp: vp,
                                    phase: phase
                                )
                            }
                        }
                        drawReceiver(context: &context, vp: vp)
                    }
                }
                .background(
                    RadialGradient(
                        colors: [Color(red: 0.05, green: 0.10, blue: 0.16), Color(red: 0.02, green: 0.04, blue: 0.07)],
                        center: .center,
                        startRadius: 20,
                        endRadius: 380
                    )
                )

                // Minimal reset-view button only when zoomed/panned
                if zoomScale != 1.0 || panOffset != .zero {
                    Button("Reset View") {
                        withAnimation(.easeOut(duration: 0.2)) {
                            zoomScale = 1.0
                            committedZoom = 1.0
                            panOffset = .zero
                            committedPan = .zero
                        }
                    }
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(12)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .overlay(
                RoundedRectangle(cornerRadius: 20)
                    .stroke(Color.cyan.opacity(0.28), lineWidth: 1)
            )
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture()
                    .onEnded { value in
                        let worldPt = vp.toWorld(value.location)
                        onTapFloorPoint?(worldPt)
                    }
            )
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { val in
                        zoomScale = max(0.65, min(3.5, committedZoom * val))
                    }
                    .onEnded { _ in
                        committedZoom = zoomScale
                    }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { val in
                        panOffset = CGSize(
                            width: committedPan.width + val.translation.width,
                            height: committedPan.height + val.translation.height
                        )
                    }
                    .onEnded { _ in
                        committedPan = panOffset
                    }
            )
        }
    }

    // MARK: - Drawing Layers

    private func drawGrid(context: inout GraphicsContext, vp: ViewportTransform) {
        let startX = Int(floor(vp.bounds.minX))
        let endX = Int(ceil(vp.bounds.maxX))
        let startY = Int(floor(vp.bounds.minY))
        let endY = Int(ceil(vp.bounds.maxY))

        var gridPath = Path()
        for gx in startX...endX {
            gridPath.move(to: vp.displayToScreen(Point2D(x: Double(gx), y: vp.bounds.minY)))
            gridPath.addLine(to: vp.displayToScreen(Point2D(x: Double(gx), y: vp.bounds.maxY)))
        }
        for gy in startY...endY {
            gridPath.move(to: vp.displayToScreen(Point2D(x: vp.bounds.minX, y: Double(gy))))
            gridPath.addLine(to: vp.displayToScreen(Point2D(x: vp.bounds.maxX, y: Double(gy))))
        }
        context.stroke(gridPath, with: .color(.white.opacity(0.05)), lineWidth: 0.7)
    }

    private func drawRadarRings(context: inout GraphicsContext, vp: ViewportTransform, phase: Double) {
        let center = vp.toScreen(receiverPosition)
        // Static 2m & 4m range rings
        for meters in [2.0, 4.0] {
            let r = CGFloat(meters * vp.scale)
            let ring = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            context.stroke(ring, with: .color(.cyan.opacity(0.08)), style: StrokeStyle(lineWidth: 0.8, dash: [4, 6]))
        }
        // Expanding live RF pulse ring
        let pulseR = CGFloat((0.3 + phase * 5.2) * vp.scale)
        let alpha = (1.0 - phase) * 0.28
        let pulse = Path(ellipseIn: CGRect(x: center.x - pulseR, y: center.y - pulseR, width: pulseR * 2, height: pulseR * 2))
        context.stroke(pulse, with: .color(.cyan.opacity(alpha)), lineWidth: 1.4)
    }

    private func drawRTIHeatmap(context: inout GraphicsContext, frame: RTIFrame, vp: ViewportTransform) {
        let normDenom = max(0.75, frame.maxIntensity)
        let radius = CGFloat(frame.grid.cellSize * vp.scale * 1.15)

        for idx in 0..<frame.values.count {
            let v = frame.values[idx]
            guard v > 0.12 else { continue }
            let intensity = min(1.0, v / normDenom)
            let pt = vp.toScreen(frame.grid.center(at: idx))
            let rect = CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2)
            let color: Color = intensity < 0.45 ? .cyan : (intensity < 0.75 ? .orange : .red)
            context.fill(Path(ellipseIn: rect), with: .color(color.opacity(0.12 + 0.42 * intensity)))
        }
    }

    private func drawObjects(context: inout GraphicsContext, vp: ViewportTransform) {
        let alignAngle = atan2(vp.sinA, vp.cosA)
        for obj in floorPlan.objects {
            let center = vp.toScreen(obj.center)
            let w = CGFloat(obj.width * vp.scale)
            let h = CGFloat(obj.depth * vp.scale)
            var rotated = context
            rotated.translateBy(x: center.x, y: center.y)
            rotated.rotate(by: .radians(-(obj.yawRadians + alignAngle)))
            let rect = CGRect(x: -w * 0.5, y: -h * 0.5, width: w, height: h)
            let path = Path(roundedRect: rect, cornerRadius: 5)
            rotated.fill(path, with: .color(.white.opacity(0.05)))
            rotated.stroke(path, with: .color(.white.opacity(0.16)), lineWidth: 1)
        }
    }

    private func drawLinks(context: inout GraphicsContext, vp: ViewportTransform) {
        for link in links {
            let p1 = vp.toScreen(link.receiverPosition)
            let p2 = vp.toScreen(link.emitterPosition)
            let isDisrupted = link.motionZScore >= 1.6

            // Keep quiet links ultra-subtle so motion pops out clearly
            if !isDisrupted {
                var quietLine = Path()
                quietLine.move(to: p1)
                quietLine.addLine(to: p2)
                context.stroke(quietLine, with: .color(.cyan.opacity(0.14)), lineWidth: 0.9)
                continue
            }

            let color: Color = link.motionZScore >= 2.3 ? (link.isThroughWall ? .red : .orange) : .yellow

            if showFresnelZones {
                let mid = CGPoint(x: (p1.x + p2.x) * 0.5, y: (p1.y + p2.y) * 0.5)
                let dx = p2.x - p1.x
                let dy = p2.y - p1.y
                let length = hypot(dx, dy)
                let angle = atan2(dy, dx)
                let minorAxis = CGFloat(max(10.0, link.maxFresnelRadiusMeters * 2.0 * vp.scale))

                var ellipseCtx = context
                ellipseCtx.translateBy(x: mid.x, y: mid.y)
                ellipseCtx.rotate(by: Angle(radians: Double(angle)))
                let rect = CGRect(x: -length * 0.5, y: -minorAxis * 0.5, width: length, height: minorAxis)
                let path = Path(ellipseIn: rect)
                ellipseCtx.fill(path, with: .color(color.opacity(0.16)))
                ellipseCtx.stroke(path, with: .color(color.opacity(0.45)), style: StrokeStyle(lineWidth: 1.0, dash: [4, 3]))
            }

            var activeLine = Path()
            activeLine.move(to: p1)
            activeLine.addLine(to: p2)
            context.stroke(activeLine, with: .color(color.opacity(0.9)), lineWidth: 2.3)
        }
    }

    private func drawWallsAndDoors(context: inout GraphicsContext, vp: ViewportTransform) {
        for wall in floorPlan.walls {
            var path = Path()
            path.move(to: vp.toScreen(wall.start))
            path.addLine(to: vp.toScreen(wall.end))
            context.stroke(path, with: .color(.white.opacity(0.92)), style: StrokeStyle(lineWidth: 3.4, lineCap: .round))
        }
        for door in floorPlan.doors {
            var path = Path()
            path.move(to: vp.toScreen(door.start))
            path.addLine(to: vp.toScreen(door.end))
            context.stroke(path, with: .color(Color(red: 0.03, green: 0.06, blue: 0.10)), lineWidth: 5.0)
            context.stroke(path, with: .color(.cyan.opacity(0.65)), style: StrokeStyle(lineWidth: 1.6, dash: [4, 3]))
        }
    }

    private func drawTrajectory(context: inout GraphicsContext, vp: ViewportTransform) {
        guard trajectory.count >= 2 else { return }
        var path = Path()
        path.move(to: vp.toScreen(trajectory[0]))
        for pt in trajectory.dropFirst() {
            path.addLine(to: vp.toScreen(pt))
        }
        context.stroke(path, with: .color(.cyan.opacity(0.35)), style: StrokeStyle(lineWidth: 1.4, dash: [3, 4]))
    }

    private func drawEmitters(context: inout GraphicsContext, vp: ViewportTransform) {
        let disruptedIDs = Set(links.filter { $0.motionZScore >= 1.6 }.map(\.emitterID))

        for emitter in emitters {
            guard let pos = emitter.position else { continue }
            let pt = vp.toScreen(pos)

            let color: Color
            switch emitter.mobility {
            case .mobile: color = .purple
            case .relocated: color = .orange
            case .stationary: color = emitter.isUserLocked ? .mint : .cyan
            }

            if emitter.mobility != .stationary {
                let halo = Path(ellipseIn: CGRect(x: pt.x - 10, y: pt.y - 10, width: 20, height: 20))
                context.stroke(halo, with: .color(color.opacity(0.75)), style: StrokeStyle(lineWidth: 1.4, dash: [3, 2]))
            }

            let dot = Path(ellipseIn: CGRect(x: pt.x - 4.5, y: pt.y - 4.5, width: 9, height: 9))
            context.fill(dot, with: .color(color))

            // Only draw labels when explicitly requested or user-pinned
            let shouldLabel = showAllLabels || emitter.isUserLocked || disruptedIDs.contains(emitter.id)
            if shouldLabel {
                let shortName = emitter.name.count > 14 ? String(emitter.name.prefix(13)) + "…" : emitter.name
                let label = Text(shortName)
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundColor(.white.opacity(0.88))
                context.draw(label, at: CGPoint(x: pt.x, y: pt.y - 13))
            }
        }
    }

    private func drawMotionTrail(context: inout GraphicsContext, trail: [Point2D], vp: ViewportTransform) {
        guard trail.count >= 2 else { return }
        for i in 1..<trail.count {
            let frac = Double(i) / Double(trail.count)
            var seg = Path()
            seg.move(to: vp.toScreen(trail[i - 1]))
            seg.addLine(to: vp.toScreen(trail[i]))
            context.stroke(
                seg,
                with: .color(.orange.opacity(0.18 + 0.72 * frac)),
                style: StrokeStyle(lineWidth: CGFloat(1.5 + 3.0 * frac), lineCap: .round)
            )
        }
    }

    private func drawPeakReticle(
        context: inout GraphicsContext,
        peak: Point2D,
        target: TargetEstimate?,
        confidence: Double,
        vp: ViewportTransform,
        phase: Double
    ) {
        let p = vp.toScreen(peak)
        let isSmall = target?.classification == "Small / Gesture"
        let accent: Color = isSmall ? .yellow : .red
        let alignAngle = atan2(vp.sinA, vp.cosA)

        let rxPx = CGFloat(max(12.0, (target?.semiMajorMeters ?? 0.35) * vp.scale))
        let ryPx = CGFloat(max(10.0, (target?.semiMinorMeters ?? 0.26) * vp.scale))
        let pulse = CGFloat(1.0 + 0.08 * sin(phase * 2.0 * Double.pi))

        // Oriented 2D spatial covariance footprint ellipse
        var rotated = context
        rotated.translateBy(x: p.x, y: p.y)
        rotated.rotate(by: .radians(-((target?.orientationRadians ?? 0.0) + alignAngle)))
        let footprintRect = CGRect(x: -rxPx * pulse, y: -ryPx * pulse, width: rxPx * 2 * pulse, height: ryPx * 2 * pulse)
        let footprintPath = Path(ellipseIn: footprintRect)
        rotated.fill(footprintPath, with: .color(accent.opacity(0.20)))
        rotated.stroke(footprintPath, with: .color(accent.opacity(0.92)), lineWidth: 2.2)

        // Velocity heading vector when translating
        if let target, target.speedMps >= 0.25 {
            let step = min(0.85, target.speedMps * 0.7)
            let tip = vp.toScreen(Point2D(
                x: peak.x + cos(target.headingRadians) * step,
                y: peak.y + sin(target.headingRadians) * step
            ))
            var arrow = Path()
            arrow.move(to: p)
            arrow.addLine(to: tip)
            context.stroke(arrow, with: .color(.orange), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
        }

        let dist = receiverPosition.distance(to: peak)
        let clsText = (target?.classification ?? "MOTION").uppercased()
        let sizeText = target.map { String(format: " • %.1f×%.1fm", $0.semiMajorMeters * 2, $0.semiMinorMeters * 2) } ?? ""
        let tag = Text(String(format: "%@ %.1fm%@", clsText, dist, sizeText))
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundColor(isSmall ? .yellow : .orange)
        context.draw(tag, at: CGPoint(x: p.x, y: p.y - max(rxPx, ryPx) - 10))
    }

    private func drawReceiver(context: inout GraphicsContext, vp: ViewportTransform) {
        let rx = vp.toScreen(receiverPosition)
        let outer = Path(ellipseIn: CGRect(x: rx.x - 10, y: rx.y - 10, width: 20, height: 20))
        context.fill(outer, with: .color(.cyan.opacity(0.25)))
        context.stroke(outer, with: .color(.cyan), lineWidth: 2.2)
        let core = Path(ellipseIn: CGRect(x: rx.x - 4, y: rx.y - 4, width: 8, height: 8))
        context.fill(core, with: .color(.white))
    }
}
