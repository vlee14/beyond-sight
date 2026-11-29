use std::collections::HashMap;
use crate::geometry::wall_crossings;
use crate::types::{FloorPlan, Point2D, RFEmitter, RFLinkState, SavedLinkBaseline};

struct LinkBuffer {
    raw_window: Vec<f64>,
    samples: Vec<(f64, f64)>,
    baseline_mean: f64,
    baseline_variance: f64,
    fast_ema: f64,
    is_locked: bool,
}

pub struct RFLinkProcessor {
    buffers: HashMap<String, LinkBuffer>,
    pub variance_window_seconds: f64,
    pub max_history_points: usize,
    pub baseline_alpha: f64,
    pub use_median3: bool,
    pub noise_floor_db: f64,
}

impl Default for RFLinkProcessor {
    fn default() -> Self {
        Self {
            buffers: HashMap::new(),
            variance_window_seconds: 3.0,
            max_history_points: 80,
            baseline_alpha: 0.025,
            use_median3: true,
            noise_floor_db: 1.6,
        }
    }
}

impl RFLinkProcessor {
    pub fn reset(&mut self) {
        self.buffers.clear();
    }

    pub fn lock_baselines(&mut self) {
        for buf in self.buffers.values_mut() {
            buf.is_locked = true;
        }
    }

    pub fn unlock_baselines(&mut self) {
        for buf in self.buffers.values_mut() {
            buf.is_locked = false;
        }
    }

    pub fn rebaseline(&mut self, emitter_id: &str, mean: f64) {
        if let Some(buf) = self.buffers.get_mut(emitter_id) {
            buf.baseline_mean = mean;
            buf.baseline_variance = 2.0;
        }
    }

    pub fn export_baselines(&self) -> Vec<SavedLinkBaseline> {
        self.buffers
            .iter()
            .map(|(id, buf)| SavedLinkBaseline {
                emitter_id: id.clone(),
                baseline_mean: buf.baseline_mean,
                baseline_variance: buf.baseline_variance,
                is_locked: buf.is_locked,
            })
            .collect()
    }

    pub fn restore_baselines(&mut self, saved: &[SavedLinkBaseline]) {
        for item in saved {
            self.buffers.insert(
                item.emitter_id.clone(),
                LinkBuffer {
                    raw_window: Vec::new(),
                    samples: Vec::new(),
                    baseline_mean: item.baseline_mean,
                    baseline_variance: item.baseline_variance.max(1.2),
                    fast_ema: item.baseline_mean,
                    is_locked: item.is_locked,
                },
            );
        }
    }

    pub fn ingest(&mut self, emitter_id: &str, rssi: f64, timestamp: f64, phone_stationary: bool) {
        if !(rssi > -115.0 && rssi < 0.0) {
            return;
        }

        if let Some(buf) = self.buffers.get_mut(emitter_id) {
            buf.raw_window.push(rssi);
            if buf.raw_window.len() > 5 {
                buf.raw_window.remove(0);
            }
            // 5-sample Hampel MAD filter: clamps impossible single-packet BLE channel fades
            // while preserving sustained human body shadowing.
            let val = if self.use_median3 {
                hampel_filter(&buf.raw_window, rssi)
            } else {
                rssi
            };

            buf.fast_ema = 0.45 * val + 0.55 * buf.fast_ema;
            buf.samples.push((timestamp, val));
            if buf.samples.len() > self.max_history_points {
                let drop_n = buf.samples.len() - self.max_history_points;
                buf.samples.drain(0..drop_n);
            }

            if !buf.is_locked && phone_stationary {
                let delta = val - buf.baseline_mean;
                let alpha = if delta.abs() > 4.0 {
                    self.baseline_alpha * 0.12
                } else {
                    self.baseline_alpha
                };
                buf.baseline_mean += alpha * delta;
                buf.baseline_variance = ((1.0 - alpha) * buf.baseline_variance
                    + alpha * (delta * delta).min(36.0))
                .max(1.2);
            }
        } else {
            self.buffers.insert(
                emitter_id.to_string(),
                LinkBuffer {
                    raw_window: vec![rssi],
                    samples: vec![(timestamp, rssi)],
                    baseline_mean: rssi,
                    baseline_variance: 2.5,
                    fast_ema: rssi,
                    is_locked: false,
                },
            );
        }
    }

