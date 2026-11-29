import SwiftUI
import BeyondSightPhysics

/// Tab 1: Minimalist Live Apartment RF Motion Radar.
/// Keeps the main screen calm and visual while putting the full Oscilloscope,
/// Path-Loss Fit, and PC Companion Sync 1 tap away in a slide-up sheet.
struct MotionRadarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showFresnel: Bool = false
    @State private var showAllLabels: Bool = false
    @State private var showingLabSheet: Bool = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                // 1. Minimal Single-Line Status Pill
                topStatusHUD

                // 2. Full-Height Calm Radar Canvas
                ZStack(alignment: .topTrailing) {
                    FloorPlanCanvasView(
                        floorPlan: appState.floorPlan,
                        rtiFrame: appState.rtiFrame,
                        links: appState.activeLinks,
                        emitters: appState.visibleMapEmitters,
                        receiverPosition: appState.receiverPosition,
                        trajectory: appState.poseTracker.trajectory,
                        showHeatmap: true,
                        showFresnelZones: showFresnel,
                        showAllLabels: showAllLabels,
                        showRadarPulse: true
                    )

                    Menu {
                        Toggle("Show Fresnel Zones", isOn: $showFresnel)
                        Toggle("Show Device Labels", isOn: $showAllLabels)
                        Divider()
                        Picker("RTI Mode", selection: $appState.rtiMode) {
                            ForEach(RTIMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(12)
                    }

                    if let toast = appState.toastMessage {
                        Text(toast)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 12)
                    }
                }
                .frame(maxHeight: .infinity)

                // 3. Clean 2-Button Bottom Bar
                HStack(spacing: 10) {
                    Button {
                        if appState.isBaselinesLocked {
                            appState.unlockAdaptiveBaseline()
                        } else {
                            appState.saveAndLockBaseline()
                        }
                    } label: {
                        Label(
                            appState.isBaselinesLocked ? "Baseline Saved" : "Save Baseline",
                            systemImage: appState.isBaselinesLocked ? "checkmark.shield.fill" : "scope"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(appState.isBaselinesLocked ? .mint : .cyan)

                    Button {
                        showingLabSheet = true
                    } label: {
                        Label("Signals & Sync", systemImage: "waveform.path.ecg")
                            .font(.subheadline.weight(.semibold))
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
            .navigationTitle("Beyond Sight")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showingLabSheet) {
                PhysicsLabView()
                    .environmentObject(appState)
            }
        }
    }

    private var topStatusHUD: some View {
        let isStill = appState.motionGate.isStationary
        let throughWall = isStill && (appState.rtiFrame?.throughWallDetected ?? false)
        let intensity = isStill ? (appState.rtiFrame?.maxIntensity ?? 0.0) : 0.0
        let hasMotion = intensity >= 0.45
        let accent: Color = !isStill ? .cyan : (throughWall ? .red : (hasMotion ? .orange : .mint))

        return HStack(spacing: 10) {
            Circle()
                .fill(accent)
                .frame(width: 10, height: 10)
                .shadow(color: accent.opacity(0.8), radius: 5)

            Text(
                !isStill
                    ? (appState.motionGate.stillProgress > 0.05 ? "Stabilizing…" : "Set Phone Still")
                    : (throughWall ? "Through-Wall Motion" : (hasMotion ? "Motion Detected" : "Room Quiet"))
            )
            .font(.subheadline.weight(.bold))
            .foregroundStyle(accent)

            Spacer()

            Text("\(appState.activeLinks.count) anchors")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}
