use crate::types::{Point2D, RFLinkState, RTIFrame, VoxelGrid};

/// Radio Tomographic Imaging (RTI) & Variance-Based RTI solver with 4-stage post-processing:
///  1. Link-rate confidence weighting
///  2. Woodbury dual Cholesky inverse: Pi = C_x W^T (W C_x W^T + alpha * I_N)^-1
///  3. 3x3 Gaussian spatial smoothing + asymmetric temporal persistence (fast attack, smooth decay)
///  4. Sub-voxel centroid extraction + 2D Alpha-Beta Kalman target smoother + hysteresis confirmation
pub struct RTISolver {
    pub excess_path_length_meters: f64,
    pub correlation_distance_meters: f64,
    pub regularization_alpha: f64,
    pub detection_threshold: f64,
    cache_key: String,
    cached_pi: Vec<f64>,
    temporal_field: Vec<f64>,
    tracked_pos: Option<Point2D>,
    tracked_vel: Point2D,
    last_track_ts: f64,
    consecutive_hits: u32,
    motion_trail: Vec<Point2D>,
}

impl Default for RTISolver {
    fn default() -> Self {
        Self {
            excess_path_length_meters: 0.28,
            correlation_distance_meters: 1.25,
            regularization_alpha: 0.65,
            detection_threshold: 0.45,
            cache_key: String::new(),
            cached_pi: Vec::new(),
            temporal_field: Vec::new(),
            tracked_pos: None,
            tracked_vel: Point2D::default(),
            last_track_ts: 0.0,
            consecutive_hits: 0,
            motion_trail: Vec::new(),
        }
    }
}

impl RTISolver {
    pub fn invalidate(&mut self) {
        self.cache_key.clear();
        self.cached_pi.clear();
        self.temporal_field.clear();
        self.tracked_pos = None;
        self.tracked_vel = Point2D::default();
        self.consecutive_hits = 0;
        self.motion_trail.clear();
    }

