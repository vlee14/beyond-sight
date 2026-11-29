use std::collections::HashMap;
use crate::geometry::wall_crossings;
use crate::types::{FloorPlan, Point2D, RFEmitter, RFLinkState, SavedLinkBaseline};

struct LinkBuffer {
    raw_window: [f64; 5],
    raw_len: usize,
    samples: Vec<(f64, f64)>,
    baseline_mean: f64,
    baseline_variance: f64,
    is_locked: bool,
}

impl LinkBuffer {
    fn push_raw(&mut self, rssi: f64) {
        if self.raw_len < 5 {
            self.raw_window[self.raw_len] = rssi;
            self.raw_len += 1;
        } else {
            self.raw_window.copy_within(1..5, 0);
            self.raw_window[4] = rssi;
        }
    }
}

pub struct RFLinkProcessor {
    buffers: HashMap<String, LinkBuffer>,
    default_locked: bool,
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
            default_locked: false,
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
        self.default_locked = false;
    }

    pub fn prune_stale(&mut self, now: f64, max_age: f64) {
        self.buffers.retain(|_, buf| {
            buf.is_locked
                || buf
                    .samples
                    .last()
                    .map_or(false, |&(ts, _)| (now - ts) <= max_age)
        });
    }

    pub fn lock_baselines(&mut self) {
        self.default_locked = true;
        for buf in self.buffers.values_mut() {
            buf.is_locked = true;
        }
    }

    pub fn unlock_baselines(&mut self) {
        self.default_locked = false;
        for buf in self.buffers.values_mut() {
            buf.is_locked = false;
        }
    }

    pub fn rebaseline(&mut self, emitter_id: &str, mean: f64) {
        if let Some(buf) = self.buffers.get_mut(emitter_id) {
            if buf.is_locked || !mean.is_finite() {
                return;
            }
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
        self.default_locked = saved.iter().any(|item| item.is_locked);
        for item in saved {
            self.buffers.insert(
                item.emitter_id.clone(),
                LinkBuffer {
                    raw_window: [0.0; 5],
                    raw_len: 0,
                    samples: Vec::new(),
                    baseline_mean: item.baseline_mean,
                    baseline_variance: item.baseline_variance.max(1.2),
                    is_locked: item.is_locked,
                },
            );
        }
    }

    pub fn ingest(&mut self, emitter_id: &str, rssi: f64, timestamp: f64, phone_stationary: bool) {
        if !(rssi > -115.0 && rssi < 0.0) || !timestamp.is_finite() {
            return;
        }

        if let Some(buf) = self.buffers.get_mut(emitter_id) {
            buf.push_raw(rssi);
            // 5-sample Hampel MAD filter: clamps impossible single-packet BLE channel fades
            // while preserving sustained human body shadowing.
            let val = if self.use_median3 {
                hampel_filter(&buf.raw_window[..buf.raw_len], rssi)
            } else {
                rssi
            };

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
            let mut raw_window = [0.0; 5];
            raw_window[0] = rssi;
            self.buffers.insert(
                emitter_id.to_string(),
                LinkBuffer {
                    raw_window,
                    raw_len: 1,
                    samples: vec![(timestamp, rssi)],
                    baseline_mean: rssi,
                    baseline_variance: 2.5,
                    is_locked: self.default_locked,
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
        let stale_cutoff = now - 30.0;
        let mut links = Vec::with_capacity(anchors.len());

        for anchor in anchors {
            let Some(pos) = anchor.position else { continue };
            let Some(buf) = self.buffers.get(&anchor.id) else { continue };
            let Some(&(latest_ts, latest_rssi)) = buf.samples.last() else { continue };
            if latest_ts < stale_cutoff {
                continue;
            }

            let mut count = 0usize;
            let mut sum = 0.0;
            let mut first_ts = latest_ts;
            for &(ts, r) in &buf.samples {
                if ts >= cutoff {
                    if count == 0 {
                        first_ts = ts;
                    }
                    sum += r;
                    count += 1;
                }
            }

            let (mean, variance, active_len, span) = if count == 0 {
                (latest_rssi, 0.0, 1usize, self.variance_window_seconds)
            } else {
                let mean = sum / count as f64;
                let var = if count >= 2 {
                    let mut sq = 0.0;
                    for &(ts, r) in &buf.samples {
                        if ts >= cutoff {
                            let d = r - mean;
                            sq += d * d;
                        }
                    }
                    sq / (count - 1) as f64
                } else {
                    0.0
                };
                let span = if count >= 2 {
                    (latest_ts - first_ts).max(0.2)
                } else {
                    self.variance_window_seconds
                };
                (mean, var, count, span)
            };

            let attenuation = (buf.baseline_mean - mean).max(0.0);
            let noise_std = buf.baseline_variance.sqrt().max(self.noise_floor_db);
            // STA/LTA normalized variance score suppresses chronically noisy beacons
            let sta_lta = variance.sqrt() / noise_std;
            let shadow_z = attenuation / noise_std;
            let pkt_rate = active_len as f64 / span;
            let rate_confidence = (pkt_rate / 1.2).clamp(0.45, 1.0);
            let motion_z = shadow_z.max(sta_lta * 1.08) * rate_confidence;
            let (crossings, _) = wall_crossings(pos, receiver, plan);
            let link_dist = pos.distance(receiver).max(0.2);

            let start = buf.samples.len().saturating_sub(48);
            let history: Vec<f64> = buf.samples[start..].iter().map(|&(_, r)| r).collect();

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
                packet_rate_hz: pkt_rate,
                wall_crossings: crossings,
                is_through_wall: crossings > 0,
                max_fresnel_radius_meters: (0.1229 * link_dist * 0.25).sqrt(),
                recent_rssi_history: history,
            });
        }

        links.sort_by(|a, b| b.motion_z_score.total_cmp(&a.motion_z_score));
        links
    }
}

fn median_small(values: &[f64]) -> f64 {
    let n = values.len().min(5);
    let mut buf = [0.0f64; 5];
    buf[..n].copy_from_slice(&values[..n]);
    buf[..n].sort_by(f64::total_cmp);
    buf[n / 2]
}

fn hampel_filter(window: &[f64], latest: f64) -> f64 {
    let n = window.len();
    if n < 3 {
        return latest;
    }
    let med = median_small(window);
    let mut devs = [0.0f64; 5];
    for (i, &v) in window.iter().take(5).enumerate() {
        devs[i] = (v - med).abs();
    }
    let mad = (median_small(&devs[..n.min(5)]) * 1.4826).max(1.5);
    if (latest - med).abs() > 2.5 * mad {
        med
    } else {
        // Blend lightly toward median to damp 3-channel BLE ripple while keeping sharp step response
        0.6 * latest + 0.4 * med
    }
}
