use std::collections::HashMap;
use crate::arrangement::EmitterArrangementTracker;
use crate::geometry::{build_voxel_grid, floor_bounds};
use crate::link_processor::RFLinkProcessor;
use crate::localizer::localize_emitter;
use crate::types::{
    ArrangementUpdate, FloorBounds, FloorPlan, LiveFramePayload, Point2D, RFEmitter, RFSample,
    RTIFrame, WorkspaceSnapshot,
};
use crate::rti::RTISolver;

/// Unified stateful Beyond Sight physics engine shared identically across iOS, Android, and WebAssembly.
pub struct CoreState {
    pub floor_plan: FloorPlan,
    pub receiver_position: Point2D,
    pub emitters: HashMap<String, RFEmitter>,
    pub walk_samples: HashMap<String, Vec<RFSample>>,
    pub link_processor: RFLinkProcessor,
    pub arrangement_tracker: EmitterArrangementTracker,
    pub rti_solver: RTISolver,
    pub min_anchor_rssi: f64,
    pub max_anchors: usize,
    last_loc_ts: f64,
    last_prune_ts: f64,
    cached_grid: Option<(FloorBounds, crate::types::VoxelGrid)>,
}

impl Default for CoreState {
    fn default() -> Self {
        Self {
            floor_plan: FloorPlan::default(),
            receiver_position: Point2D::default(),
            emitters: HashMap::new(),
            walk_samples: HashMap::new(),
            link_processor: RFLinkProcessor::default(),
            arrangement_tracker: EmitterArrangementTracker::default(),
            rti_solver: RTISolver::default(),
            min_anchor_rssi: -83.0,
            max_anchors: 28,
            last_loc_ts: 0.0,
            last_prune_ts: 0.0,
            cached_grid: None,
        }
    }
}

impl CoreState {
    pub fn set_floor_plan(&mut self, plan: FloorPlan) {
        self.floor_plan = plan;
        self.cached_grid = None;
        self.rti_solver.invalidate();
        self.recompute_localizations();
    }

    pub fn set_receiver_position(&mut self, pos: Point2D) {
        if pos.x.is_finite() && pos.y.is_finite() {
            self.receiver_position = pos;
        }
    }

    pub fn configure(&mut self, use_median3: bool, min_rssi: f64, noise_floor_db: f64) {
        self.link_processor.use_median3 = use_median3;
        if noise_floor_db.is_finite() {
            self.link_processor.noise_floor_db = noise_floor_db.clamp(0.5, 6.0);
        }
        if min_rssi.is_finite() {
            self.min_anchor_rssi = min_rssi;
        }
        self.rti_solver.invalidate();
    }

    #[allow(clippy::too_many_arguments)]
    pub fn ingest_sample(
        &mut self,
        emitter_id: String,
        name: String,
        vendor: String,
        kind: String,
        rssi: f64,
        tx_power: Option<f64>,
        timestamp: f64,
        phone_stationary: bool,
    ) -> Option<ArrangementUpdate> {
        if !(rssi > -115.0 && rssi < 0.0) || !timestamp.is_finite() {
            return None;
        }

        let tx = tx_power.filter(|v| v.is_finite()).unwrap_or(-59.0);
        let likely_stationary = matches!(
            kind.as_str(),
            "Smart Light" | "Smart Speaker" | "Smart TV" | "IoT Plug / Hub" | "Router / Mesh" | "Wi-Fi AP" | "ESP32-S3 CSI"
        );
        let rx_pos = self.receiver_position;

        let emitter = self.emitters.entry(emitter_id.clone()).or_insert_with(|| {
            let init_pos = initial_radial_estimate(&emitter_id, rssi, tx, rx_pos);
            if phone_stationary {
                self.arrangement_tracker.seed_baseline(&emitter_id, rssi);
            }
            RFEmitter {
                id: emitter_id.clone(),
                name: name.clone(),
                vendor: vendor.clone(),
                kind: kind.clone(),
                position: Some(init_pos),
                position_uncertainty_meters: 2.4,
                tx_power_at1m: tx,
                path_loss_exponent: 2.4,
                is_stationary_anchor: (likely_stationary || rssi >= -83.0) && kind != "Wearable",
                is_user_locked: false,
                mobility: "Stationary".to_string(),
                last_rssi: rssi,
                last_seen_ts: timestamp,
                sample_count: 0,
            }
        });

        emitter.last_rssi = rssi;
        emitter.last_seen_ts = timestamp;
        emitter.sample_count += 1;
        if emitter.name.starts_with("RF Beacon") && !name.starts_with("RF Beacon") {
            emitter.name = name;
        }

        let update = if emitter.is_user_locked {
            None
        } else {
            self.arrangement_tracker.observe(
                emitter,
                rssi,
                rx_pos,
                timestamp,
                phone_stationary,
            )
        };

        if let Some(ref upd) = update {
            emitter.mobility = upd.mobility.clone();
            if let Some(pos) = upd.updated_position {
                if !emitter.is_user_locked {
                    emitter.position = Some(pos);
                    self.rti_solver.invalidate();
                }
            }
            if let Some(new_mean) = upd.new_baseline_mean {
                self.link_processor.rebaseline(&emitter.id, new_mean);
            }
        }

        self.link_processor
            .ingest(&emitter_id, rssi, timestamp, phone_stationary);

        let entry = self.walk_samples.entry(emitter_id.clone()).or_default();
        let should_push = entry.last().map_or(true, |last| {
            last.receiver_position.distance(self.receiver_position) >= 0.15
                || (timestamp - last.timestamp) >= 0.8
        });
        if should_push {
            entry.push(RFSample {
                emitter_id,
                timestamp,
                rssi,
                receiver_position: self.receiver_position,
                tx_power_hint: tx_power.filter(|v| v.is_finite()),
            });
            if entry.len() > 120 {
                let drop_n = entry.len() - 120;
                entry.drain(0..drop_n);
            }
        }

        if (timestamp - self.last_loc_ts).abs() >= 1.5 {
            self.last_loc_ts = timestamp;
            self.recompute_localizations();
        }

        if (timestamp - self.last_prune_ts).abs() >= 30.0 {
            self.last_prune_ts = timestamp;
            self.prune_stale(timestamp, 300.0);
        }

        update
    }

