use crate::types::{Point2D, RFLinkState, RTIFrame, TargetEstimate, VoxelGrid};

/// Radio Tomographic Imaging (RTI) & Variance-Based RTI solver with 5-stage post-processing:
///  1. Link-rate confidence + noise-floor Z-gate weighting
///  2. Woodbury dual Cholesky inverse: Pi = C_x W^T (W C_x W^T + alpha * I_N)^-1
///  3. 3x3 Gaussian spatial smoothing + dt-invariant asymmetric temporal persistence
///  4. Sub-voxel centroid extraction + 2D Alpha-Beta Kalman target smoother + hysteresis confirmation
///  5. Spatial covariance footprint ellipse & coarse motion/scale classification
pub struct RTISolver {
    pub excess_path_length_meters: f64,
    pub correlation_distance_meters: f64,
    pub regularization_alpha: f64,
    pub detection_threshold: f64,
    cache_key: String,
    grid_key: String,
    cached_pi: Vec<f64>,
    temporal_field: Vec<f64>,
    tracked_pos: Option<Point2D>,
    tracked_vel: Point2D,
    last_track_ts: f64,
    last_solve_ts: Option<f64>,
    consecutive_hits: u32,
    motion_trail: Vec<Point2D>,
    smoothed_major: f64,
    smoothed_minor: f64,
    smoothed_orient: f64,
    has_footprint: bool,
}

impl Default for RTISolver {
    fn default() -> Self {
        Self {
            excess_path_length_meters: 0.28,
            correlation_distance_meters: 1.25,
            regularization_alpha: 0.65,
            detection_threshold: 0.32,
            cache_key: String::new(),
            grid_key: String::new(),
            cached_pi: Vec::new(),
            temporal_field: Vec::new(),
            tracked_pos: None,
            tracked_vel: Point2D::default(),
            last_track_ts: 0.0,
            last_solve_ts: None,
            consecutive_hits: 0,
            motion_trail: Vec::new(),
            smoothed_major: 0.42,
            smoothed_minor: 0.28,
            smoothed_orient: 0.0,
            has_footprint: false,
        }
    }
}

impl RTISolver {
    pub fn reset_temporal_state(&mut self) {
        self.temporal_field.clear();
        self.tracked_pos = None;
        self.tracked_vel = Point2D::default();
        self.last_track_ts = 0.0;
        self.last_solve_ts = None;
        self.consecutive_hits = 0;
        self.motion_trail.clear();
        self.has_footprint = false;
    }

