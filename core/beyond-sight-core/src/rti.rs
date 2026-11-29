use crate::types::{Point2D, RFLinkState, RTIFrame, VoxelGrid};

/// Radio Tomographic Imaging (RTI) & Variance-Based RTI solver using
/// the Woodbury dual Cholesky identity: Pi = C_x W^T (W C_x W^T + alpha * I_N)^-1.
pub struct RTISolver {
    pub excess_path_length_meters: f64,
    pub correlation_distance_meters: f64,
    pub regularization_alpha: f64,
    pub detection_threshold: f64,
    cache_key: String,
    cached_pi: Vec<f64>,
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
        }
    }
}

impl RTISolver {
    pub fn invalidate(&mut self) {
        self.cache_key.clear();
        self.cached_pi.clear();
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
            return RTIFrame {
                timestamp,
                grid,
                values: vec![0.0; m],
                max_intensity: 0.0,
                peak_position: None,
                through_wall_detected: false,
                active_link_count: 0,
                mode: mode.to_string(),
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
        }

        let mut y = vec![0.0; n];
        for (i, l) in links.iter().enumerate() {
            y[i] = match mode {
                "attenuation" => l.attenuation_db.max(0.0),
                "variance" => l.rolling_variance.sqrt().max(0.0),
                _ => 0.55 * l.attenuation_db.max(0.0) + 0.45 * (l.rolling_variance.sqrt() * 1.4).max(0.0),
            };
        }

        let mut values = vec![0.0; m];
        let mut max_val = 0.0;
        let mut max_idx: Option<usize> = None;

        for row in 0..m {
            let offset = row * n;
            let mut acc = 0.0;
            for col in 0..n {
                acc += self.cached_pi[offset + col] * y[col];
            }
            let clamped = acc.max(0.0);
            values[row] = clamped;
            if clamped > max_val {
                max_val = clamped;
                max_idx = Some(row);
            }
        }

        let peak_position = max_idx
            .filter(|_| max_val >= self.detection_threshold)
            .map(|idx| grid.centers[idx]);
        let through_wall_detected = links.iter().any(|l| {
            l.is_through_wall
                && l.motion_z_score >= 2.5
                && (l.attenuation_db >= 3.0 || l.rolling_variance >= 6.0)
        });

        RTIFrame {
            timestamp,
            grid,
            values,
            max_intensity: max_val,
            peak_position,
            through_wall_detected,
            active_link_count: n,
            mode: mode.to_string(),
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
