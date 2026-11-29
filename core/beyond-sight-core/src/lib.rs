pub mod arrangement;
pub mod engine;
pub mod geometry;
pub mod link_processor;
pub mod localizer;
pub mod rti;
pub mod types;

use std::sync::Mutex;
use crate::engine::CoreState;
use crate::types::{FloorPlan, Point2D, WorkspaceSnapshot};

#[cfg(all(feature = "uniffi-native", not(feature = "wasm")))]
uniffi::setup_scaffolding!();

/// Cross-platform thread-safe RF Physics Engine exported to Swift (iOS), Kotlin (Android), and WebAssembly (Web).
#[cfg_attr(all(feature = "uniffi-native", not(feature = "wasm")), derive(uniffi::Object))]
#[cfg_attr(feature = "wasm", wasm_bindgen::prelude::wasm_bindgen)]
pub struct BeyondSightEngine {
    state: Mutex<CoreState>,
}

impl Default for BeyondSightEngine {
    fn default() -> Self {
        Self::new()
    }
}

// Core native implementation (shared by UniFFI, WASM, and Rust unit tests)
impl BeyondSightEngine {
    fn lock_state(&self) -> std::sync::MutexGuard<'_, CoreState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn create() -> Self {
        Self {
            state: Mutex::new(CoreState::default()),
        }
    }

    pub fn version_string() -> String {
        format!("beyond-sight-core/{}", env!("CARGO_PKG_VERSION"))
    }

    pub fn set_floor_plan_str(&self, json: &str) -> bool {
        let Ok(plan) = serde_json::from_str::<FloorPlan>(json) else {
            return false;
        };
        self.lock_state().set_floor_plan(plan);
        true
    }

    pub fn set_receiver_pos(&self, x: f64, y: f64) {
        self.lock_state().set_receiver_position(Point2D::new(x, y));
    }

    pub fn set_tuning(&self, use_median3: bool, min_rssi: f64, noise_floor_db: f64) {
        self.lock_state().configure(use_median3, min_rssi, noise_floor_db);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn ingest(
        &self,
        emitter_id: String,
        name: String,
        vendor: String,
        kind: String,
        rssi: f64,
        tx_power: f64,
        has_tx_power: bool,
        timestamp: f64,
        phone_stationary: bool,
    ) -> String {
        let tx = if has_tx_power { Some(tx_power) } else { None };
        let mut st = self.lock_state();
        if let Some(upd) = st.ingest_sample(
            emitter_id,
            name,
            vendor,
            kind,
            rssi,
            tx,
            timestamp,
            phone_stationary,
        ) {
            return serde_json::to_string(&upd).unwrap_or_default();
        }
        String::new()
    }

    pub fn pin(&self, emitter_id: &str, x: f64, y: f64) {
        self.lock_state().pin_emitter(emitter_id, x, y);
    }

    pub fn toggle_anchor_flag(&self, emitter_id: &str) {
        self.lock_state().toggle_anchor(emitter_id);
    }

    pub fn lock(&self) {
        self.lock_state().lock_baselines();
    }

    pub fn unlock(&self) {
        self.lock_state().unlock_baselines();
    }

    pub fn tick_json(&self, mode: &str, timestamp: f64, phone_stationary: bool) -> String {
        let mut st = self.lock_state();
        let payload = st.tick_rti(mode, timestamp, phone_stationary);
        serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_string())
    }

    pub fn export_json(&self) -> String {
        let st = self.lock_state();
        serde_json::to_string(&st.export_snapshot()).unwrap_or_else(|_| "{}".to_string())
    }

    pub fn import_json(&self, json: &str) -> bool {
        let Ok(snap) = serde_json::from_str::<WorkspaceSnapshot>(json) else {
            return false;
        };
        self.lock_state().import_snapshot(snap);
        true
    }
}

// MARK: - UniFFI Export (Swift iOS + Kotlin Android)
#[cfg(all(feature = "uniffi-native", not(feature = "wasm")))]
#[uniffi::export]
pub fn beyond_sight_core_version() -> String {
    BeyondSightEngine::version_string()
}

