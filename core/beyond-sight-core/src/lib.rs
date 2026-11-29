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

#[cfg(feature = "uniffi-native")]
uniffi::setup_scaffolding!();

/// Cross-platform thread-safe RF Physics Engine exported to Swift (iOS), Kotlin (Android), and WebAssembly (Web).
#[cfg_attr(feature = "uniffi-native", derive(uniffi::Object))]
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
        if let Ok(mut st) = self.state.lock() {
            st.set_floor_plan(plan);
            return true;
        }
        false
    }

    pub fn set_receiver_pos(&self, x: f64, y: f64) {
        if let Ok(mut st) = self.state.lock() {
            st.set_receiver_position(Point2D::new(x, y));
        }
    }

    pub fn set_tuning(&self, use_median3: bool, min_rssi: f64, noise_floor_db: f64) {
        if let Ok(mut st) = self.state.lock() {
            st.configure(use_median3, min_rssi, noise_floor_db);
        }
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
        if let Ok(mut st) = self.state.lock() {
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
        }
        String::new()
    }

    pub fn pin(&self, emitter_id: &str, x: f64, y: f64) {
        if let Ok(mut st) = self.state.lock() {
            st.pin_emitter(emitter_id, x, y);
        }
    }

    pub fn toggle_anchor_flag(&self, emitter_id: &str) {
        if let Ok(mut st) = self.state.lock() {
            st.toggle_anchor(emitter_id);
        }
    }

    pub fn lock(&self) {
        if let Ok(mut st) = self.state.lock() {
            st.lock_baselines();
        }
    }

    pub fn unlock(&self) {
        if let Ok(mut st) = self.state.lock() {
            st.unlock_baselines();
        }
    }

    pub fn tick_json(&self, mode: &str, timestamp: f64, phone_stationary: bool) -> String {
        if let Ok(mut st) = self.state.lock() {
            let payload = st.tick_rti(mode, timestamp, phone_stationary);
            return serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_string());
        }
        "{}".to_string()
    }

    pub fn export_json(&self) -> String {
        if let Ok(st) = self.state.lock() {
            return serde_json::to_string(&st.export_snapshot()).unwrap_or_else(|_| "{}".to_string());
        }
        "{}".to_string()
    }

    pub fn import_json(&self, json: &str) -> bool {
        let Ok(snap) = serde_json::from_str::<WorkspaceSnapshot>(json) else {
            return false;
        };
        if let Ok(mut st) = self.state.lock() {
            st.import_snapshot(snap);
            return true;
        }
        false
    }
}

// MARK: - UniFFI Export (Swift iOS + Kotlin Android)
#[cfg(feature = "uniffi-native")]
#[uniffi::export]
pub fn beyond_sight_core_version() -> String {
    BeyondSightEngine::version_string()
}

#[cfg(feature = "uniffi-native")]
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

        // Verify persistence roundtrip
        let saved = eng.export_json();
        let eng2 = BeyondSightEngine::create();
        assert!(eng2.import_json(&saved));
    }
}
