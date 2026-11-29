import SwiftUI
import UIKit
import BeyondSightPhysics

/// Tab 2: Clean RoomPlan / ARKit Space Mapper & Emitter Arrangement Manager.
struct ScanAndMapView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showingRoomPlanSheet: Bool = false
    @State private var showingFallbackARSheet: Bool = false
    @State private var roomPlanActive: Bool = false
    @State private var fallbackARActive: Bool = false
    @State private var scanError: String?
    @State private var filterMode: EmitterFilter = .anchors
    @State private var placementTarget: MapPlacementTarget = .phone

    private enum MapPlacementTarget: String, CaseIterable {
        case phone = "This Phone"
        case anchor = "Selected Anchor"
    }

    private enum EmitterFilter: String, CaseIterable {
        case anchors = "Anchors"
        case moved = "Moved"
        case all = "All"
    }

    private var filteredEmitters: [RFEmitter] {
        switch filterMode {
        case .anchors:
            return appState.sortedEmitters.filter { $0.isStationaryAnchor || $0.isUserLocked }
        case .moved:
            return appState.sortedEmitters.filter { $0.mobility != .stationary }
        case .all:
            return appState.sortedEmitters
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    // 1. Scan Actions
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label(
                                appState.floorPlan.walls.isEmpty ? "Map Your Space" : "\(appState.floorPlan.walls.count) Walls Saved",
                                systemImage: "arkit"
                            )
                            .font(.headline)
                            Spacer()
                            if let saved = appState.mapSavedAt {
                                Text(saved.formatted(.relative(presentation: .numeric)))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack(spacing: 10) {
                            if RoomPlanCaptureView.isLiDARRoomPlanSupported {
                                Button {
                                    roomPlanActive = true
                                    showingRoomPlanSheet = true
                                } label: {
                                    Label("LiDAR RoomPlan", systemImage: "cube.transparent")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.cyan)
                            }

                            Button {
                                fallbackARActive = true
                                showingFallbackARSheet = true
                            } label: {
                                Label("ARKit Corners", systemImage: "viewfinder")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }

                        if let scanError {
                            Text(scanError).font(.caption2).foregroundStyle(.red)
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))

                    // 2. Interactive Tap-to-Place Floorplan (Place Phone or Pin Anchor)
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Tap map to place", selection: $placementTarget) {
                            ForEach(MapPlacementTarget.allCases, id: \.self) { target in
                                Text(target.rawValue).tag(target)
                            }
                        }
                        .pickerStyle(.segmented)

                        HStack {
                            Image(systemName: placementTarget == .phone ? "iphone.radiowaves.left.and.right" : "mappin.and.ellipse")
                                .font(.caption)
                                .foregroundStyle(placementTarget == .phone ? .cyan : .mint)
                            if placementTarget == .phone {
                                Text("Tap where you set your phone down to track motion")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if let selID = appState.selectedEmitterID, let em = appState.emitters[selID] {
                                Text("Tap map to pin \(em.name)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.mint)
                            } else {
                                Text("Select an anchor below, then tap map to pin")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }

                        FloorPlanCanvasView(
                            floorPlan: appState.floorPlan,
                            rtiFrame: nil,
                            links: appState.activeLinks,
                            emitters: appState.visibleMapEmitters,
                            receiverPosition: appState.receiverPosition,
                            trajectory: appState.poseTracker.trajectory,
                            showHeatmap: false,
                            showFresnelZones: false,
                            showAllLabels: true,
                            showRadarPulse: false,
                            onTapFloorPoint: { pt in
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                if placementTarget == .phone {
                                    appState.setPhonePosition(at: pt)
                                } else if let selID = appState.selectedEmitterID {
                                    appState.pinEmitter(id: selID, at: pt)
                                }
                            }
                        )
                        .frame(height: 240)
                    }

                    // 3. Clean Filtered RF Sources List
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Filter", selection: $filterMode) {
                            ForEach(EmitterFilter.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)

                        if filteredEmitters.isEmpty {
                            Text(filterMode == .moved
                                 ? "No moved or mobile emitters detected yet. If a tablet or phone shifts position, Beyond Sight updates its spot automatically."
                                 : "Listening for nearby 2.4 GHz BLE devices…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 6)
                        } else {
                            ForEach(filteredEmitters.prefix(16)) { emitter in
                                emitterRow(emitter)
                            }
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))

                    // 4. Local Wi-Fi IoT (Compact)
                    if !appState.localNetwork.discoveredDevices.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Wi-Fi IoT Devices (\(appState.localNetwork.discoveredDevices.count))")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                            ForEach(appState.localNetwork.discoveredDevices.prefix(8)) { dev in
                                HStack {
                                    Image(systemName: "wifi").font(.caption).foregroundStyle(.cyan)
                                    Text(dev.name).font(.caption.weight(.medium))
                                    Spacer()
                                    Text(dev.kind.rawValue).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(12)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    }
                }
                .padding()
            }
            .navigationTitle("Room Map")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        appState.resetMapAndBaselines()
                    } label: {
                        Image(systemName: "trash")
                    }
                }
            }
            .sheet(isPresented: $showingRoomPlanSheet) {
                roomPlanSheet
            }
            .sheet(isPresented: $showingFallbackARSheet) {
                fallbackARSheet
            }
        }
    }

    private func emitterRow(_ emitter: RFEmitter) -> some View {
        let isSelected = appState.selectedEmitterID == emitter.id
        return HStack(spacing: 10) {
            Button {
                appState.selectedEmitterID = emitter.id
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: iconForKind(emitter.kind))
                        .foregroundStyle(emitter.mobility == .mobile ? .purple : (emitter.isUserLocked ? .mint : .cyan))
                        .frame(width: 22)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(emitter.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if emitter.mobility != .stationary {
                                Text(emitter.mobility.rawValue)
                                    .font(.system(size: 9, weight: .bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background((emitter.mobility == .mobile ? Color.purple : Color.orange).opacity(0.22), in: Capsule())
                                    .foregroundStyle(emitter.mobility == .mobile ? .purple : .orange)
                            }
                        }
                        Text("\(emitter.vendor) • \(Int(emitter.lastRSSI)) dBm")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            .buttonStyle(.plain)

            signalBarsView(rssi: emitter.lastRSSI)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                appState.toggleAnchorStatus(id: emitter.id)
            } label: {
                Image(systemName: emitter.isStationaryAnchor ? "pin.fill" : "pin.slash")
                    .font(.caption)
                    .foregroundStyle(emitter.isStationaryAnchor ? .mint : .secondary)
            }
            .buttonStyle(.bordered)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(isSelected ? Color.cyan.opacity(0.14) : Color.white.opacity(0.03))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(isSelected ? Color.cyan.opacity(0.7) : Color.clear, lineWidth: 1))
        )
    }

    private func signalBarsView(rssi: Double) -> some View {
        let level: Int = rssi >= -58 ? 4 : (rssi >= -68 ? 3 : (rssi >= -78 ? 2 : 1))
        return HStack(alignment: .bottom, spacing: 2) {
            ForEach(1...4, id: \.self) { bar in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(bar <= level ? Color.cyan : Color.white.opacity(0.14))
                    .frame(width: 3, height: CGFloat(4 + bar * 3))
            }
        }
    }

    private func iconForKind(_ kind: EmitterKind) -> String {
        switch kind {
        case .smartLight: return "lightbulb.fill"
        case .smartSpeaker: return "hifispeaker.fill"
        case .smartTV: return "tv.fill"
        case .iotPlug: return "powerplug.fill"
        case .routerBeacon: return "wifi.router.fill"
        case .computer: return "laptopcomputer"
        case .appleDevice: return "iphone"
        case .wearable: return "applewatch"
        case .espCSI: return "cpu.fill"
        case .unknown: return "dot.radiowaves.left.and.right"
        }
    }

    private var roomPlanSheet: some View {
        ZStack(alignment: .bottom) {
            RoomPlanCaptureView(
                isScanning: $roomPlanActive,
                onPoseSample: { pt, heading in
                    appState.receiverPosition = pt
                    appState.receiverHeading = heading
                },
                onFloorPlanCaptured: { plan in
                    appState.applyScannedFloorPlan(plan)
                    showingRoomPlanSheet = false
                },
                onError: { err in
                    scanError = err
                    showingRoomPlanSheet = false
                }
            )
            .ignoresSafeArea()

            VStack(spacing: 10) {
                Text("Walk slowly around your space — walls & RF anchors auto-save when done")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())

                HStack(spacing: 16) {
                    Button("Cancel") {
                        roomPlanActive = false
                        showingRoomPlanSheet = false
                    }
                    .buttonStyle(.bordered)

                    Button("Finish & Save Map") {
                        roomPlanActive = false
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                }
            }
            .padding(.bottom, 32)
        }
    }

    private var fallbackARSheet: some View {
        ZStack(alignment: .bottom) {
            FallbackARFloorMapperView(poseTracker: appState.poseTracker, isRunning: $fallbackARActive)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                Text("\(appState.poseTracker.trackingQuality) • Corners: \(appState.manualRoomCorners.count)")
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())

                HStack(spacing: 12) {
                    Button("Clear") { appState.clearManualRoomCorners() }
                        .buttonStyle(.bordered)
                    Button("Drop Corner") { appState.addManualRoomCorner() }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                    Button("Done") {
                        fallbackARActive = false
                        showingFallbackARSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.mint)
                }
            }
            .padding(.bottom, 32)
        }
    }
}