#[cfg(all(feature = "uniffi-native", not(feature = "wasm")))]
#[uniffi::export]
impl BeyondSightEngine {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::create()
    }

    pub fn set_floor_plan_json(&self, json: String) -> bool {
        self.set_floor_plan_str(&json)
    }

    pub fn set_receiver_position(&self, x: f64, y: f64) {
        self.set_receiver_pos(x, y);
    }

    pub fn configure(&self, use_median3: bool, min_rssi: f64, noise_floor_db: f64) {
        self.set_tuning(use_median3, min_rssi, noise_floor_db);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn ingest_sample(
        &self,
        emitter_id: String,
        name: String,
        vendor: String,
        kind: String,
        rssi: f64,
        tx_power: f64,
        has_tx_power: bool,
        timestamp: f64,
        phone_stationary: bool,
    ) -> String {
        self.ingest(
            emitter_id,
            name,
            vendor,
            kind,
            rssi,
            tx_power,
            has_tx_power,
            timestamp,
            phone_stationary,
        )
    }

    pub fn pin_emitter(&self, emitter_id: String, x: f64, y: f64) {
        self.pin(&emitter_id, x, y);
    }

    pub fn toggle_anchor(&self, emitter_id: String) {
        self.toggle_anchor_flag(&emitter_id);
    }

    pub fn lock_baselines(&self) {
        self.lock();
    }

    pub fn unlock_baselines(&self) {
        self.unlock();
    }

    pub fn tick_rti_json(&self, mode: String, timestamp: f64, phone_stationary: bool) -> String {
        self.tick_json(&mode, timestamp, phone_stationary)
    }

    pub fn export_workspace_json(&self) -> String {
        self.export_json()
    }

    pub fn import_workspace_json(&self, json: String) -> bool {
        self.import_json(&json)
    }
}

// MARK: - WebAssembly Export (Browser / Beyond Sight Studio)
#[cfg(feature = "wasm")]
#[wasm_bindgen::prelude::wasm_bindgen]
pub fn beyond_sight_core_version() -> String {
    BeyondSightEngine::version_string()
}

#[cfg(feature = "wasm")]
#[wasm_bindgen::prelude::wasm_bindgen]
impl BeyondSightEngine {
    #[wasm_bindgen::prelude::wasm_bindgen(constructor)]
    pub fn new() -> Self {
        Self::create()
    }

    pub fn set_floor_plan_json(&self, json: String) -> bool {
        self.set_floor_plan_str(&json)
    }

    pub fn set_receiver_position(&self, x: f64, y: f64) {
        self.set_receiver_pos(x, y);
    }

