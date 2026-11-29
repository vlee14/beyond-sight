import SwiftUI
import UIKit
import BeyondSightPhysics

/// Tab 3: Local PC Log Sync, Live RF Oscilloscope, Path-Loss Fit & Optional ESP32-S3 CSI Bridge.
struct PhysicsLabView: View {
    @EnvironmentObject private var appState: AppState
    @State private var bridgeURL: String = "ws://192.168.1.50:8765/csi"
    @State private var showCSISection: Bool = false
    @State private var copiedURL: Bool = false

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
                    // 1. Local PC Telemetry Sync Server
                    localSyncCard

                    // 2. Live Oscilloscope for Selected Link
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

                    if let link = inspectedLink {
                        oscilloscopeCard(link: link)
                    } else {
                        Text("Listening for live 2.4 GHz BLE links…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding()
                    }

                    // 3. Empirical Path-Loss & Wall Loss Fit
                    pathLossCard

                    // 4. Optional Tier-2 ESP32-S3 CSI Bridge (Collapsible)
                    DisclosureGroup("Optional ESP32-S3 Wi-Fi CSI Bridge", isExpanded: $showCSISection) {
                        csiBridgeContent
                            .padding(.top, 8)
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                .padding()
            }
            .navigationTitle("Lab & PC Sync")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var localSyncCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("PC Log Fetch Server", systemImage: "laptopcomputer.and.iphone")
                    .font(.headline)
                Spacer()
                Circle()
                    .fill(appState.syncServer.isRunning ? Color.mint : Color.red)
                    .frame(width: 9, height: 9)
                Text(appState.syncServer.isRunning ? "ONLINE" : "OFF")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(appState.syncServer.isRunning ? .mint : .red)
            }

            // Highlighted URL for fetch_logs.py
            HStack {
                Text(appState.syncServer.serverURL)
                    .font(.system(.subheadline, design: .monospaced).weight(.bold))
                    .foregroundStyle(.cyan)
                    .lineLimit(1)
                Spacer()
                Button(copiedURL ? "Copied" : "Copy") {
                    UIPasteboard.general.string = appState.syncServer.serverURL
                    copiedURL = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedURL = false }
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
            }
            .padding(10)
            .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))

            Text("On your PC (same Wi-Fi), run:\npython tools/fetch_logs.py \(appState.syncServer.serverURL)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Toggle("Record", isOn: Binding(
                    get: { appState.telemetryLogger.isRecording },
                    set: { appState.telemetryLogger.setRecording($0) }
                ))
                .toggleStyle(.button)
                .font(.caption.weight(.semibold))

                Text("\(appState.telemetryLogger.eventCount) events")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)

                Spacer()

                Button("Clear") {
                    appState.telemetryLogger.clear()
                }
                .font(.caption)
                .buttonStyle(.bordered)

                ShareLink(item: appState.exportSessionJSON()) {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func oscilloscopeCard(link: RFLinkState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(link.emitterName).font(.headline)
                    Text(String(format: "2.44 GHz RSSI • Fresnel r₁ = %.2fm • %d walls", link.maxFresnelRadiusMeters, link.wallCrossings))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(String(format: "%.0f dBm", link.rawRSSI))
                    .font(.system(.title3, design: .monospaced).weight(.bold))
                    .foregroundStyle(.cyan)
            }

            Canvas { ctx, size in
                let hist = link.recentRSSIHistory
                let minDB = -98.0
                let maxDB = -42.0
                func yPos(_ db: Double) -> CGFloat {
                    let norm = max(0.0, min(1.0, (db - minDB) / (maxDB - minDB)))
                    return size.height * (1.0 - CGFloat(norm))
                }

                for db in stride(from: -90.0, through: -50.0, by: 10.0) {
                    let y = yPos(db)
                    var g = Path()
                    g.move(to: CGPoint(x: 0, y: y))
                    g.addLine(to: CGPoint(x: size.width, y: y))
                    ctx.stroke(g, with: .color(.white.opacity(0.08)), lineWidth: 0.7)
                }

                let baseY = yPos(link.baselineRSSI)
                var basePath = Path()
                basePath.move(to: CGPoint(x: 0, y: baseY))
                basePath.addLine(to: CGPoint(x: size.width, y: baseY))
                ctx.stroke(basePath, with: .color(.mint.opacity(0.65)), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))

                guard hist.count >= 2 else { return }
                var trace = Path()
                var area = Path()
                for (idx, val) in hist.enumerated() {
                    let x = size.width * CGFloat(idx) / CGFloat(max(1, hist.count - 1))
                    let y = yPos(val)
                    if idx == 0 {
                        trace.move(to: CGPoint(x: x, y: y))
                        area.move(to: CGPoint(x: x, y: size.height))
                        area.addLine(to: CGPoint(x: x, y: y))
                    } else {
                        trace.addLine(to: CGPoint(x: x, y: y))
                        area.addLine(to: CGPoint(x: x, y: y))
                    }
                }
                area.addLine(to: CGPoint(x: size.width, y: size.height))
                area.closeSubpath()
                let traceColor: Color = link.motionZScore >= 2.5 ? .red : .cyan
                ctx.fill(
                    area,
                    with: .linearGradient(
                        Gradient(colors: [traceColor.opacity(0.30), traceColor.opacity(0.0)]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )
                ctx.stroke(trace, with: .color(traceColor), lineWidth: 2.2)
            }
            .frame(height: 135)
            .background(Color(red: 0.03, green: 0.05, blue: 0.09), in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 8) {
                metricBox(title: "Shadow Δ", value: String(format: "%.1f dB", link.attenuationDB), accent: .orange)
                metricBox(title: "Jitter σ", value: String(format: "%.1f dB", link.rollingVariance.squareRoot()), accent: .yellow)
                metricBox(title: "Motion Z", value: String(format: "%.1f", link.motionZScore), accent: link.motionZScore >= 2.2 ? .red : .mint)
                metricBox(title: "Rate", value: String(format: "%.1f Hz", link.packetRateHz), accent: .cyan)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var pathLossCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Wall Attenuation & Path-Loss Fit", systemImage: "chart.xyaxis.line")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("Refit") { appState.recomputePathLossFit() }
                    .font(.caption)
                    .buttonStyle(.bordered)
            }

            if let fit = appState.pathLossFit {
                HStack(spacing: 8) {
                    metricBox(title: "P₀ @ 1m", value: String(format: "%.1f", fit.p0At1m), accent: .cyan)
                    metricBox(title: "Exp n", value: String(format: "%.2f", fit.pathLossExponent), accent: .mint)
                    metricBox(title: "Wall Loss", value: String(format: "%.1f dB", fit.wallAttenuationDB), accent: .orange)
                    metricBox(title: "RMSE", value: String(format: "%.1f dB", fit.rmseDB), accent: .white)
                }
            } else {
                Text("Walk around while scanning to fit empirical indoor exponent n and drywall attenuation in dB/wall.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var csiBridgeContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Connect an external ESP32-S3 CSI relay over local WebSocket to fuse 52-subcarrier Wi-Fi CSI into the radar.")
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
            Text("\(appState.csiBridge.statusMessage) • \(appState.csiBridge.receivedPacketCount) packets")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    private func metricBox(title: String, value: String, accent: Color) -> some View {
        VStack(spacing: 3) {
            Text(title).font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            Text(value).font(.system(.caption, design: .monospaced).weight(.bold)).foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
}
