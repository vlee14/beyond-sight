import SwiftUI
import UIKit
import BeyondSightPhysics

/// Tab 4: Walk-Around RF Field Painter, Live Wall-Attenuation Meter & JSON Session Export.
struct RFFieldExplorerView: View {
    @EnvironmentObject private var appState: AppState
    @State private var copiedToast: Bool = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    // Spatial RF Field Map
                    FloorPlanCanvasView(
                        floorPlan: appState.floorPlan,
                        rtiFrame: nil,
                        links: [],
                        emitters: appState.stationaryAnchors,
                        receiverPosition: appState.receiverPosition,
                        trajectory: appState.poseTracker.trajectory,
                        fieldSamples: appState.fieldSamples,
                        simulatedHuman: nil,
                        showHeatmap: false,
                        showFresnelZones: false,
                        showFieldDots: true,
                        showGroundTruthHuman: false
                    )
                    .frame(height: 270)

                    // Empirical Path-Loss & Wall Attenuation Fit Card
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("Empirical Path-Loss & Wall Loss Fit", systemImage: "chart.xyaxis.line")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.cyan)
                            Spacer()
                            Button("Refit") {
                                appState.recomputePathLossFit()
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                        }

                        if let fit = appState.pathLossFit {
                            HStack(spacing: 10) {
                                statTile(label: "P₀ @ 1m", value: String(format: "%.1f dBm", fit.p0At1m), color: .cyan)
                                statTile(label: "Exponent n", value: String(format: "%.2f", fit.pathLossExponent), color: .mint)
                                statTile(label: "Wall Loss", value: String(format: "%.1f dB", fit.wallAttenuationDB), color: .orange)
                                statTile(label: "RMSE", value: String(format: "%.1f dB", fit.rmseDB), color: .white)
                            }
                            Text("Model: P(d) = P₀ − 10·n·log₁₀(d) − L_wall · N_walls fitted across \(fit.sampleCount) spatial points. Free space has n = 2.0; indoor rooms typically measure n = 2.2–3.1 and drywall ≈ 2.5–4.0 dB/wall.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Walk across the room (and behind a wall if possible) while tracking a selected emitter to fit live path-loss exponent n and dB wall attenuation.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))

                    // Export Data Card
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Export RF Session Telemetry", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))

                        Text("Copy the full floorplan, localized emitter coordinates, active Fresnel links, and \(appState.fieldSamples.count) field samples as JSON for offline analysis.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Button {
                                UIPasteboard.general.string = appState.exportSessionJSON()
                                copiedToast = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                    copiedToast = false
                                }
                            } label: {
                                Label(copiedToast ? "Copied JSON!" : "Copy Session JSON", systemImage: copiedToast ? "checkmark.circle.fill" : "doc.on.doc")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(copiedToast ? .mint : .cyan)

                            ShareLink(item: appState.exportSessionJSON()) {
                                Label("Share", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
                .padding()
            }
            .navigationTitle("RF Field Explorer")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func statTile(label: String, value: String, color: Color) -> some View {
        VStack(spacing: 3) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.caption, design: .monospaced).weight(.bold))
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
}