    pub fn invalidate(&mut self) {
        self.cache_key.clear();
        self.grid_key.clear();
        self.cached_pi.clear();
        self.reset_temporal_state();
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
            self.reset_temporal_state();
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
                target: None,
            };
        }

        // Canonicalize link order by emitter_id so dynamic motion_z_score rank swaps
        // never bust the Woodbury Cholesky projection cache.
        let mut ordered: Vec<&RFLinkState> = links.iter().collect();
        ordered.sort_by(|a, b| a.emitter_id.cmp(&b.emitter_id));

        let gkey = format!(
            "{}x{}:{:.2},{:.2}:{:.3}",
            grid.columns, grid.rows, grid.origin.x, grid.origin.y, grid.cell_size
        );
        if gkey != self.grid_key {
            self.grid_key = gkey.clone();
            self.temporal_field.clear();
            self.last_solve_ts = None;
        }

        let rx = ordered[0].receiver_position;
        let mut key = format!(
            "{}|{:.1},{:.1}|{:.2},{:.2},{:.2}|",
            gkey,
            rx.x,
            rx.y,
            self.excess_path_length_meters,
            self.correlation_distance_meters,
            self.regularization_alpha
        );
        for l in &ordered {
            key.push_str(&format!(
                "{}@{:.1},{:.1}|",
                l.emitter_id, l.emitter_position.x, l.emitter_position.y
            ));
        }

        if key != self.cache_key || self.cached_pi.len() != m * n {
            self.cached_pi = self.compute_projection(&ordered, &grid);
            self.cache_key = key;
        }

        // 1. Measurement vector weighted by packet-rate confidence & gentle noise-floor Z-gate
        let mut y = vec![0.0; n];
        for (i, l) in ordered.iter().enumerate() {
            let conf = (l.packet_rate_hz / 1.0).clamp(0.45, 1.0);
            let z_gate = ((l.motion_z_score - 0.5) / 0.9).clamp(0.25, 1.0);
            let raw = match mode {
                "attenuation" => l.attenuation_db.max(0.0),
                "variance" => l.rolling_variance.sqrt().max(0.0),
                _ => 0.55 * l.attenuation_db.max(0.0) + 0.45 * (l.rolling_variance.sqrt() * 1.4).max(0.0),
            };
            y[i] = if raw.is_finite() { raw * conf * z_gate } else { 0.0 };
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

        // 3. Frame-rate-invariant asymmetric temporal phosphor filter
        // (tau_attack = 0.30s -> ~0.48 at 5Hz, tau_decay = 0.80s -> ~0.22 at 5Hz)
        let dt_solve = self
            .last_solve_ts
            .map(|prev| timestamp - prev)
            .filter(|dt| dt.is_finite());
        let is_duplicate_ts = dt_solve.map_or(false, |dt| dt.abs() <= 1e-4);

        if self.temporal_field.len() != m {
            self.temporal_field = smoothed;
            self.last_solve_ts = Some(timestamp);
        } else if !is_duplicate_ts {
            let dt = dt_solve.unwrap_or(0.2).clamp(0.01, 2.0);
            let alpha_attack = 1.0 - (-dt / 0.30).exp();
            let alpha_decay = 1.0 - (-dt / 0.80).exp();
            for i in 0..m {
                let target = smoothed[i];
                let prev = self.temporal_field[i];
                let alpha = if target > prev { alpha_attack } else { alpha_decay };
                self.temporal_field[i] = prev + alpha * (target - prev);
            }
            self.last_solve_ts = Some(timestamp);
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
            if !is_duplicate_ts || self.tracked_pos.is_none() {
                self.consecutive_hits = (self.consecutive_hits + 1).min(100);
                let sub_pt = subvoxel_centroid(&self.temporal_field, &grid, idx);

                let raw_dt = if self.last_track_ts > 0.0 {
                    timestamp - self.last_track_ts
                } else {
                    0.2
                };
                let dt = if raw_dt.is_finite() { raw_dt.clamp(0.016, 1.5) } else { 0.2 };
                self.last_track_ts = timestamp;

                let smoothed_pt = if let Some(prev) = self.tracked_pos {
                    let pred_x = prev.x + self.tracked_vel.x * dt;
                    let pred_y = prev.y + self.tracked_vel.y * dt;
                    let rx_err = sub_pt.x - pred_x;
                    let ry_err = sub_pt.y - pred_y;
                    let alpha_k = 1.0 - (-dt / 0.36).exp();
                    let beta_k = (alpha_k * 0.33).clamp(0.02, 0.25);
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
            }

            if let Some(pt) = self.tracked_pos {
                if self.consecutive_hits >= 2 || max_val >= self.detection_threshold * 1.6 {
                    confirmed_peak = Some(pt);
                    if !is_duplicate_ts {
                        let should_append = self
                            .motion_trail
                            .last()
                            .map_or(true, |last| last.distance(pt) >= 0.08);
                        if should_append {
                            self.motion_trail.push(pt);
                            if self.motion_trail.len() > 18 {
                                self.motion_trail.remove(0);
                            }
                        }
                    }
                }
            }
        } else if !is_duplicate_ts {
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

        // 5. Coarse spatial footprint (2D covariance ellipse) & scale/motion classification
        let target = confirmed_peak.map(|peak| {
            self.estimate_target_footprint(peak, max_val, &grid, links, !is_duplicate_ts)
        });
        if confirmed_peak.is_none() && self.consecutive_hits == 0 {
            self.has_footprint = false;
        }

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
            target,
        }
    }

    fn estimate_target_footprint(
        &mut self,
        center: Point2D,
        max_val: f64,
        grid: &VoxelGrid,
        links: &[RFLinkState],
        advance_smoothing: bool,
    ) -> TargetEstimate {
        let thresh = (max_val * 0.42).max(self.detection_threshold * 0.6);
        let mut sum_w = 0.0;
        let mut cxx = 0.0;
        let mut cxy = 0.0;
        let mut cyy = 0.0;

        for (idx, &v) in self.temporal_field.iter().enumerate() {
            if v < thresh {
                continue;
            }
            let pt = grid.centers[idx];
            let dx = pt.x - center.x;
            let dy = pt.y - center.y;
            if dx * dx + dy * dy > 3.24 {
                // Limit footprint integration to 1.8m radius around primary target
                continue;
            }
            let w = v * v;
            sum_w += w;
            cxx += w * dx * dx;
            cxy += w * dx * dy;
            cyy += w * dy * dy;
        }

        let (raw_major, raw_minor, raw_orient) = if sum_w > 1e-9 {
            let sxx = cxx / sum_w;
            let sxy = cxy / sum_w;
            let syy = cyy / sum_w;
            let tr = sxx + syy;
            let disc = ((sxx - syy).powi(2) + 4.0 * sxy * sxy).sqrt();
            let lam1 = (0.5 * (tr + disc)).max(0.0);
            let lam2 = (0.5 * (tr - disc)).max(0.0);
            let major = (1.5 * lam1.sqrt()).clamp(0.18, 1.35);
            let minor = (1.5 * lam2.sqrt()).clamp(0.15, major);
            let orient = 0.5 * (2.0 * sxy).atan2(sxx - syy);
            (major, minor, orient)
        } else {
            let base = (grid.cell_size * 0.85).clamp(0.22, 0.45);
            (base, base * 0.78, 0.0)
        };

        if !self.has_footprint {
            self.smoothed_major = raw_major;
            self.smoothed_minor = raw_minor;
            self.smoothed_orient = raw_orient;
            self.has_footprint = true;
        } else if advance_smoothing {
            self.smoothed_major += 0.35 * (raw_major - self.smoothed_major);
            self.smoothed_minor += 0.35 * (raw_minor - self.smoothed_minor);
            // Shortest angular interpolation modulo pi (ellipses are 180-deg symmetric)
            let mut d_ang = raw_orient - self.smoothed_orient;
            while d_ang > std::f64::consts::FRAC_PI_2 {
                d_ang -= std::f64::consts::PI;
            }
            while d_ang < -std::f64::consts::FRAC_PI_2 {
                d_ang += std::f64::consts::PI;
            }
            self.smoothed_orient += 0.30 * d_ang;
        }

        let semi_major = self.smoothed_major;
        let semi_minor = self.smoothed_minor.min(semi_major);
        let area = std::f64::consts::PI * semi_major * semi_minor;
        let speed = self.tracked_vel.x.hypot(self.tracked_vel.y);
        let heading = self.tracked_vel.y.atan2(self.tracked_vel.x);

        let mut disrupted_count = 0usize;
        let mut peak_atten = 0.0f64;
        for l in links {
            if l.motion_z_score >= 1.8 {
                disrupted_count += 1;
                if l.attenuation_db > peak_atten {
                    peak_atten = l.attenuation_db;
                }
            }
        }

        let trail_span = if self.motion_trail.len() >= 2 {
            self.motion_trail
                .first()
                .zip(self.motion_trail.last())
                .map_or(0.0, |(a, b)| a.distance(*b))
        } else {
            0.0
        };

        let (classification, est_height) = if disrupted_count >= 4 && area >= 1.45 {
            ("Broad / Multi-Target".to_string(), 1.72)
        } else if disrupted_count <= 1 && peak_atten < 4.0 && area < 0.45 && speed < 0.35 && trail_span < 0.4 {
            ("Small / Gesture".to_string(), 0.85)
        } else if speed >= 0.25 || trail_span >= 0.45 {
            ("Person (Moving)".to_string(), 1.70)
        } else {
            ("Person (Stationary)".to_string(), 1.65)
        };

        TargetEstimate {
            center,
            semi_major_meters: semi_major,
            semi_minor_meters: semi_minor,
            orientation_radians: self.smoothed_orient,
            footprint_area_m2: area,
            estimated_height_meters: est_height,
            speed_mps: speed,
            heading_radians: heading,
            classification,
        }
    }

    fn compute_projection(&self, links: &[&RFLinkState], grid: &VoxelGrid) -> Vec<f64> {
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
                    .min_by(|(_, a), (_, b)| a.squared_distance(mid).total_cmp(&b.squared_distance(mid)))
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
            temp[base + c] = 0.15 * left + 0.70 * mid + 0.15 * right;
        }
    }
    let mut out = vec![0.0; values.len()];
    for r in 0..rows {
        for c in 0..cols {
            let up = if r > 0 { temp[(r - 1) * cols + c] } else { temp[r * cols + c] };
            let mid = temp[r * cols + c];
            let down = if r + 1 < rows { temp[(r + 1) * cols + c] } else { temp[r * cols + c] };
            out[r * cols + c] = 0.15 * up + 0.70 * mid + 0.15 * down;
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