    pub fn pin_emitter(&mut self, emitter_id: &str, x: f64, y: f64) {
        if !(x.is_finite() && y.is_finite()) {
            return;
        }
        if let Some(em) = self.emitters.get_mut(emitter_id) {
            em.position = Some(Point2D::new(x, y));
            em.position_uncertainty_meters = 0.25;
            em.is_stationary_anchor = true;
            em.is_user_locked = true;
            em.mobility = "Stationary".to_string();
            self.rti_solver.invalidate();
        }
    }

    pub fn toggle_anchor(&mut self, emitter_id: &str) {
        if let Some(em) = self.emitters.get_mut(emitter_id) {
            em.is_stationary_anchor = !em.is_stationary_anchor;
            self.rti_solver.invalidate();
        }
    }

    pub fn lock_baselines(&mut self) {
        self.link_processor.lock_baselines();
        for b in self.link_processor.export_baselines() {
            self.arrangement_tracker.seed_baseline(&b.emitter_id, b.baseline_mean);
        }
    }

    pub fn unlock_baselines(&mut self) {
        self.link_processor.unlock_baselines();
    }

    pub fn active_anchors(&self, now: f64) -> Vec<RFEmitter> {
        let map_bounds = if !self.floor_plan.walls.is_empty() {
            Some(floor_bounds(&self.floor_plan, 4.0))
        } else {
            None
        };
        let mut anchors: Vec<RFEmitter> = self
            .emitters
            .values()
            .filter(|e| {
                let fresh = (now - e.last_seen_ts) < 20.0 || e.is_user_locked;
                let strong = e.last_rssi >= self.min_anchor_rssi && e.sample_count >= 4;
                let in_bounds = match (map_bounds, e.position) {
                    (Some(b), Some(p)) if !e.is_user_locked => {
                        p.x >= b.min_x && p.x <= b.max_x && p.y >= b.min_y && p.y <= b.max_y
                    }
                    (_, Some(_)) => true,
                    _ => false,
                };
                (e.is_user_locked || (e.is_stationary_anchor && strong && in_bounds))
                    && e.mobility != "Moving"
                    && fresh
            })
            .cloned()
            .collect();

        anchors.sort_by(|a, b| {
            b.is_user_locked
                .cmp(&a.is_user_locked)
                .then_with(|| {
                    let an = !a.name.starts_with("RF Beacon") && !a.name.starts_with("BLE 0x");
                    let bn = !b.name.starts_with("RF Beacon") && !b.name.starts_with("BLE 0x");
                    bn.cmp(&an)
                })
                .then_with(|| b.sample_count.cmp(&a.sample_count))
                .then_with(|| {
                    b.last_rssi
                        .partial_cmp(&a.last_rssi)
                        .unwrap_or(std::cmp::Ordering::Equal)
                })
        });
        anchors.truncate(self.max_anchors);
        anchors
    }

    pub fn tick_rti(&mut self, mode: &str, now: f64, phone_stationary: bool) -> LiveFramePayload {
        let anchors = self.active_anchors(now);
        let links =
            self.link_processor
                .evaluate_links(&anchors, self.receiver_position, &self.floor_plan, now);

        let bounds = self.effective_bounds(&anchors);
        let grid = self.cached_or_build_grid(bounds);
        let rti_frame = if phone_stationary {
            self.rti_solver.solve(&links, grid, mode, now)
        } else {
            self.rti_solver.reset_temporal_state();
            let m = grid.centers.len();
            RTIFrame {
                timestamp: now,
                grid,
                values: vec![0.0; m],
                max_intensity: 0.0,
                peak_position: None,
                through_wall_detected: false,
                active_link_count: links.len(),
                mode: mode.to_string(),
                confidence: 0.0,
                motion_trail: Vec::new(),
                target: None,
            }
        };

        LiveFramePayload {
            timestamp: now,
            imu_stationary: phone_stationary,
            floor_plan: self.floor_plan.clone(),
            receiver_position: self.receiver_position,
            emitters: anchors,
            active_links: links,
            rti_frame,
        }
    }