    pub fn solve(
        &mut self,
        links: &[RFLinkState],
        grid: VoxelGrid,
        mode: &str,
        timestamp: f64,
    ) -> RTIFrame {
        let m = grid.centers.len();
        let n = links.len();
        if n == 0 || m == 0 {
            self.consecutive_hits = 0;
            return RTIFrame {
                timestamp,
                grid,
                values: vec![0.0; m],
                max_intensity: 0.0,
                peak_position: None,
                through_wall_detected: false,
                active_link_count: 0,
                mode: mode.to_string(),
                confidence: 0.0,
                motion_trail: Vec::new(),
            };
        }

        let rx = links[0].receiver_position;
        let mut key = format!("{}x{}:{:.1},{:.1}:", grid.columns, grid.rows, rx.x, rx.y);
        for l in links {
            key.push_str(&format!(
                "{}@{:.1},{:.1}|",
                l.emitter_id, l.emitter_position.x, l.emitter_position.y
            ));
        }

        if key != self.cache_key || self.cached_pi.len() != m * n {
            self.cached_pi = self.compute_projection(links, &grid);
            self.cache_key = key;
            if self.temporal_field.len() != m {
                self.temporal_field = vec![0.0; m];
            }
        }

        // 1. Measurement vector weighted by packet-rate confidence
        let mut y = vec![0.0; n];
        for (i, l) in links.iter().enumerate() {
            let conf = (l.packet_rate_hz / 1.2).clamp(0.4, 1.0);
            let raw = match mode {
                "attenuation" => l.attenuation_db.max(0.0),
                "variance" => l.rolling_variance.sqrt().max(0.0),
                _ => 0.55 * l.attenuation_db.max(0.0) + 0.45 * (l.rolling_variance.sqrt() * 1.4).max(0.0),
            };
            y[i] = raw * conf;
        }

        let mut raw_values = vec![0.0; m];
        for row in 0..m {
            let offset = row * n;
            let mut acc = 0.0;
            for col in 0..n {
                acc += self.cached_pi[offset + col] * y[col];
            }
            raw_values[row] = acc.max(0.0);
        }

        // 2. 3x3 separable Gaussian spatial smoothing for continuous thermal contours
        let smoothed = gaussian_smooth_2d(&raw_values, grid.columns, grid.rows);

        // 3. Asymmetric temporal phosphor filter (fast attack 0.48, smooth decay 0.22)
        if self.temporal_field.len() != m {
            self.temporal_field = smoothed.clone();
        } else {
            for i in 0..m {
                let target = smoothed[i];
                let prev = self.temporal_field[i];
                let alpha = if target > prev { 0.48 } else { 0.22 };
                self.temporal_field[i] = prev + alpha * (target - prev);
            }
        }

        let mut max_val = 0.0;
        let mut max_idx: Option<usize> = None;
        for (idx, &v) in self.temporal_field.iter().enumerate() {
            if v > max_val {
                max_val = v;
                max_idx = Some(idx);
            }
        }

        // 4. Sub-voxel weighted centroid + Alpha-Beta Kalman smoother + 2-frame confirmation
        let mut confirmed_peak: Option<Point2D> = None;
        if let Some(idx) = max_idx.filter(|_| max_val >= self.detection_threshold) {
            self.consecutive_hits = (self.consecutive_hits + 1).min(100);
            let sub_pt = subvoxel_centroid(&self.temporal_field, &grid, idx);

            let dt = (timestamp - self.last_track_ts).clamp(0.05, 1.5);
            self.last_track_ts = timestamp;

            let smoothed_pt = if let Some(prev) = self.tracked_pos {
                let pred_x = prev.x + self.tracked_vel.x * dt;
                let pred_y = prev.y + self.tracked_vel.y * dt;
                let rx_err = sub_pt.x - pred_x;
                let ry_err = sub_pt.y - pred_y;
                let alpha_k = 0.42;
                let beta_k = 0.14;
                let nx = pred_x + alpha_k * rx_err;
                let ny = pred_y + alpha_k * ry_err;
                self.tracked_vel = Point2D::new(
                    (self.tracked_vel.x + (beta_k / dt) * rx_err).clamp(-2.0, 2.0),
                    (self.tracked_vel.y + (beta_k / dt) * ry_err).clamp(-2.0, 2.0),
                );
                Point2D::new(nx, ny)
            } else {
                self.tracked_vel = Point2D::default();
                sub_pt
            };
            self.tracked_pos = Some(smoothed_pt);

            if self.consecutive_hits >= 2 || max_val >= self.detection_threshold * 1.6 {
                confirmed_peak = Some(smoothed_pt);
                let should_append = self
                    .motion_trail
                    .last()
                    .map_or(true, |last| last.distance(smoothed_pt) >= 0.08);
                if should_append {
                    self.motion_trail.push(smoothed_pt);
                    if self.motion_trail.len() > 18 {
                        self.motion_trail.remove(0);
                    }
                }
            }
        } else {
            self.consecutive_hits = self.consecutive_hits.saturating_sub(1);
            if self.consecutive_hits == 0 {
                self.tracked_pos = None;
                self.tracked_vel = Point2D::default();
                if !self.motion_trail.is_empty() {
                    self.motion_trail.remove(0);
                }
            }
        }

        let confidence = ((max_val - self.detection_threshold * 0.5) / (self.detection_threshold * 2.2))
            .clamp(0.0, 1.0);

        let through_wall_detected = confirmed_peak.is_some()
            && links.iter().any(|l| {
                l.is_through_wall
                    && l.motion_z_score >= 2.5
                    && (l.attenuation_db >= 3.0 || l.rolling_variance >= 6.0)
            });

        RTIFrame {
            timestamp,
            grid,
            values: self.temporal_field.clone(),
            max_intensity: max_val,
            peak_position: confirmed_peak,
            through_wall_detected,
            active_link_count: n,
            mode: mode.to_string(),
            confidence,
            motion_trail: self.motion_trail.clone(),
        }
    }

    fn compute_projection(&self, links: &[RFLinkState], grid: &VoxelGrid) -> Vec<f64> {
        let n = links.len();
        let m = grid.centers.len();
        let centers = &grid.centers;
        let lambda = self.excess_path_length_meters;

        let mut nz: Vec<Vec<(usize, f64)>> = vec![Vec::new(); n];
        for (i, link) in links.iter().enumerate() {
            let e = link.emitter_position;
            let r = link.receiver_position;
            let d = e.distance(r).max(0.25);
            let base = 1.0 / d.sqrt();

            for (j, &v) in centers.iter().enumerate() {
                let excess = e.distance(v) + r.distance(v) - d;
                if excess <= lambda {
                    let taper = 0.5 * (1.0 + (std::f64::consts::PI * excess.max(0.0) / lambda.max(1e-6)).cos());
                    nz[i].push((j, base * (0.35 + 0.65 * taper)));
                }
            }

            if nz[i].is_empty() {
                let mid = Point2D::new((e.x + r.x) * 0.5, (e.y + r.y) * 0.5);
                if let Some((best_j, _)) = centers
                    .iter()
                    .enumerate()
                    .min_by(|(_, a), (_, b)| a.squared_distance(mid).partial_cmp(&b.squared_distance(mid)).unwrap())
                {
                    nz[i].push((best_j, base));
                }
            }
        }

        let inv_delta = 1.0 / self.correlation_distance_meters.max(0.15);
        let mut b_mat = vec![0.0; m * n];
        for (j, &vj) in centers.iter().enumerate() {
            let b_row = j * n;
            for i in 0..n {
                let mut sum = 0.0;
                for &(k, wik) in &nz[i] {
                    sum += (-vj.distance(centers[k]) * inv_delta).exp() * wik;
                }
                b_mat[b_row + i] = sum;
            }
        }

        let mut s_mat = vec![0.0; n * n];
        for i in 0..n {
            for col in 0..n {
                let mut sum = 0.0;
                for &(k, wik) in &nz[i] {
                    sum += wik * b_mat[k * n + col];
                }
                if i == col {
                    sum += self.regularization_alpha;
                }
                s_mat[i * n + col] = sum;
            }
        }

        let Some(s_inv) = invert_spd_cholesky(&s_mat, n) else {
            return vec![0.0; m * n];
        };

        let mut pi = vec![0.0; m * n];
        for j in 0..m {
            let row_off = j * n;
            for col in 0..n {
                let mut sum = 0.0;
                for k in 0..n {
                    sum += b_mat[row_off + k] * s_inv[k * n + col];
                }
                pi[row_off + col] = sum;
            }
        }
        pi
    }
}

