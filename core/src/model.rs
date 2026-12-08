//! Cross-platform core domain models for Stage (MacStage).

use serde::{Deserialize, Deserializer, Serialize};

/// 2D point in logical or physical coordinates.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

impl Point {
    #[inline]
    pub const fn new(x: f64, y: f64) -> Self {
        Self { x, y }
    }

    #[inline]
    pub fn is_finite(self) -> bool {
        self.x.is_finite() && self.y.is_finite()
    }

    #[inline]
    pub fn sanitized(self) -> Self {
        Self {
            x: if self.x.is_finite() { self.x } else { 0.0 },
            y: if self.y.is_finite() { self.y } else { 0.0 },
        }
    }
}

/// 2D size.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Size {
    pub width: f64,
    pub height: f64,
}

impl Size {
    #[inline]
    pub const fn new(width: f64, height: f64) -> Self {
        Self { width, height }
    }

    #[inline]
    pub fn is_finite(self) -> bool {
        self.width.is_finite() && self.height.is_finite()
    }
}

/// Axis-aligned rectangle matching CoreGraphics `CGRect` / Win32 work-area semantics.
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub const ZERO: Self = Self {
        x: 0.0,
        y: 0.0,
        width: 0.0,
        height: 0.0,
    };

    #[inline]
    pub const fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }

    #[inline]
    pub fn min_x(self) -> f64 {
        self.x
    }

    #[inline]
    pub fn max_x(self) -> f64 {
        self.x + self.width
    }

    #[inline]
    pub fn min_y(self) -> f64 {
        self.y
    }

    #[inline]
    pub fn max_y(self) -> f64 {
        self.y + self.height
    }

    #[inline]
    pub fn mid_x(self) -> f64 {
        self.x + self.width * 0.5
    }

    #[inline]
    pub fn mid_y(self) -> f64 {
        self.y + self.height * 0.5
    }

    #[inline]
    pub fn center(self) -> Point {
        Point::new(self.mid_x(), self.mid_y())
    }

    #[inline]
    pub fn is_finite(self) -> bool {
        self.x.is_finite()
            && self.y.is_finite()
            && self.width.is_finite()
            && self.height.is_finite()
            && self.max_x().is_finite()
            && self.max_y().is_finite()
            && (self.max_x() - self.min_x()).is_finite()
            && (self.max_y() - self.min_y()).is_finite()
    }

    /// True if all coordinates & derived bounds are finite, dimensions are non-negative,
    /// and any positive span does not collapse to zero under IEEE-754 ULP rounding.
    #[inline]
    pub fn is_valid_finite(self) -> bool {
        self.is_finite()
            && self.width >= 0.0
            && self.height >= 0.0
            && (self.width == 0.0 || self.max_x() > self.min_x())
            && (self.height == 0.0 || self.max_y() > self.min_y())
            && self.mid_x().is_finite()
            && self.mid_y().is_finite()
    }

    #[inline]
    pub fn is_empty(self) -> bool {
        !self.is_finite() || self.width <= 0.0 || self.height <= 0.0
    }

    /// Replaces non-finite coordinates or overflowing `x+width`/`y+height` bounds (e.g. `(-3047, -1e308, 3044, -1e308)`)
    /// with `0.0` and clamps dimensions to `>= 0.0`.
    #[inline]
    pub fn sanitized(self) -> Self {
        let x_ok = self.x.is_finite() && self.width.is_finite() && (self.x + self.width).is_finite();
        let y_ok = self.y.is_finite() && self.height.is_finite() && (self.y + self.height).is_finite();
        let x = if x_ok { self.x } else { 0.0 };
        let y = if y_ok { self.y } else { 0.0 };
        let width = if x_ok && self.width > 0.0 { self.width } else { 0.0 };
        let height = if y_ok && self.height > 0.0 { self.height } else { 0.0 };
        let r = Self {
            x,
            y,
            width,
            height,
        };
        if !r.is_finite() {
            Self::ZERO
        } else {
            r
        }
    }

    /// CoreGraphics `CGRectContainsPoint` semantics (`[min, max)`).
    #[inline]
    pub fn contains_point(self, p: Point) -> bool {
        if self.is_empty() || !p.is_finite() {
            return false;
        }
        p.x >= self.x && p.x < self.max_x() && p.y >= self.y && p.y < self.max_y()
    }

    /// CoreGraphics `CGRectContainsRect` semantics.
    #[inline]
    pub fn contains_rect(self, other: Rect) -> bool {
        if self.is_empty() || other.is_empty() {
            return false;
        }
        other.x >= self.x
            && other.max_x() <= self.max_x()
            && other.y >= self.y
            && other.max_y() <= self.max_y()
    }

    /// Returns the intersection rectangle if the two rectangles overlap or touch.
    #[inline]
    pub fn intersection(self, other: Rect) -> Option<Rect> {
        if !self.is_finite()
            || !other.is_finite()
            || self.width < 0.0
            || self.height < 0.0
            || other.width < 0.0
            || other.height < 0.0
        {
            return None;
        }
        let x1 = self.x.max(other.x);
        let y1 = self.y.max(other.y);
        let x2 = self.max_x().min(other.max_x());
        let y2 = self.max_y().min(other.max_y());
        if x2 < x1 || y2 < y1 {
            return None;
        }
        let w = x2 - x1;
        let h = y2 - y1;
        if !w.is_finite() || !h.is_finite() {
            return None;
        }
        Some(Rect::new(x1, y1, w, h))
    }

    /// Strict interior overlap test (area > 0).
    #[inline]
    pub fn overlaps_strictly(self, other: Rect) -> bool {
        match self.intersection(other) {
            Some(inter) => inter.width > 0.0 && inter.height > 0.0,
            None => false,
        }
    }
}

