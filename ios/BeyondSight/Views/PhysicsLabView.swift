import SwiftUI
import BeyondSightPhysics

/// Tab 3: Live RF Physics Lab — RSSI Oscilloscope, Fresnel Geometry Inspector,
/// and optional Tier-2 ESP32-S3 Wi-Fi CSI WebSocket Bridge.
struct PhysicsLabView: View {
    @EnvironmentObject private var appState: AppState
    @State private var bridgeURL: String = "ws://192.168.1.50:8765/csi"

    private var inspectedLink: RFLinkState? {
        if let selID = appState.selectedEmitterID,
           let match = appState.activeLinks.first(where: { $0.emitterID == selID }) {
            return match
        }
        return appState.activeLinks.first
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    // Link Selector
                    if !appState.activeLinks.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(appState.activeLinks) { link in
                                    let active = inspectedLink?.emitterID == link.emitterID
                                    Button {
                                        appState.selectedEmitterID = link.emitterID
                                        appState.recomputePathLossFit()
                                    } label: {
                                        Text(link.emitterName)
                                            .font(.caption.weight(.semibold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(active ? Color.cyan.opacity(0.25) : Color.white.opacity(0.06), in: Capsule())
                                            .overlay(Capsule().stroke(active ? Color.cyan : Color.clear, lineWidth: 1))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }

                    // Live RSSI Oscilloscope
                    if let link = inspectedLink {
                        oscilloscopeCard(link: link)
                        fresnelPhysicsCard(link: link)
                    } else {
                        Text("Listening for live 2.4 GHz BLE beacons… Once a nearby emitter is detected, its real-time RSSI oscilloscope and Fresnel metrics appear here.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding()
                    }

                    // Optional Tier-2 ESP32-S3 CSI Bridge
                    csiBridgeCard
                }
                .padding()
            }
            .navigationTitle("RF Physics Lab")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func oscilloscopeCard(link: RFLinkState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(link.emitterName)
                        .font(.headline)
                    Text("2.44 GHz Real-Time RSSI Waveform")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(String(format: "%.1f dBm", link.rawRSSI))
                    .font(.system(.title3, design: .monospaced).weight(.bold))
                    .foregroundStyle(.cyan)
            }

            // Oscilloscope Canvas
            Canvas { ctx, size in
                let hist = link.recentRSSIHistory
                let minDB = -98.0
                let maxDB = -42.0

                func yPos(_ db: Double) -> CGFloat {
                    let norm = max(0.0, min(1.0, (db - minDB) / (maxDB - minDB)))
                    return size.height * (1.0 - CGFloat(norm))
                }

                // Horizontal dB gridlines
                for db in stride(from: -90.0, through: -50.0, by: 10.0) {
                    let y = yPos(db)
                    var g = Path()
                    g.move(to: CGPoint(x: 0, y: y))
                    g.addLine(to: CGPoint(x: size.width, y: y))
                    ctx.stroke(g, with: .color(.white.opacity(0.08)), lineWidth: 0.7)
                }

                // Calibrated baseline
                let baseY = yPos(link.baselineRSSI)
                var basePath = Path()
                basePath.move(to: CGPoint(x: 0, y: baseY))
                basePath.addLine(to: CGPoint(x: size.width, y: baseY))
                ctx.stroke(basePath, with: .color(.mint.opacity(0.6)), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))

                // RSSI trace
                guard hist.count >= 2 else { return }
                var trace = Path()
                for (idx, val) in hist.enumerated() {
                    let x = size.width * CGFloat(idx) / CGFloat(max(1, hist.count - 1))
                    let y = yPos(val)
                    if idx == 0 {
                        trace.move(to: CGPoint(x: x, y: y))
                    } else {
                        trace.addLine(to: CGPoint(x: x, y: y))
                    }
                }
                let traceColor: Color = link.motionZScore >= 2.2 ? .red : .cyan
                ctx.stroke(trace, with: .color(traceColor), lineWidth: 2.2)
            }
            .frame(height: 145)
            .background(Color(red: 0.03, green: 0.05, blue: 0.09), in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 10) {
                metricBox(title: "Shadow Δ", value: String(format: "%.1f dB", link.attenuationDB), accent: .orange)
                metricBox(title: "Jitter σ", value: String(format: "%.2f dB", link.rollingVariance.squareRoot()), accent: .yellow)
                metricBox(title: "Motion Z", value: String(format: "%.1f", link.motionZScore), accent: link.motionZScore >= 2.2 ? .red : .mint)
                metricBox(title: "Rate", value: String(format: "%.1f Hz", link.packetRateHz), accent: .cyan)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func fresnelPhysicsCard(link: RFLinkState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("First Fresnel Zone Geometry (λ = 12.3 cm)", systemImage: "wave.3.forward.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.cyan)

            HStack {
                metricBox(title: "Link Span d", value: String(format: "%.2f m", link.linkDistanceMeters), accent: .white)
                metricBox(title: "Fresnel r₁", value: String(format: "%.2f m", link.maxFresnelRadiusMeters), accent: .cyan)
                metricBox(title: "Wall Crossings", value: "\(link.wallCrossings)", accent: link.isThroughWall ? .orange : .mint)
            }

            Text("At 2.44 GHz, r₁ = √(λ·d₁·d₂ / (d₁ + d₂)). When a person steps within r₁ of the emitter-to-phone line, dielectric absorption (~65% water) shadows the primary wavefront and boosts multipath variance — even behind drywall.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var csiBridgeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Tier-2 Wi-Fi CSI Bridge (Optional ESP32-S3)", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(appState.csiBridge.isConnected ? "LIVE" : "OFF")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(appState.csiBridge.isConnected ? .mint : .secondary)
            }

            Text("Stock iOS blocks raw Wi-Fi OFDM subcarriers. Connect an optional ESP32-S3 CSI relay over local WebSocket to fuse 52-subcarrier Wi-Fi CSI directly into the same AR floorplan.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            HStack {
                TextField("ws://host:port/csi", text: $bridgeURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)

                Button(appState.csiBridge.isConnected ? "Stop" : "Connect") {
                    if appState.csiBridge.isConnected {
                        appState.csiBridge.disconnect()
                    } else {
                        appState.csiBridge.connect(urlString: bridgeURL)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(appState.csiBridge.isConnected ? .red : .cyan)
            }

            Text("Status: \(appState.csiBridge.statusMessage) • Packets: \(appState.csiBridge.receivedPacketCount)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)

            if !appState.csiBridge.lastSubcarrierAmplitudes.isEmpty {
                Canvas { ctx, size in
                    let amps = appState.csiBridge.lastSubcarrierAmplitudes
                    let maxA = max(1.0, amps.max() ?? 1.0)
                    let barW = max(1.0, size.width / CGFloat(amps.count))
                    for (idx, a) in amps.enumerated() {
                        let h = size.height * CGFloat(a / maxA)
                        let rect = CGRect(x: CGFloat(idx) * barW, y: size.height - h, width: max(1.0, barW - 1), height: h)
                        ctx.fill(Path(rect), with: .color(.mint))
                    }
                }
                .frame(height: 60)
                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func metricBox(title: String, value: String, accent: Color) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.caption, design: .monospaced).weight(.bold))
                .foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
}