    pub fn export_snapshot(&self) -> WorkspaceSnapshot {
        WorkspaceSnapshot {
            schema_version: 1,
            floor_plan: self.floor_plan.clone(),
            receiver_position: self.receiver_position,
            emitters: self.emitters.values().cloned().collect(),
            baselines: self.link_processor.export_baselines(),
        }
    }

    pub fn import_snapshot(&mut self, snap: WorkspaceSnapshot) {
        self.floor_plan = snap.floor_plan;
        if snap.receiver_position.x.is_finite() && snap.receiver_position.y.is_finite() {
            self.receiver_position = snap.receiver_position;
        }
        self.emitters = snap.emitters.into_iter().map(|e| (e.id.clone(), e)).collect();
        self.walk_samples.clear();
        self.link_processor.reset();
        self.arrangement_tracker.reset();
        self.last_loc_ts = 0.0;
        self.last_prune_ts = 0.0;
        self.cached_grid = None;
        self.link_processor.restore_baselines(&snap.baselines);
        for b in &snap.baselines {
            self.arrangement_tracker.seed_baseline(&b.emitter_id, b.baseline_mean);
        }
        self.rti_solver.invalidate();
    }

    fn prune_stale(&mut self, now: f64, max_age: f64) {
        self.emitters.retain(|_, em| {
            em.is_user_locked || (now - em.last_seen_ts) <= max_age
        });
        let active_emitters = &self.emitters;
        self.walk_samples.retain(|id, _| active_emitters.contains_key(id));
        self.link_processor.prune_stale(now, max_age);
        self.arrangement_tracker.prune_stale(now, max_age);
    }

    fn cached_or_build_grid(&mut self, bounds: FloorBounds) -> crate::types::VoxelGrid {
        if let Some((cached_b, ref grid)) = self.cached_grid {
            if (cached_b.min_x - bounds.min_x).abs() < 1e-3
                && (cached_b.max_x - bounds.max_x).abs() < 1e-3
                && (cached_b.min_y - bounds.min_y).abs() < 1e-3
                && (cached_b.max_y - bounds.max_y).abs() < 1e-3
            {
                return grid.clone();
            }
        }
        let grid = build_voxel_grid(bounds, 0.35, 420);
        self.cached_grid = Some((bounds, grid.clone()));
        grid
    }

    fn recompute_localizations(&mut self) {
        let ids: Vec<String> = self.emitters.keys().cloned().collect();
        for id in ids {
            let locked = self.emitters.get(&id).map_or(false, |e| e.is_user_locked);
            if locked {
                continue;
            }
            let Some(samples) = self.walk_samples.get(&id) else { continue };
            if let Some(res) = localize_emitter(samples, &self.floor_plan, -59.0, 2.4) {
                if let Some(em) = self.emitters.get_mut(&id) {
                    em.position = Some(res.position);
                    em.tx_power_at1m = res.tx_power_at1m;
                    em.position_uncertainty_meters = res.uncertainty_meters;
                    if res.is_likely_stationary && em.kind != "Wearable" {
                        em.is_stationary_anchor = true;
                    }
                }
            }
        }
    }

    fn effective_bounds(&self, anchors: &[RFEmitter]) -> FloorBounds {
        if !self.floor_plan.walls.is_empty() {
            return floor_bounds(&self.floor_plan, 0.45);
        }
        let mut min_x = self.receiver_position.x - 2.8;
        let mut max_x = self.receiver_position.x + 2.8;
        let mut min_y = self.receiver_position.y - 2.8;
        let mut max_y = self.receiver_position.y + 2.8;
        for a in anchors {
            if let Some(p) = a.position {
                min_x = min_x.min(p.x - 0.7);
                max_x = max_x.max(p.x + 0.7);
                min_y = min_y.min(p.y - 0.7);
                max_y = max_y.max(p.y + 0.7);
            }
        }
        FloorBounds { min_x, max_x, min_y, max_y }
    }
}

fn initial_radial_estimate(id: &str, rssi: f64, tx_power: f64, rx: Point2D) -> Point2D {
    let dist = 10.0_f64.powf((tx_power - rssi) / 24.0).clamp(0.9, 5.5);
    let mut hash: u64 = 1469598103934665603;
    for b in id.as_bytes() {
        hash ^= *b as u64;
        hash = hash.wrapping_mul(1099511628211);
    }
    let angle = ((hash % 3600) as f64) * (std::f64::consts::PI / 1800.0);
    Point2D::new(rx.x + dist * angle.cos(), rx.y + dist * angle.sin())
}
