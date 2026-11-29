# Beyond Sight

**Passive RF Spatial Mapping, Fresnel Motion Sensing & AR Radio Tomographic Imaging for Stock iOS**

Beyond Sight turns a standard, non-jailbroken iPhone—using **only normal permissions** and **free-account sideloading**—into a pocket RF physics lab and passive spatial sensing demo. By fusing **ARKit / LiDAR RoomPlan 3D room geometry** with **continuous passive 2.4 GHz BLE + local Bonjour IoT sensing**, it maps ambient wireless emitters in space and visualizes real-time human motion—including behind drywall partitions—via Radio Tomographic Imaging (RTI) and Fresnel zone disruption.

## Core Physics Demos

1. **Motion Radar (RTI & Through-Wall Sensing)** — Solves a Tikhonov-regularized Radio Tomographic Imaging inverse problem (`Woodbury dual Cholesky`, $< 2\text{ ms}$ in pure Swift) across all stationary 2.4 GHz Fresnel links. Supports **Attenuation RTI**, **Variance RTI (no calibration required)**, and **Fused RTI**, plus an interactive **Physics Sandbox** with a virtual human patrolling behind a drywall wall.
2. **AR Room & RF Source Mapping** — Uses Apple's **LiDAR `RoomPlan`** on Pro iPhones (with an automatic **ARKit 6DoF Corner Mapper** fallback on non-LiDAR iPhones) to capture walls, doors, and furniture while CoreBluetooth passively fingerprints ambient IoT beacons (smart bulbs, TVs, speakers, Matter/HomeKit plugs, routers) and locates them via synthetic-aperture Levenberg-Marquardt localization.
3. **RF Physics Lab** — Live 2.44 GHz RSSI oscilloscope, baseline shadow $\Delta\text{dB}$, rolling jitter $\sigma$, motion Z-score, First Fresnel Zone radius $r_1 = \sqrt{\lambda d / 4}$, and an optional **Tier-2 ESP32-S3 Wi-Fi CSI WebSocket Bridge** (`ws://<host>:<port>/csi`) for fusing 52-subcarrier Wi-Fi CSI into the same room map.
4. **RF Field Explorer** — Walk around a room to paint spatial RSSI strength, empirically fit indoor path-loss exponent $n$ and **wall attenuation in dB/wall**, and export session telemetry as JSON.

## Sideloading from Windows (No Mac Required)

Every push to `main` runs [.github/workflows/build-ios.yml](.github/workflows/build-ios.yml) on a GitHub-hosted `macos-15` runner:
1. Runs `python3 sim/validate_rti.py` and `swift test` on `BeyondSightPhysics`.
2. Generates `BeyondSight.xcodeproj` via `xcodegen` and compiles an unsigned `BeyondSight.ipa` (zero paid entitlements).
3. Uploads **`BeyondSight-iOS-IPA`** under the workflow run's **Artifacts** tab.

To install on your iPhone from Windows:
1. Download `BeyondSight-iOS-IPA.zip` from GitHub Actions and extract `BeyondSight.ipa`.
2. Open **Sideloadly** or **AltStore / SideStore** on Windows, connect your iPhone, drag in `BeyondSight.ipa`, and sign with your normal Apple ID.
3. On iPhone: **Settings → General → VPN & Device Management** → Trust your developer profile, then launch **Beyond Sight**!

## Repository Layout

- `packages/BeyondSightPhysics/` — Pure Swift math & DSP library (`GeometryTypes`, `RFTypes`, `EmitterLocalizer`, `RFLinkProcessor`, `RTISolver`, `PathLossAnalyzer`, `RFPhysicsSimulator`) + `XCTest` suite
- `ios/` — Native SwiftUI + ARKit + RoomPlan + CoreBluetooth + CoreMotion + Network iOS 17 app (`project.yml` for XcodeGen)
- `sim/validate_rti.py` — Zero-dependency Python physics validation & ASCII through-wall RTI benchmark
- `.github/workflows/build-ios.yml` — Automated CI test & unsigned `.ipa` builder
