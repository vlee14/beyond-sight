import SwiftUI
import BeyondSightPhysics

/// Tab 1: Live Radio Tomographic Imaging (RTI) & Through-Wall Motion Radar.
struct MotionRadarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showFresnel: Bool = true
    @State private var showGroundTruth: Bool = true

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    // Mode switcher: Sandbox Physics Demo vs Live iPhone Sensors
                    Picker("Sensor Mode", selection: Binding(
                        get: { appState.isSandboxMode },
                        set: { appState.setSandboxMode($0) }
                    )) {
                        Text("Physics Sandbox").tag(true)
                        Text("Live 2.4 GHz BLE").tag(false)
                    }
                    .pickerStyle(.segmented)

                    // Status & Through-Wall Alert Banner
                    alertStatusCard

                    // Main Interactive 2D Floorplan + RTI Heatmap
                    FloorPlanCanvasView(
                        floorPlan: appState.floorPlan,
                        rtiFrame: appState.rtiFrame,
                        links: appState.activeLinks,
                        emitters: appState.stationaryAnchors,
                        receiverPosition: appState.receiverPosition,
                        trajectory: appState.poseTracker.trajectory,
                        fieldSamples: [],
                        simulatedHuman: appState.simulatedHumanPosition,
                        showHeatmap: true,
                        showFresnelZones: showFresnel,
                        showFieldDots: false,
                        showGroundTruthHuman: appState.isSandboxMode && showGroundTruth,
                        onTapFloorPoint: { pt in
                            if appState.isSandboxMode {
                                appState.setSimulatedHuman(at: pt)
                            }
                        }
                    )
                    .frame(height: 310)

                    if appState.isSandboxMode {
                        Text("Tap anywhere on the floorplan (even behind the drywall at x=4m) to place the virtual human, or resume patrol.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    // RTI Solver Controls
                    VStack(spacing: 10) {
                        HStack {
                            Text("RTI Reconstruction Mode")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Menu {
                                ForEach(RTIMode.allCases, id: \.self) { mode in
                                    Button(mode.rawValue) {
                                        appState.rtiMode = mode
                                    }
                                }
                            } label: {
                                Label(appState.rtiMode.rawValue, systemImage: "waveform.path.ecg")
                                    .font(.caption.weight(.semibold))
                            }
                        }

                        HStack(spacing: 10) {
                            Button {
                                if appState.isBaselinesLocked {
                                    appState.unlockAdaptiveBaseline()
                                } else {
                                    appState.calibrateEmptyRoomBaseline()
                                }
                            } label: {
                                Label(
                                    appState.isBaselinesLocked ? "Baseline Locked" : "Lock Empty Baseline",
                                    systemImage: appState.isBaselinesLocked ? "lock.fill" : "scope"
                                )
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(appState.isBaselinesLocked ? .mint : .cyan)

                            Toggle("Fresnel", isOn: $showFresnel)
                                .toggleStyle(.button)
                                .font(.caption.weight(.semibold))

                            if appState.isSandboxMode {
                                Toggle("Auto Patrol", isOn: $appState.sandboxAutoWalk)
                                    .toggleStyle(.button)
                                    .font(.caption.weight(.semibold))
                            }
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))

                    // Active Links Breakdown
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("ACTIVE FRESNEL LINKS (\(appState.activeLinks.count))")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if appState.isSandboxMode {
                                Toggle("Show Ground Truth", isOn: $showGroundTruth)
                                    .font(.caption)
                                    .labelsHidden()
                                Text("Ground Truth")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if appState.activeLinks.isEmpty {
                            Text("No stationary anchors positioned yet. Open the AR Map tab to scan your room and pin ambient BLE IoT beacons.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                        } else {
                            ForEach(appState.activeLinks.prefix(6)) { link in
                                linkRow(link)
                            }
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
                .padding()
            }
            .navigationTitle("Beyond Sight")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var alertStatusCard: some View {
        let throughWall = appState.rtiFrame?.throughWallDetected ?? false
        let peakVal = appState.rtiFrame?.maxIntensity ?? 0.0
        let hasMotion = peakVal >= 0.35

        return HStack(spacing: 12) {
            Circle()
                .fill(throughWall ? Color.red : (hasMotion ? Color.orange : Color.mint))
                .frame(width: 12, height: 12)

            VStack(alignment: .leading, spacing: 2) {
                Text(
                    throughWall
                        ? "THROUGH-WALL RF MOTION DETECTED"
                        : (hasMotion ? "IN-ROOM FRESNEL DISRUPTION" : "RF FIELD QUIET / CALIBRATED")
                )
                .font(.caption.weight(.bold))
                .foregroundStyle(throughWall ? .red : (hasMotion ? .orange : .mint))

                Text(appState.statusBanner)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(String(format: "%.2f", peakVal))
                    .font(.system(.subheadline, design: .monospaced).weight(.bold))
                Text(appState.isSandboxMode ? "SIM" : (appState.motionGate.isStationary ? "IMU STILL" : "MOVING"))
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(appState.motionGate.isStationary || appState.isSandboxMode ? .cyan : .yellow)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(throughWall ? Color.red.opacity(0.14) : Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(throughWall ? Color.red.opacity(0.6) : Color.white.opacity(0.12), lineWidth: 1)
                )
        )
    }

    private func linkRow(_ link: RFLinkState) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(link.emitterName)
                        .font(.caption.weight(.semibold))
                    if link.isThroughWall {
                        Text("\(link.wallCrossings) WALL")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.22), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                Text(String(format: "RSSI %.0f dBm • Δ %.1f dB • σ %.1f dB • r₁ %.2fm", link.rawRSSI, link.attenuationDB, link.rollingVariance.squareRoot(), link.maxFresnelRadiusMeters))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(String(format: "Z=%.1f", link.motionZScore))
                .font(.system(.caption, design: .monospaced).weight(.bold))
                .foregroundStyle(link.motionZScore >= 2.2 ? .red : (link.motionZScore >= 1.3 ? .yellow : .cyan))
        }
        .padding(.vertical, 4)
    }
}
