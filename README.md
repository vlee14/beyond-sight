# Beyond Sight

**Passive RF Spatial Mapping, Fresnel Motion Sensing & AR Radio Tomographic Imaging for Stock iOS**

Beyond Sight turns a standard, non-jailbroken iPhone (using only normal permissions and free-account sideloading) into a pocket RF physics lab and passive spatial sensing demo. By combining **ARKit / RoomPlan 3D room geometry** with **continuous passive 2.4 GHz BLE + local network IoT RF sensing**, it maps ambient wireless emitters in 3D space and visualizes real-time human motion—including through drywall—via Radio Tomographic Imaging (RTI) and Fresnel zone disruption.

## Core Physics Demos

1. **AR Room Scan & Synthetic-Aperture Emitter Localization** — Walk around a room with ARKit / LiDAR RoomPlan while scanning ambient BLE IoT beacons (smart bulbs, TVs, speakers, Matter/HomeKit devices). Multi-position RSSI gradients + non-linear least squares pin stationary RF sources directly onto your 3D floor plan.
2. **Fresnel Zone Motion & Through-Wall Radar** — Place your phone still and monitor the 2.4 GHz Fresnel ellipsoids between your phone and mapped stationary emitters (including ones in adjacent rooms). Human bodies absorb and scatter 2.4 GHz RF, producing real-time attenuation dips and variance spikes.
3. **Radio Tomographic Imaging (RTI) Heatmap** — Solves a Tikhonov-regularized inverse problem across all active RF links in real time (`Accelerate`/LAPACK) to render a live 2D/3D RF shadow and motion heatmap over your floor plan.
4. **Live RF Field & Path-Loss Explorer** — Walk the space to paint 3D signal strength pockets, measure real wall attenuation in dB, and compare live readings against the log-distance path-loss model.
5. **Optional Tier-2 CSI Bridge** — Extensible WebSocket/UDP ingest protocol to optionally plug in low-cost ESP32-S3 Wi-Fi CSI nodes later for true subcarrier-level sensing inside the same AR scene.

## Sideloading (Windows & macOS)

No Mac is required to build `.ipa` files: GitHub Actions compiles the native SwiftUI app on a macOS runner and publishes an unsigned `BeyondSight.ipa` artifact ready for **Sideloadly**, **AltStore**, or **SideStore**.

## Project Structure (Planned)

- `packages/BeyondSightPhysics/` — Pure Swift math & DSP engine (path-loss localization, Kalman filtering, Fresnel weights, Tikhonov RTI & VRTI solver, physics simulator)
- `ios/` — Native SwiftUI + ARKit + RoomPlan + CoreBluetooth + Bonjour app (`project.yml` for XcodeGen)
- `sim/` — Python physics validation & synthetic RF benchmark scripts
- `.github/workflows/` — Automated macOS Xcode build & `.ipa` artifact packaging
