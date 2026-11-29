use crate::geometry::{floor_bounds, wall_crossings};
use crate::types::{FloorPlan, Point2D, RFSample};

pub struct LocalizationResult {
    pub position: Point2D,
    pub tx_power_at1m: f64,
    pub uncertainty_meters: f64,
    pub is_likely_stationary: bool,
}

/// Clamped synthetic-aperture Levenberg-Marquardt emitter localizer.
pub fn localize_emitter(
    samples: &[RFSample],
    plan: &FloorPlan,
    default_tx_power: f64,
    fixed_exponent: f64,
) -> Option<LocalizationResult> {
    if samples.len() < 6 {
        return None;
    }

    let (mut min_x, mut max_x, mut min_y, mut max_y) =
        (f64::INFINITY, f64::NEG_INFINITY, f64::INFINITY, f64::NEG_INFINITY);
    for s in samples {
        min_x = min_x.min(s.receiver_position.x);
        max_x = max_x.max(s.receiver_position.x);
        min_y = min_y.min(s.receiver_position.y);
        max_y = max_y.max(s.receiver_position.y);
    }
    let baseline = (max_x - min_x).hypot(max_y - min_y);
    if baseline < 0.75 {
        return None;
    }

    let clamp_bounds = if !plan.walls.is_empty() {
        floor_bounds(plan, 2.5)
    } else {
        crate::types::FloorBounds {
            min_x: min_x - 6.0,
            max_x: max_x + 6.0,
            min_y: min_y - 6.0,
            max_y: max_y + 6.0,
        }
    };

    let max_rssi = samples.iter().map(|s| s.rssi).fold(f64::NEG_INFINITY, f64::max);
    let mut sum_w = 0.0;
    let mut init_x = 0.0;
    let mut init_y = 0.0;
    for s in samples {
        let w = ((s.rssi - max_rssi) / 6.0).exp();
        sum_w += w;
        init_x += w * s.receiver_position.x;
        init_y += w * s.receiver_position.y;
    }

    let strongest = samples
        .iter()
        .filter(|s| s.rssi.is_finite() && s.receiver_position.x.is_finite() && s.receiver_position.y.is_finite())
        .max_by(|a, b| a.rssi.total_cmp(&b.rssi))?
        .receiver_position;
    let tx_hint = samples.iter().find_map(|s| s.tx_power_hint.filter(|v| v.is_finite()));
    let init_p0 = tx_hint.unwrap_or_else(|| default_tx_power.max(max_rssi + 3.0));
    let prior_w = if tx_hint.is_some() { 0.5 } else { 0.06 };
    let prior_target = tx_hint.unwrap_or(default_tx_power);
    let n = fixed_exponent.clamp(1.6, 4.0);
    let ln10 = 10.0_f64.ln();

    let seeds = [
        Point2D::new(init_x / sum_w.max(1e-9), init_y / sum_w.max(1e-9)),
        strongest,
        Point2D::new(strongest.x + 0.7, strongest.y),
        Point2D::new(strongest.x - 0.7, strongest.y),
        Point2D::new(strongest.x, strongest.y + 0.7),
        Point2D::new(strongest.x, strongest.y - 0.7),
    ];

    let mut best = (strongest.x, strongest.y, init_p0, f64::INFINITY);

    for seed in seeds {
        let mut cx = seed.x.clamp(clamp_bounds.min_x, clamp_bounds.max_x);
        let mut cy = seed.y.clamp(clamp_bounds.min_y, clamp_bounds.max_y);
        let mut cp0 = init_p0;
        let mut lambda = 0.1;
        let mut cur_cost = eval_cost(cx, cy, cp0, n, prior_w, prior_target, samples, plan);

        for _ in 0..28 {
            let (mut h00, mut h01, mut h02, mut h11, mut h12, mut h22) = (0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
            let (mut g0, mut g1, mut g2) = (0.0, 0.0, 0.0);
            let cand = Point2D::new(cx, cy);

            for s in samples {
                let dx = cx - s.receiver_position.x;
                let dy = cy - s.receiver_position.y;
                let dist_sq = dx * dx + dy * dy + 0.04;
                let dist = dist_sq.sqrt();
                let (_, wall_loss) = wall_crossings(s.receiver_position, cand, plan);
                let pred = cp0 - 10.0 * n * dist.log10() - wall_loss;
                let res = s.rssi - pred;
                let w = 1.0 / (1.0 + ((-55.0 - s.rssi) / 25.0).max(0.0));
                let coeff = -(10.0 * n) / (ln10 * dist_sq);
                let jx = coeff * dx;
                let jy = coeff * dy;

                h00 += w * jx * jx;
                h01 += w * jx * jy;
                h02 += w * jx;
                h11 += w * jy * jy;
                h12 += w * jy;
                h22 += w;

                g0 += w * jx * res;
                g1 += w * jy * res;
                g2 += w * res;
            }

            h22 += prior_w;
            g2 += prior_w * (prior_target - cp0);

            let Some((dx, dy, dp)) = solve_3x3(
                h00 + lambda * h00.max(1.0),
                h01,
                h02,
                h11 + lambda * h11.max(1.0),
                h12,
                h22 + lambda * h22.max(1.0),
                g0,
                g1,
                g2,
            ) else {
                lambda *= 10.0;
                continue;
            };

            let nx = (cx + dx.clamp(-1.5, 1.5)).clamp(clamp_bounds.min_x, clamp_bounds.max_x);
            let ny = (cy + dy.clamp(-1.5, 1.5)).clamp(clamp_bounds.min_y, clamp_bounds.max_y);
            let np0 = (cp0 + dp.clamp(-4.0, 4.0)).clamp(-78.0, -38.0);
            let new_cost = eval_cost(nx, ny, np0, n, prior_w, prior_target, samples, plan);

            if new_cost < cur_cost {
                let imp = cur_cost - new_cost;
                cx = nx;
                cy = ny;
                cp0 = np0;
                cur_cost = new_cost;
                lambda = (lambda * 0.4).max(1e-4);
                if imp < 1e-5 {
                    break;
                }
            } else {
                lambda = (lambda * 4.0).min(1e4);
            }
        }

        if cur_cost < best.3 {
            best = (cx, cy, cp0, cur_cost);
        }
    }

    let pos = Point2D::new(best.0, best.1);
    let mut sq_err = 0.0;
    for s in samples {
        let d = pos.distance(s.receiver_position).max(0.2);
        let (_, wall_loss) = wall_crossings(s.receiver_position, pos, plan);
        let pred = best.2 - 10.0 * n * d.log10() - wall_loss;
        let err = s.rssi - pred;
        sq_err += err * err;
    }
    let rmse = (sq_err / samples.len() as f64).sqrt();
    let unc = ((rmse / 3.5) * (2.2 / baseline.max(0.8)) * (8.0 / samples.len() as f64).sqrt())
        .clamp(0.25, 4.0);

    Some(LocalizationResult {
        position: pos,
        tx_power_at1m: best.2,
        uncertainty_meters: unc,
        is_likely_stationary: rmse < 6.5 && unc < 2.2,
    })
}

#[allow(clippy::too_many_arguments)]
fn eval_cost(
    x: f64,
    y: f64,
    p0: f64,
    n: f64,
    prior_w: f64,
    prior_target: f64,
    samples: &[RFSample],
    plan: &FloorPlan,
) -> f64 {
    let pt = Point2D::new(x, y);
    let mut cost = prior_w * (p0 - prior_target).powi(2);
    for s in samples {
        let dx = x - s.receiver_position.x;
        let dy = y - s.receiver_position.y;
        let d = (dx * dx + dy * dy + 0.04).sqrt();
        let (_, wall_loss) = wall_crossings(s.receiver_position, pt, plan);
        let pred = p0 - 10.0 * n * d.log10() - wall_loss;
        let r = s.rssi - pred;
        let w = 1.0 / (1.0 + ((-55.0 - s.rssi) / 25.0).max(0.0));
        cost += w * r * r;
    }
    cost
}

#[allow(clippy::too_many_arguments)]
fn solve_3x3(
    a00: f64, a01: f64, a02: f64,
    a11: f64, a12: f64, a22: f64,
    b0: f64, b1: f64, b2: f64,
) -> Option<(f64, f64, f64)> {
    let det = a00 * (a11 * a22 - a12 * a12) - a01 * (a01 * a22 - a12 * a02) + a02 * (a01 * a12 - a11 * a02);
    if det.abs() <= 1e-12 {
        return None;
    }
    let dx = b0 * (a11 * a22 - a12 * a12) - a01 * (b1 * a22 - a12 * b2) + a02 * (b1 * a12 - a11 * b2);
    let dy = a00 * (b1 * a22 - a12 * b2) - b0 * (a01 * a22 - a12 * a02) + a02 * (a01 * b2 - b1 * a02);
    let dz = a00 * (a11 * b2 - b1 * a12) - a01 * (a01 * b2 - b1 * a02) + b0 * (a01 * a12 - a11 * a02);
    Some((dx / det, dy / det, dz / det))
}
