import SwiftUI
import BeyondSightPhysics

/// Tab 2: AR RoomPlan / ARKit Floor Mapping & Live Ambient IoT RF Source Pinning.
struct ScanAndMapView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showingRoomPlanSheet: Bool = false
    @State private var showingFallbackARSheet: Bool = false
    @State private var roomPlanActive: Bool = false
    @State private var fallbackARActive: Bool = false
    @State private var scanError: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    // AR Scan Launch Card
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("AR Room & RF Source Mapping", systemImage: "arkit")
                                .font(.headline)
                            Spacer()
                            Text(RoomPlanCaptureView.isLiDARRoomPlanSupported ? "LiDAR Ready" : "ARKit VIO")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.cyan.opacity(0.2), in: Capsule())
                                .foregroundStyle(.cyan)
                        }

                        Text("Scan your room to map real walls & doors while CoreBluetooth passively fingerprints nearby IoT beacons. Select a beacon below, then tap its spot on the map to lock it.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            if RoomPlanCaptureView.isLiDARRoomPlanSupported {
                                Button {
                                    roomPlanActive = true
                                    showingRoomPlanSheet = true
                                } label: {
                                    Label("Scan with RoomPlan", systemImage: "cube.transparent")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.cyan)
                            }

                            Button {
                                fallbackARActive = true
                                showingFallbackARSheet = true
                            } label: {
                                Label("ARKit Corner Mapper", systemImage: "viewfinder")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }

                        if let scanError {
                            Text(scanError)
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))

                    // Interactive Floorplan for Emitter Pinning
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("TAP MAP TO PIN SELECTED EMITTER")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let selID = appState.selectedEmitterID, let em = appState.emitters[selID] {
                                Text(em.name)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.mint)
                            }
                        }

                        FloorPlanCanvasView(
                            floorPlan: appState.floorPlan,
                            rtiFrame: nil,
                            links: appState.activeLinks,
                            emitters: appState.sortedEmitters,
                            receiverPosition: appState.receiverPosition,
                            trajectory: appState.poseTracker.trajectory,
                            fieldSamples: [],
                            showHeatmap: false,
                            showFresnelZones: true,
                            showFieldDots: false,
                            onTapFloorPoint: { pt in
                                if let selID = appState.selectedEmitterID {
                                    appState.pinEmitter(id: selID, at: pt)
                                }
                            }
                        )
                        .frame(height: 245)
                    }

                    // Discovered 2.4 GHz BLE Emitters
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("LIVE 2.4 GHZ BLE EMITTERS (\(appState.emitters.count))")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.1f pkt/s", appState.bleScanner.packetsPerSecond))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.cyan)
                        }

                        if appState.sortedEmitters.isEmpty {
                            Text("Listening for nearby BLE advertisements… (\(appState.bleScanner.authorizationState))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(appState.sortedEmitters.prefix(20)) { emitter in
                                emitterRow(emitter)
                            }
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))

                    // Bonjour / mDNS Local Wi-Fi IoT Devices
                    VStack(alignment: .leading, spacing: 8) {
                        Text("LOCAL WI-FI IOT (BONJOUR / MDNS — \(appState.localNetwork.discoveredDevices.count))")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)

                        if appState.localNetwork.discoveredDevices.isEmpty {
                            Text("Listening for HomeKit, Matter, Hue, Sonos, AirPlay, Cast, and ESPHome devices on your Wi-Fi network…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(appState.localNetwork.discoveredDevices) { dev in
                                HStack {
                                    Image(systemName: "wifi")
                                        .foregroundStyle(.cyan)
                                    VStack(alignment: .leading) {
                                        Text(dev.name).font(.caption.weight(.semibold))
                                        Text("\(dev.kind.rawValue) • \(dev.serviceType)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
                .padding()
            }
            .navigationTitle("AR Room & RF Sources")
            .navigationBarTitleDisplayMode(.inline)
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
                HStack(spacing: 8) {
                    Image(systemName: iconForKind(emitter.kind))
                        .foregroundStyle(emitter.isUserLocked ? .mint : (emitter.isStationaryAnchor ? .cyan : .secondary))
                        .frame(width: 20)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(emitter.name)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            if emitter.isUserLocked {
                                Text("PINNED")
                                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.mint.opacity(0.2), in: Capsule())
                                    .foregroundStyle(.mint)
                            }
                        }
                        HStack(spacing: 6) {
                            Text("\(emitter.vendor) • \(emitter.kind.rawValue)")
                            if let pos = emitter.position {
                                Text(String(format: "• (%.1f, %.1f)m", pos.x, pos.y))
                                    .foregroundStyle(.cyan)
                            }
                        }
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
            .buttonStyle(.plain)

            Text(String(format: "%.0f dBm", emitter.lastRSSI))
                .font(.system(.caption2, design: .monospaced).weight(.bold))
                .foregroundStyle(.cyan)

            Button {
                appState.toggleAnchorStatus(id: emitter.id)
            } label: {
                Image(systemName: emitter.isStationaryAnchor ? "pin.fill" : "pin.slash")
                    .font(.caption)
                    .foregroundStyle(emitter.isStationaryAnchor ? .mint : .gray)
            }
            .buttonStyle(.bordered)
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isSelected ? Color.cyan.opacity(0.14) : Color.white.opacity(0.03))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(isSelected ? Color.cyan.opacity(0.7) : Color.clear, lineWidth: 1)
                )
        )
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
                Text("Walk slowly around the room so LiDAR captures walls while BLE maps RF sources")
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

                    Button("Finish & Process Room") {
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
                    Button("Clear") {
                        appState.clearManualRoomCorners()
                    }
                    .buttonStyle(.bordered)

                    Button("Drop Room Corner") {
                        appState.addManualRoomCorner()
                    }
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
