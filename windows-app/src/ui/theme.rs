//! Dusk & Dawn dual theme palette matching macOS `StagePalette` RGB values exactly.
//!
//! Provides portable `Rgba`, Win32 GDI `COLORREF` (`0x00BBGGRR`), and GDI+ `ARGB` (`0xAARRGGBB`)
//! conversions so all floating chrome panels and spatial cards share exact visual parity.

use macstage_core::model::ThemeTone;
use serde::{Deserialize, Serialize};

/// 8-bit sRGB + Alpha color value.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Rgba {
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub a: u8,
}

impl Rgba {
    pub const fn new(r: u8, g: u8, b: u8, a: u8) -> Self {
        Self { r, g, b, a }
    }

    pub fn from_f32(r: f32, g: f32, b: f32, a: f32) -> Self {
        let to_u8 = |v: f32| (v.clamp(0.0, 1.0) * 255.0).round() as u8;
        Self {
            r: to_u8(r),
            g: to_u8(g),
            b: to_u8(b),
            a: to_u8(a),
        }
    }

    /// Win32 GDI `COLORREF` (`0x00BBGGRR`).
    #[inline]
    pub const fn to_colorref(self) -> u32 {
        (self.r as u32) | ((self.g as u32) << 8) | ((self.b as u32) << 16)
    }

    /// GDI+ / Direct2D packed `ARGB` (`0xAARRGGBB`).
    #[inline]
    pub const fn to_argb(self) -> u32 {
        ((self.a as u32) << 24)
            | ((self.r as u32) << 16)
            | ((self.g as u32) << 8)
            | (self.b as u32)
    }

    #[inline]
    pub const fn with_alpha(self, a: u8) -> Self {
        Self { a, ..self }
    }
}

/// Complete Dusk / Dawn visual palette (1:1 parity with `macos-app/Sources/ThemeAndBackground.swift`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WinPalette {
    pub tone: ThemeTone,
    pub is_dark: bool,
    pub canvas_top: Rgba,
    pub canvas_bottom: Rgba,
    pub accent: Rgba,
    pub accent_soft: Rgba,
    pub card_bg: Rgba,
    pub card_elevated_bg: Rgba,
    pub panel_bg: Rgba,
    pub rim_border: Rgba,
    pub rim_highlight: Rgba,
    pub text_primary: Rgba,
    pub text_secondary: Rgba,
    pub text_muted: Rgba,
    pub input_bg: Rgba,
    pub live_green: Rgba,
    pub urgent_amber: Rgba,
    /// Cool ice-blue tint for normal active/selected bottom-rail item.
    pub ribbon_select_tint: Rgba,
    /// Warm amber-gold tint for double-click pinned bottom-rail item.
    pub ribbon_pin_tint: Rgba,
}

impl WinPalette {
    pub fn for_tone(tone: ThemeTone) -> Self {
        match tone {
            ThemeTone::Dusk => Self {
                tone,
                is_dark: true,
                canvas_top: Rgba::from_f32(0.035, 0.042, 0.062, 1.0),
                canvas_bottom: Rgba::from_f32(0.055, 0.064, 0.092, 1.0),
                accent: Rgba::from_f32(0.890, 0.714, 0.475, 1.0),
                accent_soft: Rgba::from_f32(0.890, 0.714, 0.475, 0.18),
                card_bg: Rgba::from_f32(0.090, 0.102, 0.138, 0.84),
                card_elevated_bg: Rgba::from_f32(0.115, 0.128, 0.168, 0.92),
                panel_bg: Rgba::from_f32(0.068, 0.078, 0.108, 0.90),
                rim_border: Rgba::from_f32(1.0, 1.0, 1.0, 0.13),
                rim_highlight: Rgba::from_f32(1.0, 1.0, 1.0, 0.24),
                text_primary: Rgba::from_f32(0.965, 0.955, 0.935, 1.0),
                text_secondary: Rgba::from_f32(0.67, 0.68, 0.72, 1.0),
                text_muted: Rgba::from_f32(1.0, 1.0, 1.0, 0.42),
                input_bg: Rgba::from_f32(0.0, 0.0, 0.0, 0.32),
                live_green: Rgba::from_f32(0.24, 0.82, 0.52, 1.0),
                urgent_amber: Rgba::from_f32(0.95, 0.64, 0.25, 1.0),
                ribbon_select_tint: Rgba::from_f32(0.30, 0.78, 1.00, 1.0),
                ribbon_pin_tint: Rgba::from_f32(0.98, 0.72, 0.24, 1.0),
            },
            ThemeTone::Gallery => Self {
                tone,
                is_dark: false,
                canvas_top: Rgba::from_f32(0.968, 0.955, 0.928, 1.0),
                canvas_bottom: Rgba::from_f32(0.935, 0.916, 0.880, 1.0),
                accent: Rgba::from_f32(0.710, 0.460, 0.165, 1.0),
                accent_soft: Rgba::from_f32(0.710, 0.460, 0.165, 0.13),
                card_bg: Rgba::from_f32(1.0, 1.0, 1.0, 0.84),
                card_elevated_bg: Rgba::from_f32(1.0, 1.0, 1.0, 0.94),
                panel_bg: Rgba::from_f32(0.985, 0.978, 0.962, 0.94),
                rim_border: Rgba::from_f32(0.0, 0.0, 0.0, 0.09),
                rim_highlight: Rgba::from_f32(1.0, 1.0, 1.0, 0.85),
                text_primary: Rgba::from_f32(0.11, 0.11, 0.13, 1.0),
                text_secondary: Rgba::from_f32(0.40, 0.39, 0.37, 1.0),
                text_muted: Rgba::from_f32(0.0, 0.0, 0.0, 0.42),
                input_bg: Rgba::from_f32(0.0, 0.0, 0.0, 0.045),
                live_green: Rgba::from_f32(0.24, 0.82, 0.52, 1.0),
                urgent_amber: Rgba::from_f32(0.95, 0.64, 0.25, 1.0),
                ribbon_select_tint: Rgba::from_f32(0.08, 0.48, 0.88, 1.0),
                ribbon_pin_tint: Rgba::from_f32(0.78, 0.46, 0.04, 1.0),
            },
        }
    }

    /// Parses CLI theme flag (`dusk` | `dawn` | `gallery` | `dark` | `light`).
    pub fn parse_theme_arg(raw: &str) -> Option<ThemeTone> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "dusk" | "dark" | "night" => Some(ThemeTone::Dusk),
            "dawn" | "gallery" | "light" | "day" => Some(ThemeTone::Gallery),
            _ => None,
        }
    }

    /// Cycles between Dusk and Dawn (Gallery).
    pub fn toggle(tone: ThemeTone) -> ThemeTone {
        match tone {
            ThemeTone::Dusk => ThemeTone::Gallery,
            ThemeTone::Gallery => ThemeTone::Dusk,
        }
    }
}
