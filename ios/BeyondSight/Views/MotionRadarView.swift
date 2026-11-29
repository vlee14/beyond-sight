import SwiftUI
import UIKit
import BeyondSightPhysics

/// Tab 1: Full-Bleed Glassmorphic 2D / 3D Spatial RF Motion Radar.
struct MotionRadarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var is3DMode: Bool = true
    @State private var showFresnel: Bool = false
    @State private var showAllLabels: Bool = false
    @State private var showingLabSheet: Bool = false

    var body: some View {
        ZStack {
            // 1. Edge-to-Edge Spatial Radar Canvas (3D SceneKit or 2D Blueprint)
            Group {
                if is3DMode {
                    FloorPlan3DSceneView(
                        floorPlan: appState.floorPlan,
                        rtiFrame: appState.rtiFrame,
                        links: appState.activeLinks,
                        emitters: appState.visibleMapEmitters,
                        receiverPosition: appState.receiverPosition,
                        isArmed: appState.motionGate.isStationary
                    )
                } else {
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
                }
            }
            .ignoresSafeArea(edges: .top)

            // 2. Floating Glassmorphic HUD Overlay
            VStack(spacing: 10) {
                // Top Glass Bar: Status + Confidence Ring + 2D/3D + Menu
                HStack(spacing: 10) {
                    topStatusGlassPill

                    Spacer(minLength: 4)

                    // 2D / 3D Segmented Glass Switcher
                    HStack(spacing: 2) {
                        dimensionButton(title: "2D", active: !is3DMode) { is3DMode = false }
                        dimensionButton(title: "3D", active: is3DMode) { is3DMode = true }
                    }
                    .padding(3)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.8))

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
                        Image(systemName: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.14), lineWidth: 0.8))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)

                if let toast = appState.toastMessage {
                    Text(toast)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.cyan.opacity(0.45), lineWidth: 1))
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                Spacer()

                // Floating Bottom Glass Action Dock
                HStack(spacing: 10) {
                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        if appState.isBaselinesLocked {
                            appState.unlockAdaptiveBaseline()
                        } else if appState.baselineCountdownSeconds != nil {
                            // Second tap locks immediately without waiting for the 5s step-away timer
                            appState.saveAndLockBaseline()
                        } else {
                            appState.beginBaselineCountdown(seconds: 5)
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: appState.isBaselinesLocked
                                ? "checkmark.shield.fill"
                                : (appState.baselineCountdownSeconds != nil ? "figure.walk" : "scope"))
                            Text(appState.isBaselinesLocked
                                ? "Baseline Saved"
                                : (appState.baselineCountdownSeconds.map { "Step Away (\($0)s) • Tap: Now" } ?? "Save Baseline"))
                                .fontWeight(.semibold)
                        }
                        .font(.subheadline)
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(
                            LinearGradient(
                                colors: appState.isBaselinesLocked
                                    ? [Color.mint, Color(red: 0.18, green: 0.85, blue: 0.68)]
                                    : (appState.baselineCountdownSeconds != nil
                                        ? [Color.orange, Color.yellow]
                                        : [Color.cyan, Color(red: 0.22, green: 0.74, blue: 0.98)]),
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        showingLabSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "waveform.path.ecg")
                            Text("Signals")
                                .fontWeight(.semibold)
                        }
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        .sheet(isPresented: $showingLabSheet) {
            PhysicsLabView()
                .environmentObject(appState)
        }
    }

    private func dimensionButton(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            withAnimation(.easeInOut(duration: 0.2)) { action() }
        } label: {
            Text(title)
                .font(.caption.weight(.bold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(active ? Color.cyan.opacity(0.28) : Color.clear, in: Capsule())
                .foregroundStyle(active ? .cyan : .secondary)
        }
        .buttonStyle(.plain)
    }

    private var topStatusGlassPill: some View {
        let isStill = appState.motionGate.isStationary
        let throughWall = isStill && (appState.rtiFrame?.throughWallDetected ?? false)
        let confidence = isStill ? (appState.rtiFrame?.confidence ?? 0.0) : appState.motionGate.stillProgress
        let hasMotion = isStill && (appState.rtiFrame?.peakPosition != nil)
        let accent: Color = !isStill ? .cyan : (throughWall ? .red : (hasMotion ? .orange : .mint))

        return HStack(spacing: 10) {
            // Circular Progress / Confidence Ring
            ZStack {
                Circle()
                    .stroke(accent.opacity(0.22), lineWidth: 2.5)
                    .frame(width: 24, height: 24)
                Circle()
                    .trim(from: 0, to: CGFloat(max(0.08, min(1.0, confidence))))
                    .stroke(accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 24, height: 24)
                Circle()
                    .fill(accent)
                    .frame(width: 7, height: 7)
            }

            VStack(alignment: .leading, spacing: 1) {
                let target = appState.rtiFrame?.target
                Text(
                    !isStill
                        ? (appState.motionGate.stillProgress > 0.05 ? "Stabilizing…" : "Set Phone Still")
                        : (throughWall ? "Through-Wall" : (hasMotion ? (target?.classification ?? "Motion") : "Room Quiet"))
                )
                .font(.caption.weight(.bold))
                .foregroundStyle(accent)

                Text(
                    hasMotion
                        ? (target.map { String(format: "%.1f×%.1fm • %d%%", $0.semiMajorMeters * 2, $0.semiMinorMeters * 2, Int(confidence * 100)) }
                            ?? "\(Int(confidence * 100))% conf • \(appState.activeLinks.count) links")
                        : "\(appState.activeLinks.count) anchors"
                )
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .stroke(throughWall ? Color.red.opacity(0.65) : Color.white.opacity(0.14), lineWidth: 1)
        )
    }
}
