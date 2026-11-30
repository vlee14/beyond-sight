use std::collections::HashMap;
use crate::types::{ArrangementUpdate, Point2D, RFEmitter};

struct TrackState {
    reference_mean: f64,
    shifted_since: Option<f64>,
    high_variance_since: Option<f64>,
    calm_since: Option<f64>,
    recent_samples: Vec<(f64, f64)>,
}

pub struct EmitterArrangementTracker {
    states: HashMap<String, TrackState>,
    pub relocation_threshold_db: f64,
    pub relocation_hold_seconds: f64,
    pub active_motion_std_threshold_db: f64,
}

impl Default for EmitterArrangementTracker {
    fn default() -> Self {
        Self {
            states: HashMap::new(),
            relocation_threshold_db: 8.5,
            relocation_hold_seconds: 12.0,
            active_motion_std_threshold_db: 6.5,
        }
    }
}

impl EmitterArrangementTracker {
    pub fn reset(&mut self) {
        self.states.clear();
    }

    pub fn prune_stale(&mut self, now: f64, max_age: f64) {
        self.states.retain(|_, st| {
            st.recent_samples
                .last()
                .map_or(false, |&(ts, _)| (now - ts) <= max_age)
        });
    }

    pub fn seed_baseline(&mut self, emitter_id: &str, mean: f64) {
        if !mean.is_finite() {
            return;
        }
        if let Some(st) = self.states.get_mut(emitter_id) {
            st.reference_mean = mean;
            st.shifted_since = None;
            st.calm_since = None;
        } else {
            self.states.insert(
                emitter_id.to_string(),
                TrackState {
                    reference_mean: mean,
                    shifted_since: None,
                    high_variance_since: None,
                    calm_since: None,
                    recent_samples: Vec::new(),
                },
            );
        }
    }

    pub fn observe(
        &mut self,
        emitter: &RFEmitter,
        rssi: f64,
        receiver: Point2D,
        timestamp: f64,
        phone_stationary: bool,
    ) -> Option<ArrangementUpdate> {
        if !phone_stationary || emitter.is_user_locked || !(rssi > -115.0 && rssi < 0.0) || !timestamp.is_finite() {
            return None;
        }

        let st = self
            .states
            .entry(emitter.id.clone())
            .or_insert_with(|| TrackState {
                reference_mean: rssi,
                shifted_since: None,
                high_variance_since: None,
                calm_since: None,
                recent_samples: Vec::new(),
            });

        st.recent_samples.push((timestamp, rssi));
        let cutoff = timestamp - 10.0;
        st.recent_samples.retain(|&(ts, _)| ts >= cutoff);

        if st.recent_samples.len() < 4 {
            return None;
        }

        let n = st.recent_samples.len() as f64;
        let mean = st.recent_samples.iter().map(|&(_, r)| r).sum::<f64>() / n;
        let var = st
            .recent_samples
            .iter()
            .map(|&(_, r)| (r - mean).powi(2))
            .sum::<f64>()
            / (st.recent_samples.len() - 1).max(1) as f64;
        let std_dev = var.sqrt();
        let shift_db = mean - st.reference_mean;

        if std_dev >= self.active_motion_std_threshold_db {
            st.calm_since = None;
            // Fixed infrastructure & smart-home devices don't walk around on their own;
            // high RSSI volatility on them is human motion crossing the link.
            let is_fixed_infra = matches!(
                emitter.kind.as_str(),
                "Smart TV" | "Smart Speaker" | "Smart Light" | "IoT Plug / Hub" | "Router / Mesh" | "Wi-Fi AP" | "ESP32-S3 CSI"
            );
            if is_fixed_infra {
                st.high_variance_since = None;
                return None;
            }
            let since = *st.high_variance_since.get_or_insert(timestamp);
            if timestamp - since >= 10.0 && std_dev >= 10.5 {
                st.shifted_since = None;
                if emitter.mobility != "Moving" {
                    return Some(ArrangementUpdate {
                        emitter_id: emitter.id.clone(),
                        mobility: "Moving".to_string(),
                        updated_position: None,
                        new_baseline_mean: None,
                        reason: format!("Continuous RSSI volatility (σ={std_dev:.1} dB)"),
                    });
                }
            }
            return None;
        } else {
            st.high_variance_since = None;
        }

        if shift_db.abs() >= self.relocation_threshold_db {
            st.calm_since = None;
            let since = *st.shifted_since.get_or_insert(timestamp);
            if timestamp - since >= self.relocation_hold_seconds {
                let updated_pos = estimate_relocated_position(emitter, receiver, shift_db);
                st.reference_mean = mean;
                st.shifted_since = None;
                return Some(ArrangementUpdate {
                    emitter_id: emitter.id.clone(),
                    mobility: "Relocated".to_string(),
                    updated_position: updated_pos,
                    new_baseline_mean: Some(mean),
                    reason: format!("Sustained {shift_db:+.1} dB shift — updated estimated position"),
                });
            }
        } else {
            st.shifted_since = None;
            if (emitter.mobility == "Moving" || emitter.mobility == "Relocated") && std_dev < 2.2 {
                let since = *st.calm_since.get_or_insert(timestamp);
                if timestamp - since >= 5.0 {
                    st.reference_mean = mean;
                    st.calm_since = None;
                    return Some(ArrangementUpdate {
                        emitter_id: emitter.id.clone(),
                        mobility: "Stationary".to_string(),
                        updated_position: None,
                        new_baseline_mean: Some(mean),
                        reason: "Device settled".to_string(),
                    });
                }
            } else {
                st.calm_since = None;
            }
        }

        None
    }
}

fn estimate_relocated_position(emitter: &RFEmitter, receiver: Point2D, delta_rssi: f64) -> Option<Point2D> {
    let old = emitter.position?;
    let vx = old.x - receiver.x;
    let vy = old.y - receiver.y;
    let old_dist = vx.hypot(vy).max(0.4);
    let exp = emitter.path_loss_exponent.clamp(1.8, 3.5);
    let scale = 10.0_f64.powf(-delta_rssi / (10.0 * exp));
    let new_dist = (old_dist * scale).clamp(0.5, 8.5);
    Some(Point2D::new(
        receiver.x + (vx / old_dist) * new_dist,
        receiver.y + (vy / old_dist) * new_dist,
    ))
}