fn gaussian_smooth_2d(values: &[f64], cols: usize, rows: usize) -> Vec<f64> {
    if cols < 3 || rows < 3 || values.len() != cols * rows {
        return values.to_vec();
    }
    let mut temp = vec![0.0; values.len()];
    for r in 0..rows {
        let base = r * cols;
        for c in 0..cols {
            let left = if c > 0 { values[base + c - 1] } else { values[base + c] };
            let mid = values[base + c];
            let right = if c + 1 < cols { values[base + c + 1] } else { values[base + c] };
            temp[base + c] = 0.25 * left + 0.50 * mid + 0.25 * right;
        }
    }
    let mut out = vec![0.0; values.len()];
    for r in 0..rows {
        for c in 0..cols {
            let up = if r > 0 { temp[(r - 1) * cols + c] } else { temp[r * cols + c] };
            let mid = temp[r * cols + c];
            let down = if r + 1 < rows { temp[(r + 1) * cols + c] } else { temp[r * cols + c] };
            out[r * cols + c] = 0.25 * up + 0.50 * mid + 0.25 * down;
        }
    }
    out
}

fn subvoxel_centroid(values: &[f64], grid: &VoxelGrid, peak_idx: usize) -> Point2D {
    let pr = peak_idx / grid.columns;
    let pc = peak_idx % grid.columns;
    let mut sum_w = 0.0;
    let mut sx = 0.0;
    let mut sy = 0.0;
    let r_min = pr.saturating_sub(1);
    let r_max = (pr + 1).min(grid.rows - 1);
    let c_min = pc.saturating_sub(1);
    let c_max = (pc + 1).min(grid.columns - 1);

    for r in r_min..=r_max {
        for c in c_min..=c_max {
            let idx = r * grid.columns + c;
            let w = values[idx].max(0.0).powi(2);
            sum_w += w;
            sx += w * grid.centers[idx].x;
            sy += w * grid.centers[idx].y;
        }
    }
    if sum_w > 1e-9 {
        Point2D::new(sx / sum_w, sy / sum_w)
    } else {
        grid.centers[peak_idx]
    }
}

fn invert_spd_cholesky(a: &[f64], n: usize) -> Option<Vec<f64>> {
    let mut l = vec![0.0; n * n];
    for i in 0..n {
        for j in 0..=i {
            let mut sum = a[i * n + j];
            for k in 0..j {
                sum -= l[i * n + k] * l[j * n + k];
            }
            if i == j {
                if sum <= 1e-12 {
                    return None;
                }
                l[i * n + j] = sum.sqrt();
            } else {
                l[i * n + j] = sum / l[j * n + j];
            }
        }
    }

    let mut inv = vec![0.0; n * n];
    let mut y = vec![0.0; n];
    let mut x = vec![0.0; n];
    for col in 0..n {
        for i in 0..n {
            let mut sum = if i == col { 1.0 } else { 0.0 };
            for k in 0..i {
                sum -= l[i * n + k] * y[k];
            }
            y[i] = sum / l[i * n + i];
        }
        for i in (0..n).rev() {
            let mut sum = y[i];
            for k in (i + 1)..n {
                sum -= l[k * n + i] * x[k];
            }
            x[i] = sum / l[i * n + i];
        }
        for row in 0..n {
            inv[row * n + col] = x[row];
        }
    }
    Some(inv)
}
