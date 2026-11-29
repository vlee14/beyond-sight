import SwiftUI
import BeyondSightPhysics

/// Tab 1: High-Clarity Live Apartment RF Motion Radar.
struct MotionRadarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showFresnel: Bool = true
    @State private var showAllLabels: Bool = false

    private var disruptedLinks: [RFLinkState] {
        appState.activeLinks.filter { $0.motionZScore >= 1.6 }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                // 1. Clean Top Motion HUD
                topStatusHUD

                // 2. Hero Interactive Apartment Radar Canvas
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

                    // Compact Layer Menu Pill
                    Menu {
                        Toggle("Show Fresnel Zones", isOn: $showFresnel)
                        Toggle("Show All Labels", isOn: $showAllLabels)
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
                            .padding(9)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .padding(12)

                    // Subtle toast pill when baseline saved or emitter moves
                    if let toast = appState.toastMessage {
                        Text(toast)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.cyan.opacity(0.5), lineWidth: 1))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 12)
                    }
                }
                .frame(maxHeight: .infinity)

                // 3. Compact Live Activity Strip (only what actually matters right now)
                liveHighlightsStrip

                // 4. Primary Action Bar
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
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(appState.isBaselinesLocked ? .mint : .cyan)

                    Button {
                        appState.saveWorkspaceToDisk()
                    } label: {
                        Label("Save Map", systemImage: "square.and.arrow.down")
                            .font(.subheadline.weight(.semibold))
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
            .navigationTitle("Beyond Sight")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var topStatusHUD: some View {
        let isStill = appState.motionGate.isStationary
        let throughWall = isStill && (appState.rtiFrame?.throughWallDetected ?? false)
        let intensity = isStill ? (appState.rtiFrame?.maxIntensity ?? 0.0) : 0.0
        let hasMotion = intensity >= 0.45
        let accent: Color = !isStill ? .cyan : (throughWall ? .red : (hasMotion ? .orange : .mint))

        return HStack(spacing: 12) {
            Circle()
                .fill(accent)
                .frame(width: 11, height: 11)
                .shadow(color: accent.opacity(0.8), radius: 6)

            VStack(alignment: .leading, spacing: 2) {
                Text(
                    !isStill
                        ? "Set Phone Still to Sense"
                        : (throughWall ? "Through-Wall Motion" : (hasMotion ? "Motion Detected" : "Room Quiet"))
                )
                .font(.subheadline.weight(.bold))
                .foregroundStyle(accent)

                HStack(spacing: 6) {
                    Text("\(appState.activeLinks.count) anchors")
                    if !appState.floorPlan.walls.isEmpty {
                        Text("• \(appState.floorPlan.walls.count) walls")
                    }
                    if let saved = appState.baselineSavedAt {
                        Text("• Base \(saved.formatted(.relative(presentation: .numeric)))")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer()

            // Clean Motion Energy / Stabilizing Meter Bar
            VStack(alignment: .trailing, spacing: 4) {
                Text(isStill ? "ARMED" : (appState.motionGate.stillProgress > 0.05 ? "STABILIZING" : "MOVING"))
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(isStill ? .mint : .cyan)

                ProgressView(value: isStill ? min(1.0, intensity / 1.5) : appState.motionGate.stillProgress)
                    .progressViewStyle(.linear)
                    .tint(accent)
                    .frame(width: 64)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(throughWall ? Color.red.opacity(0.6) : Color.white.opacity(0.1), lineWidth: 1)
        )
    }

    private var liveHighlightsStrip: some View {
        let moved = appState.relocatedOrMobileEmitters
        return Group {
            if !disruptedLinks.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(disruptedLinks.prefix(4)) { link in
                            HStack(spacing: 6) {
                                Image(systemName: link.isThroughWall ? "rectangle.split.2x1.fill" : "waveform.path.ecg")
                                    .font(.caption2)
                                    .foregroundStyle(link.isThroughWall ? .red : .orange)
                                Text(link.emitterName)
                                    .font(.caption.weight(.semibold))
                                Text(String(format: "Z %.1f", link.motionZScore))
                                    .font(.system(.caption2, design: .monospaced).weight(.bold))
                                    .foregroundStyle(.orange)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                    }
                }
            } else if !moved.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(moved.prefix(3)) { em in
                            HStack(spacing: 6) {
                                Image(systemName: em.mobility == .mobile ? "figure.walk" : "arrow.triangle.2.circlepath")
                                    .font(.caption2)
                                    .foregroundStyle(em.mobility == .mobile ? .purple : .orange)
                                Text("\(em.name) • \(em.mobility.rawValue)")
                                    .font(.caption.weight(.medium))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.purple.opacity(0.14), in: Capsule())
                        }
                    }
                }
            } else if appState.floorPlan.walls.isEmpty {
                Text("Open Room Map to scan your apartment walls and pin nearby IoT anchors.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