    pub fn evaluate_links(
        &self,
        anchors: &[RFEmitter],
        receiver: Point2D,
        plan: &FloorPlan,
        now: f64,
    ) -> Vec<RFLinkState> {
        let cutoff = now - self.variance_window_seconds;
        let mut links = Vec::new();

        for anchor in anchors {
            let Some(pos) = anchor.position else { continue };
            let Some(buf) = self.buffers.get(&anchor.id) else { continue };
            let Some(&(latest_ts, latest_rssi)) = buf.samples.last() else { continue };

            let recent: Vec<(f64, f64)> = buf
                .samples
                .iter()
                .copied()
                .filter(|&(ts, _)| ts >= cutoff)
                .collect();
            let active = if recent.is_empty() {
                vec![(latest_ts, latest_rssi)]
            } else {
                recent
            };

            let mean = active.iter().map(|&(_, r)| r).sum::<f64>() / active.len() as f64;
            let variance = if active.len() >= 2 {
                active.iter().map(|&(_, r)| (r - mean).powi(2)).sum::<f64>()
                    / (active.len() - 1) as f64
            } else {
                0.0
            };

            let attenuation = (buf.baseline_mean - mean).max(0.0);
            let noise_std = buf.baseline_variance.sqrt().max(self.noise_floor_db);
            // STA/LTA normalized variance score suppresses chronically noisy beacons
            let sta_lta = variance.sqrt() / noise_std;
            let shadow_z = attenuation / noise_std;
            let span = if active.len() >= 2 {
                (latest_ts - active[0].0).max(0.2)
            } else {
                self.variance_window_seconds
            };
            let pkt_rate = active.len() as f64 / span;
            let rate_confidence = (pkt_rate / 1.2).clamp(0.45, 1.0);
            let motion_z = shadow_z.max(sta_lta * 1.08) * rate_confidence;
            let (crossings, _) = wall_crossings(pos, receiver, plan);
            let link_dist = pos.distance(receiver).max(0.2);

            let history: Vec<f64> = buf
                .samples
                .iter()
                .rev()
                .take(48)
                .map(|&(_, r)| r)
                .collect::<Vec<_>>()
                .into_iter()
                .rev()
                .collect();

            links.push(RFLinkState {
                emitter_id: anchor.id.clone(),
                emitter_name: anchor.name.clone(),
                emitter_position: pos,
                receiver_position: receiver,
                raw_rssi: latest_rssi,
                baseline_rssi: buf.baseline_mean,
                attenuation_db: attenuation,
                rolling_variance: variance,
                motion_z_score: motion_z,
                packet_rate_hz: active.len() as f64 / span,
                wall_crossings: crossings,
                is_through_wall: crossings > 0,
                max_fresnel_radius_meters: (0.1229 * link_dist * 0.25).sqrt(),
                recent_rssi_history: history,
            });
        }

        links.sort_by(|a, b| {
            b.motion_z_score
                .partial_cmp(&a.motion_z_score)
                .unwrap_or(std::cmp::Ordering::Equal)
        });
        links
    }
}

fn median(values: &[f64]) -> f64 {
    let mut s = values.to_vec();
    s.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    s[s.len() / 2]
}

fn hampel_filter(window: &[f64], latest: f64) -> f64 {
    if window.len() < 3 {
        return latest;
    }
    let med = median(window);
    let devs: Vec<f64> = window.iter().map(|v| (v - med).abs()).collect();
    let mad = (median(&devs) * 1.4826).max(1.5);
    if (latest - med).abs() > 2.5 * mad {
        med
    } else {
        // Blend lightly toward median to damp 3-channel BLE ripple while keeping sharp step response
        0.6 * latest + 0.4 * med
    }
}
