use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize, Default)]
pub struct Point2D {
    pub x: f64,
    pub y: f64,
}

impl Point2D {
    pub fn new(x: f64, y: f64) -> Self {
        Self { x, y }
    }

    pub fn distance(&self, other: Point2D) -> f64 {
        (self.x - other.x).hypot(self.y - other.y)
    }

    pub fn squared_distance(&self, other: Point2D) -> f64 {
        let dx = self.x - other.x;
        let dy = self.y - other.y;
        dx * dx + dy * dy
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WallSegment {
    #[serde(default)]
    pub id: String,
    pub start: Point2D,
    pub end: Point2D,
    #[serde(default = "default_wall_height")]
    pub height: f64,
    #[serde(default = "default_wall_material")]
    pub material: String,
}

fn default_wall_height() -> f64 {
    2.6
}

fn default_wall_material() -> String {
    "drywall".to_string()
}

impl WallSegment {
    pub fn length(&self) -> f64 {
        self.start.distance(self.end)
    }

    pub fn attenuation_db(&self) -> f64 {
        match self.material.as_str() {
            "glass" => 2.0,
            "wood" => 3.5,
            "brick" => 6.5,
            "concrete" => 11.0,
            _ => 3.0,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DoorOpening {
    #[serde(default)]
    pub id: String,
    pub start: Point2D,
    pub end: Point2D,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RoomObject {
    #[serde(default)]
    pub id: String,
    pub category: String,
    pub center: Point2D,
    pub width: f64,
    pub depth: f64,
    #[serde(default)]
    pub yaw_radians: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct FloorPlan {
    #[serde(default)]
    pub id: String,
    #[serde(default = "default_plan_name")]
    pub name: String,
    #[serde(default)]
    pub walls: Vec<WallSegment>,
    #[serde(default)]
    pub doors: Vec<DoorOpening>,
    #[serde(default)]
    pub objects: Vec<RoomObject>,
}

fn default_plan_name() -> String {
    "My Space".to_string()
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FloorBounds {
    pub min_x: f64,
    pub max_x: f64,
    pub min_y: f64,
    pub max_y: f64,
}

impl FloorBounds {
    pub fn width(&self) -> f64 {
        (self.max_x - self.min_x).max(0.5)
    }

    pub fn height(&self) -> f64 {
        (self.max_y - self.min_y).max(0.5)
    }

    pub fn center(&self) -> Point2D {
        Point2D::new((self.min_x + self.max_x) * 0.5, (self.min_y + self.max_y) * 0.5)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VoxelGrid {
    pub columns: usize,
    pub rows: usize,
    pub cell_size: f64,
    pub origin: Point2D,
    #[serde(default)]
    pub centers: Vec<Point2D>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RFEmitter {
    pub id: String,
    pub name: String,
    #[serde(default = "default_unknown")]
    pub vendor: String,
    #[serde(default = "default_kind")]
    pub kind: String,
    pub position: Option<Point2D>,
    #[serde(default = "default_uncertainty")]
    pub position_uncertainty_meters: f64,
    #[serde(default = "default_tx_power")]
    pub tx_power_at1m: f64,
    #[serde(default = "default_path_loss")]
    pub path_loss_exponent: f64,
    #[serde(default)]
    pub is_stationary_anchor: bool,
    #[serde(default)]
    pub is_user_locked: bool,
    #[serde(default = "default_mobility")]
    pub mobility: String,
    #[serde(default = "default_rssi", alias = "lastRSSI")]
    pub last_rssi: f64,
    #[serde(default)]
    pub last_seen_ts: f64,
    #[serde(default)]
    pub sample_count: usize,
}

fn default_unknown() -> String { "Unknown".to_string() }
fn default_kind() -> String { "RF Beacon".to_string() }
fn default_uncertainty() -> f64 { 2.4 }
fn default_tx_power() -> f64 { -59.0 }
fn default_path_loss() -> f64 { 2.4 }
fn default_mobility() -> String { "Stationary".to_string() }
fn default_rssi() -> f64 { -85.0 }

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RFSample {
    pub emitter_id: String,
    pub timestamp: f64,
    pub rssi: f64,
    pub receiver_position: Point2D,
    pub tx_power_hint: Option<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedLinkBaseline {
    #[serde(alias = "emitterID")]
    pub emitter_id: String,
    pub baseline_mean: f64,
    pub baseline_variance: f64,
    pub is_locked: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RFLinkState {
    pub emitter_id: String,
    pub emitter_name: String,
    pub emitter_position: Point2D,
    pub receiver_position: Point2D,
    pub raw_rssi: f64,
    pub baseline_rssi: f64,
    pub attenuation_db: f64,
    pub rolling_variance: f64,
    pub motion_z_score: f64,
    pub packet_rate_hz: f64,
    pub wall_crossings: usize,
    pub is_through_wall: bool,
    pub max_fresnel_radius_meters: f64,
    pub recent_rssi_history: Vec<f64>,
}

/// Coarse target footprint & motion classification inferred purely from scalar RF RTI fields
/// (no specialized CSI/mmWave hardware required).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TargetEstimate {
    pub center: Point2D,
    pub semi_major_meters: f64,
    pub semi_minor_meters: f64,
    pub orientation_radians: f64,
    pub footprint_area_m2: f64,
    pub estimated_height_meters: f64,
    pub speed_mps: f64,
    pub heading_radians: f64,
    pub classification: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RTIFrame {
    pub timestamp: f64,
    pub grid: VoxelGrid,
    pub values: Vec<f64>,
    pub max_intensity: f64,
    pub peak_position: Option<Point2D>,
    pub through_wall_detected: bool,
    pub active_link_count: usize,
    pub mode: String,
    #[serde(default)]
    pub confidence: f64,
    #[serde(default)]
    pub motion_trail: Vec<Point2D>,
    #[serde(default)]
    pub target: Option<TargetEstimate>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArrangementUpdate {
    pub emitter_id: String,
    pub mobility: String,
    pub updated_position: Option<Point2D>,
    pub new_baseline_mean: Option<f64>,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LiveFramePayload {
    pub timestamp: f64,
    pub imu_stationary: bool,
    pub floor_plan: FloorPlan,
    pub receiver_position: Point2D,
    pub emitters: Vec<RFEmitter>,
    pub active_links: Vec<RFLinkState>,
    pub rti_frame: RTIFrame,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceSnapshot {
    pub schema_version: u32,
    pub floor_plan: FloorPlan,
    pub receiver_position: Point2D,
    pub emitters: Vec<RFEmitter>,
    pub baselines: Vec<SavedLinkBaseline>,
}
