use crate::types::{FloorBounds, FloorPlan, Point2D, VoxelGrid};

pub fn segment_intersection(a: Point2D, b: Point2D, c: Point2D, d: Point2D) -> Option<Point2D> {
    let rx = b.x - a.x;
    let ry = b.y - a.y;
    let sx = d.x - c.x;
    let sy = d.y - c.y;
    let denom = rx * sy - ry * sx;
    if denom.abs() < 1e-9 {
        return None;
    }
    let qpx = c.x - a.x;
    let qpy = c.y - a.y;
    let t = (qpx * sy - qpy * sx) / denom;
    let u = (qpx * ry - qpy * rx) / denom;
    if (0.0..=1.0).contains(&t) && (0.0..=1.0).contains(&u) {
        Some(Point2D::new(a.x + t * rx, a.y + t * ry))
    } else {
        None
    }
}

pub fn point_to_segment_distance(p: Point2D, a: Point2D, b: Point2D) -> f64 {
    let abx = b.x - a.x;
    let aby = b.y - a.y;
    let len_sq = abx * abx + aby * aby;
    if len_sq < 1e-12 {
        return p.distance(a);
    }
    let t = (((p.x - a.x) * abx + (p.y - a.y) * aby) / len_sq).clamp(0.0, 1.0);
    p.distance(Point2D::new(a.x + t * abx, a.y + t * aby))
}

pub fn wall_crossings(a: Point2D, b: Point2D, plan: &FloorPlan) -> (usize, f64) {
    let mut count = 0usize;
    let mut loss_db = 0.0f64;
    for wall in &plan.walls {
        if let Some(hit) = segment_intersection(a, b, wall.start, wall.end) {
            let in_door = plan
                .doors
                .iter()
                .any(|d| point_to_segment_distance(hit, d.start, d.end) < 0.15);
            if !in_door {
                count += 1;
                loss_db += wall.attenuation_db();
            }
        }
    }
    (count, loss_db)
}

pub fn floor_bounds(plan: &FloorPlan, padding: f64) -> FloorBounds {
    let mut min_x = f64::INFINITY;
    let mut max_x = f64::NEG_INFINITY;
    let mut min_y = f64::INFINITY;
    let mut max_y = f64::NEG_INFINITY;

    for w in &plan.walls {
        for p in [w.start, w.end] {
            if p.x.is_finite() && p.y.is_finite() {
                min_x = min_x.min(p.x);
                max_x = max_x.max(p.x);
                min_y = min_y.min(p.y);
                max_y = max_y.max(p.y);
            }
        }
    }
    for o in &plan.objects {
        if o.center.x.is_finite() && o.center.y.is_finite() {
            min_x = min_x.min(o.center.x);
            max_x = max_x.max(o.center.x);
            min_y = min_y.min(o.center.y);
            max_y = max_y.max(o.center.y);
        }
    }

    if !min_x.is_finite() || !max_x.is_finite() || !min_y.is_finite() || !max_y.is_finite() {
        return FloorBounds {
            min_x: -3.0,
            max_x: 3.0,
            min_y: -3.0,
            max_y: 3.0,
        };
    }

    let pad = if padding.is_finite() { padding.max(0.0) } else { 0.0 };
    FloorBounds {
        min_x: min_x - pad,
        max_x: max_x + pad,
        min_y: min_y - pad,
        max_y: max_y + pad,
    }
}

pub fn build_voxel_grid(bounds: FloorBounds, cell_size: f64, max_voxels: usize) -> VoxelGrid {
    let safe_bounds = if bounds.min_x.is_finite()
        && bounds.max_x.is_finite()
        && bounds.min_y.is_finite()
        && bounds.max_y.is_finite()
    {
        bounds
    } else {
        FloorBounds {
            min_x: -3.0,
            max_x: 3.0,
            min_y: -3.0,
            max_y: 3.0,
        }
    };
    let max_v = max_voxels.max(16);
    let w = safe_bounds.width().min(500.0);
    let h = safe_bounds.height().min(500.0);
    let mut resolved = if cell_size.is_finite() { cell_size.max(0.15) } else { 0.35 };
    let mut cols = (w / resolved).ceil().clamp(4.0, max_v as f64) as usize;
    let mut rows = (h / resolved).ceil().clamp(4.0, max_v as f64) as usize;
    while cols.saturating_mul(rows) > max_v && (cols > 4 || rows > 4) {
        resolved *= 1.12;
        cols = (w / resolved).ceil().clamp(4.0, max_v as f64) as usize;
        rows = (h / resolved).ceil().clamp(4.0, max_v as f64) as usize;
    }

    let mut centers = Vec::with_capacity(cols.saturating_mul(rows));
    for r in 0..rows {
        for c in 0..cols {
            centers.push(Point2D::new(
                safe_bounds.min_x + (c as f64 + 0.5) * resolved,
                safe_bounds.min_y + (r as f64 + 0.5) * resolved,
            ));
        }
    }

    VoxelGrid {
        columns: cols,
        rows,
        cell_size: resolved,
        origin: Point2D::new(safe_bounds.min_x, safe_bounds.min_y),
        centers,
    }
}