/// Platform-independent display metadata matching `StageDisplayDescriptor`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DisplayDescriptor {
    pub id: u32,
    pub name: String,
    pub raw_name: String,
    pub hardware_key: String,
    pub width_pt: i32,
    pub height_pt: i32,
    pub is_primary: bool,
    /// Optional DPI scale factor (1.0 = 96 DPI on Windows / 1x on macOS; 1.5 = 150%; 2.0 = Retina).
    #[serde(default = "default_dpi_scale_percent")]
    pub dpi_scale_percent: u32,
}

fn default_dpi_scale_percent() -> u32 {
    100
}

impl DisplayDescriptor {
    pub fn new(
        id: u32,
        name: impl Into<String>,
        raw_name: impl Into<String>,
        hardware_key: impl Into<String>,
        width_pt: i32,
        height_pt: i32,
        is_primary: bool,
    ) -> Self {
        Self {
            id,
            name: name.into(),
            raw_name: raw_name.into(),
            hardware_key: hardware_key.into(),
            width_pt,
            height_pt,
            is_primary,
            dpi_scale_percent: 100,
        }
    }

    pub fn persistence_key(&self) -> String {
        if self.hardware_key.is_empty() {
            format!("id:{}", self.id)
        } else {
            format!("hw:{}", self.hardware_key)
        }
    }

    pub fn display_label(&self) -> String {
        let role = if self.is_primary { "主屏" } else { "副屏" };
        format!("{}（{} · {}×{}）", self.name, role, self.width_pt, self.height_pt)
    }

    pub fn dpi_scale(&self) -> f64 {
        let pct = self.dpi_scale_percent.max(50).min(800);
        (pct as f64) / 100.0
    }
}

/// Canonical special entity IDs.
pub struct EntityId;

impl EntityId {
    pub const ANTIGRAVITY: &'static str = "agent-antigravity";
    pub const CLAUDE: &'static str = "agent-claude";
    pub const OMP: &'static str = "agent-omp";
    pub const WECHAT: &'static str = "app-wechat";
    pub const CHROME: &'static str = "app-chrome";

    pub const DEFAULT_RIBBON: &'static [&'static str] =
        &[Self::ANTIGRAVITY, Self::WECHAT, Self::CLAUDE];
    pub const SPATIAL_PRIORITY: &'static [&'static str] = &[
        Self::ANTIGRAVITY,
        Self::WECHAT,
        Self::CLAUDE,
        Self::OMP,
        Self::CHROME,
    ];
}

/// Canonical bundle / app IDs.
pub struct BundleId;

impl BundleId {
    pub const MAC_STAGE: &'static str = "local.macstage.desktop";
    pub const WECHAT: &'static str = "com.tencent.xinWeChat";
    pub const CLAUDE: &'static str = "com.anthropic.claudefordesktop";
    pub const ANTIGRAVITY: &'static str = "com.google.antigravity";
    pub const CHROME: &'static str = "com.google.Chrome";
    pub const FLCLASH: &'static str = "com.follow.clash";
    pub const MAGPIE: &'static str = "com.yetone.magpie";
    pub const OMP_CLI: &'static str = "local.cli.omp";
    pub const CODEX_CLI: &'static str = "local.cli.codex";
}