    pub fn configure(&self, use_median3: bool, min_rssi: f64, noise_floor_db: f64) {
        self.set_tuning(use_median3, min_rssi, noise_floor_db);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn ingest_sample(
        &self,
        emitter_id: String,
        name: String,
        vendor: String,
        kind: String,
        rssi: f64,
        tx_power: f64,
        has_tx_power: bool,
        timestamp: f64,
        phone_stationary: bool,
    ) -> String {
        self.ingest(
            emitter_id,
            name,
            vendor,
            kind,
            rssi,
            tx_power,
            has_tx_power,
            timestamp,
            phone_stationary,
        )
    }

    pub fn pin_emitter(&self, emitter_id: String, x: f64, y: f64) {
        self.pin(&emitter_id, x, y);
    }

    pub fn toggle_anchor(&self, emitter_id: String) {
        self.toggle_anchor_flag(&emitter_id);
    }

    pub fn lock_baselines(&self) {
        self.lock();
    }

    pub fn unlock_baselines(&self) {
        self.unlock();
    }

    pub fn tick_rti_json(&self, mode: String, timestamp: f64, phone_stationary: bool) -> String {
        self.tick_json(&mode, timestamp, phone_stationary)
    }

    pub fn export_workspace_json(&self) -> String {
        self.export_json()
    }

    pub fn import_workspace_json(&self, json: String) -> bool {
        self.import_json(&json)
    }
}

#[cfg(all(not(feature = "uniffi-native"), not(feature = "wasm")))]
impl BeyondSightEngine {
    pub fn new() -> Self {
        Self::create()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::{DoorOpening, LiveFramePayload, WallSegment};

    #[test]
    fn test_wall_crossings_and_rti_through_wall() {
        let plan = FloorPlan {
            id: "test".to_string(),
            name: "Two Room".to_string(),
            walls: vec![
                WallSegment { id: "w0".into(), start: Point2D::new(0.0, 0.0), end: Point2D::new(8.0, 0.0), height: 2.6, material: "drywall".into() },
                WallSegment { id: "w1".into(), start: Point2D::new(8.0, 0.0), end: Point2D::new(8.0, 5.0), height: 2.6, material: "drywall".into() },
                WallSegment { id: "w2".into(), start: Point2D::new(8.0, 5.0), end: Point2D::new(0.0, 5.0), height: 2.6, material: "drywall".into() },
                WallSegment { id: "w3".into(), start: Point2D::new(0.0, 5.0), end: Point2D::new(0.0, 0.0), height: 2.6, material: "drywall".into() },
                WallSegment { id: "w4".into(), start: Point2D::new(4.0, 0.0), end: Point2D::new(4.0, 5.0), height: 2.6, material: "drywall".into() },
            ],
            doors: vec![DoorOpening { id: "d0".into(), start: Point2D::new(4.0, 3.7), end: Point2D::new(4.0, 4.5) }],
            objects: vec![],
        };

        let eng = BeyondSightEngine::create();
        assert!(eng.set_floor_plan_str(&serde_json::to_string(&plan).unwrap()));
        eng.set_receiver_pos(1.2, 2.5);

        // Pin two anchors behind the drywall
        eng.ingest("a1".into(), "Office Speaker".into(), "Sonos".into(), "Smart Speaker".into(), -65.0, -58.0, true, 0.0, true);
        eng.pin("a1", 7.2, 2.5);
        eng.ingest("a2".into(), "Desk Plug".into(), "Matter".into(), "IoT Plug / Hub".into(), -67.0, -58.0, true, 0.0, true);
        eng.pin("a2", 7.0, 0.8);

        for step in 1..15 {
            let t = step as f64 * 0.2;
            eng.ingest("a1".into(), "Office Speaker".into(), "Sonos".into(), "Smart Speaker".into(), -65.0, -58.0, true, t, true);
            eng.ingest("a2".into(), "Desk Plug".into(), "Matter".into(), "IoT Plug / Hub".into(), -67.0, -58.0, true, t, true);
        }
        eng.lock();

        // Simulate human body shadowing link a1 by 9 dB behind the drywall
        for step in 15..25 {
            let t = step as f64 * 0.2;
            eng.ingest("a1".into(), "Office Speaker".into(), "Sonos".into(), "Smart Speaker".into(), -74.5, -58.0, true, t, true);
            eng.ingest("a2".into(), "Desk Plug".into(), "Matter".into(), "IoT Plug / Hub".into(), -67.0, -58.0, true, t, true);
        }

        let _ = eng.tick_json("fused", 4.6, true);
        let _ = eng.tick_json("fused", 4.8, true);
        let live_json = eng.tick_json("fused", 5.0, true);
        let payload: LiveFramePayload = serde_json::from_str(&live_json).unwrap();
        assert!(payload.rti_frame.through_wall_detected);
        assert!(payload.rti_frame.max_intensity > 0.32);
        assert!(payload.rti_frame.peak_position.is_some());
        assert!(!payload.rti_frame.motion_trail.is_empty());
        let target = payload.rti_frame.target.as_ref().expect("target footprint should be estimated");
        assert!(target.semi_major_meters >= target.semi_minor_meters);
        assert!(target.footprint_area_m2 > 0.05);
        assert!(!target.classification.is_empty());

        // Verify persistence roundtrip
        let saved = eng.export_json();
        let eng2 = BeyondSightEngine::create();
        assert!(eng2.import_json(&saved));

        // Verify duplicate timestamp solve is idempotent (doesn't corrupt Kalman/temporal state)
        let dup_json = eng.tick_json("fused", 5.0, true);
        let dup_payload: LiveFramePayload = serde_json::from_str(&dup_json).unwrap();
        assert!((dup_payload.rti_frame.max_intensity - payload.rti_frame.max_intensity).abs() < 1e-9);
    }

    #[test]
    fn test_pinned_anchors_and_nan_safety() {
        let eng = BeyondSightEngine::create();
        // NaN / Inf inputs must never panic or poison state
        eng.set_receiver_pos(f64::NAN, f64::INFINITY);
        eng.set_receiver_pos(1.0, 1.0);
        eng.ingest("p1".into(), "Pinned Lamp".into(), "Hue".into(), "Smart Light".into(), -60.0, -59.0, true, 0.0, true);
        eng.pin("p1", 3.5, 2.5);
        eng.pin("p1", f64::NAN, 9.0);
        eng.lock();

        // Simulate strong volatility for 15s near pinned anchor; it must stay pinned & locked
        for step in 1..40 {
            let t = step as f64 * 0.5;
            let rssi = if step % 2 == 0 { -55.0 } else { -78.0 };
            eng.ingest("p1".into(), "Pinned Lamp".into(), "Hue".into(), "Smart Light".into(), rssi, -59.0, true, t, true);
        }

        // Re-setting floorplan must not overwrite pinned emitter position
        let plan = FloorPlan::default();
        assert!(eng.set_floor_plan_str(&serde_json::to_string(&plan).unwrap()));
        let snap: WorkspaceSnapshot = serde_json::from_str(&eng.export_json()).unwrap();
        let p1 = snap.emitters.iter().find(|e| e.id == "p1").unwrap();
        assert_eq!(p1.mobility, "Stationary");
        let pos = p1.position.unwrap();
        assert!((pos.x - 3.5).abs() < 1e-6 && (pos.y - 2.5).abs() < 1e-6);

        // Small max_voxels must terminate safely
        let g = crate::geometry::build_voxel_grid(
            crate::types::FloorBounds { min_x: -5.0, max_x: 5.0, min_y: -5.0, max_y: 5.0 },
            0.3,
            4,
        );
        assert!(g.centers.len() >= 16);
    }

    #[test]
    fn test_signal_cleanup_burst_diversity_and_kalman() {
        let mut proc = crate::link_processor::RFLinkProcessor::default();
        let plan = FloorPlan::default();
        let anchor = crate::types::RFEmitter {
            id: "ble1".into(),
            name: "Smart TV".into(),
            vendor: "Samsung".into(),
            kind: "Smart TV".into(),
            position: Some(Point2D::new(3.0, 0.0)),
            position_uncertainty_meters: 0.5,
            tx_power_at1m: -59.0,
            path_loss_exponent: 2.4,
            is_stationary_anchor: true,
            is_user_locked: true,
            mobility: "Stationary".into(),
            last_rssi: -65.0,
            last_seen_ts: 0.0,
            sample_count: 10,
        };

        // Feed 15 stationary 3-channel bursts (ch37=-65, ch38=-74 deep fade, ch39=-66) within 40ms
        for step in 0..15 {
            let t = step as f64 * 0.3;
            proc.ingest("ble1", -65.0, t, true);
            proc.ingest("ble1", -74.0, t + 0.02, true);
            proc.ingest("ble1", -66.0, t + 0.04, true);
        }
        let quiet_links = proc.evaluate_links(&[anchor.clone()], Point2D::new(0.0, 0.0), &plan, 4.3);
        assert_eq!(quiet_links.len(), 1);
        // Burst diversity + Hampel + 1D Kalman should collapse the 9 dB channel-fade sawtooth
        assert!(quiet_links[0].rolling_variance < 1.5, "Expected low quiet variance, got {}", quiet_links[0].rolling_variance);
        assert!(quiet_links[0].raw_rssi > -67.5, "Expected upper-diversity merge near -65.5 dBm, got {}", quiet_links[0].raw_rssi);
    }
}