/// Top-level workspace view mode with legacy persisted `"focus"` / `"ribbon"` compatibility.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ViewMode {
    Spatial,
    Stage,
}

impl ViewMode {
    pub fn title(self) -> &'static str {
        match self {
            Self::Spatial => "空间",
            Self::Stage => "舞台",
        }
    }

    /// Parses current and legacy persisted values: `"focus"` -> `(Stage, Some(1))`, `"ribbon"`/`"stage"` -> `(Stage, None)`.
    pub fn from_persisted(raw: &str) -> Option<(Self, Option<usize>)> {
        match raw {
            "spatial" => Some((Self::Spatial, None)),
            "focus" => Some((Self::Stage, Some(1))),
            "ribbon" | "stage" => Some((Self::Stage, None)),
            _ => None,
        }
    }
}

impl<'de> Deserialize<'de> for ViewMode {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = String::deserialize(deserializer)?;
        Self::from_persisted(&raw)
            .map(|(m, _)| m)
            .ok_or_else(|| serde::de::Error::custom(format!("Unknown ViewMode: {}", raw)))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ThemeTone {
    Dusk,
    Gallery,
}

impl ThemeTone {
    pub fn title(self) -> &'static str {
        match self {
            Self::Dusk => "暗夜",
            Self::Gallery => "晨光",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum ThemePreference {
    System,
    Gallery,
    Dusk,
}

impl ThemePreference {
    pub fn title(self) -> &'static str {
        match self {
            Self::System => "跟随电脑",
            Self::Gallery => "白天",
            Self::Dusk => "黑夜",
        }
    }
}

/// Normalized `[0, 1]` crop region of interest with minimum dimension clamp `0.18`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct CropRoi {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl CropRoi {
    pub const FULL: Self = Self { x: 0.0, y: 0.0, width: 1.0, height: 1.0 };
    pub const WECHAT_CHAT: Self = Self { x: 0.34, y: 0.0, width: 0.66, height: 0.86 };
    pub const ANTIGRAVITY_MAIN: Self = Self { x: 0.245, y: 0.07, width: 0.505, height: 0.81 };
    pub const CLAUDE_MAIN: Self = Self { x: 0.265, y: 0.06, width: 0.705, height: 0.80 };
    pub const IDE_SESSION: Self = Self { x: 0.54, y: 0.03, width: 0.46, height: 0.97 };
    pub const ASSISTANT_MAIN: Self = Self { x: 0.24, y: 0.0, width: 0.76, height: 1.0 };
    pub const CENTER_FOCUS: Self = Self { x: 0.16, y: 0.04, width: 0.68, height: 0.94 };

    pub fn clamped(self) -> Self {
        let raw_w = if self.width.is_finite() { self.width } else { 1.0 };
        let raw_h = if self.height.is_finite() { self.height } else { 1.0 };
        let raw_x = if self.x.is_finite() { self.x } else { 0.0 };
        let raw_y = if self.y.is_finite() { self.y } else { 0.0 };
        let w = raw_w.clamp(0.18, 1.0);
        let h = raw_h.clamp(0.18, 1.0);
        let cx = raw_x.clamp(0.0, 1.0 - w);
        let cy = raw_y.clamp(0.0, 1.0 - h);
        Self {
            x: cx,
            y: cy,
            width: w,
            height: h,
        }
    }
}

pub type WindowBounds = Rect;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppWindowInfo {
    pub window_id: u64,
    pub title: String,
    pub bounds: WindowBounds,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RunningApp {
    pub pid: u32,
    pub name: String,
    pub bundle_id: String,
    pub app_path: String,
    pub is_active: bool,
    pub window_count: usize,
    pub primary_window_id: Option<u64>,
    pub window_title: String,
    pub bounds: Option<WindowBounds>,
    pub windows: Option<Vec<AppWindowInfo>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiscoveredAgent {
    pub id: String,
    pub name: String,
    pub bundle_id: String,
    pub app_path: Option<String>,
    pub mode_label: String,
    pub cwd: Option<String>,
    pub cli_command: Option<String>,
    pub source: String,
    pub running: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StoredMessage {
    pub id: String,
    pub entity_id: String,
    pub sub_id: String,
    pub role: String,
    pub author: String,
    pub text: String,
    pub time_label: String,
    pub status: String,
    pub progress: Option<i32>,
    pub attachments: Option<Vec<String>>,
    pub created_at: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum StageEntityKind {
    Agent,
    DesktopApp,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StageEntity {
    pub id: String,
    pub base_id: String,
    pub pid: u32,
    pub name: String,
    pub kind: StageEntityKind,
    pub bundle_id: String,
    pub app_path: Option<String>,
    pub cli_command: Option<String>,
    pub cwd: Option<String>,
    pub mode_label: String,
    pub window_id: Option<u64>,
    pub window_title: String,
    pub window_bounds: Option<WindowBounds>,
    pub window_badge: Option<String>,
    pub window_count: usize,
    pub is_active: bool,
    pub last_active_at: f64,
    pub is_running: bool,
    pub is_streaming: bool,
    pub unread_count: usize,
    pub summary: String,
    pub active_sub_id: String,
}

impl StageEntity {
    pub fn has_cli_runner(&self) -> bool {
        if self.bundle_id == BundleId::OMP_CLI || self.bundle_id == BundleId::CODEX_CLI {
            return true;
        }
        self.cli_command
            .as_deref()
            .map(|s| !s.trim().is_empty())
            .unwrap_or(false)
    }

    /// Visual equivalence ignoring high-frequency `last_active_at` changes.
    pub fn is_visually_equivalent(&self, other: &Self) -> bool {
        self.id == other.id
            && self.base_id == other.base_id
            && self.pid == other.pid
            && self.name == other.name
            && self.kind == other.kind
            && self.bundle_id == other.bundle_id
            && self.app_path == other.app_path
            && self.cli_command == other.cli_command
            && self.cwd == other.cwd
            && self.mode_label == other.mode_label
            && self.window_id == other.window_id
            && self.window_title == other.window_title
            && self.window_bounds == other.window_bounds
            && self.window_badge == other.window_badge
            && self.window_count == other.window_count
            && self.is_active == other.is_active
            && self.is_running == other.is_running
            && self.is_streaming == other.is_streaming
            && self.unread_count == other.unread_count
            && self.summary == other.summary
            && self.active_sub_id == other.active_sub_id
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AgentTranscriptKind {
    Antigravity,
    Claude,
    Omp,
}

pub fn format_byte_size(bytes: u64) -> String {
    if bytes < 1024 {
        format!("{} B", bytes)
    } else if bytes < 1024 * 1024 {
        format!("{} KB", bytes / 1024)
    } else {
        format!("{:.1} MB", (bytes as f64) / (1024.0 * 1024.0))
    }
}

/// Safely truncates a UTF-8 string to at most `max_chars` Unicode scalar values.
#[inline]
pub fn prefix_chars(s: &str, max_chars: usize) -> &str {
    match s.char_indices().nth(max_chars) {
        Some((idx, _)) => &s[..idx],
        None => s,
    }
}

/// Ultra-fast zero-dependency non-cryptographic hasher (FxHash) for internal transient lookup tables.
#[derive(Default, Clone, Copy)]
pub(crate) struct FastHasher {
    hash: u64,
}

impl std::hash::Hasher for FastHasher {
    #[inline]
    fn write(&mut self, bytes: &[u8]) {
        const K: u64 = 0x517c_c1b7_2722_0a95;
        let mut h = self.hash;
        let mut chunks = bytes.chunks_exact(8);
        for chunk in &mut chunks {
            let word = u64::from_ne_bytes(chunk.try_into().unwrap());
            h = (h.rotate_left(5) ^ word).wrapping_mul(K);
        }
        let rem = chunks.remainder();
        if !rem.is_empty() {
            let mut tail = 0u64;
            for &b in rem {
                tail = (tail << 8) | (b as u64);
            }
            h = (h.rotate_left(5) ^ tail).wrapping_mul(K);
        }
        self.hash = h;
    }

    #[inline]
    fn write_u64(&mut self, i: u64) {
        self.hash = (self.hash.rotate_left(5) ^ i).wrapping_mul(0x517c_c1b7_2722_0a95);
    }

    #[inline]
    fn write_usize(&mut self, i: usize) {
        self.write_u64(i as u64);
    }

    #[inline]
    fn finish(&self) -> u64 {
        self.hash
    }
}

#[derive(Default, Clone, Copy)]
pub(crate) struct FastBuildHasher;

impl std::hash::BuildHasher for FastBuildHasher {
    type Hasher = FastHasher;
    #[inline]
    fn build_hasher(&self) -> FastHasher {
        FastHasher { hash: 0 }
    }
}

pub(crate) type FastHashMap<K, V> = std::collections::HashMap<K, V, FastBuildHasher>;
pub(crate) type FastHashSet<K> = std::collections::HashSet<K, FastBuildHasher>;
