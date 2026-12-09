//! Dusk & Dawn dual Liquid Glass WCAG 2.1 AA/AAA theme palette (Round 4 parity).
//!
//! Provides portable `Rgba`, WCAG 2.1 relative luminance & contrast-ratio helpers,
//! Win32 GDI `COLORREF` (`0x00BBGGRR`), and GDI+ `ARGB` (`0xAARRGGBB`) conversions
//! so all floating chrome panels and spatial cards share exact visual parity.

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

    /// Constructs an opaque `Rgba` from a 24-bit `0xRRGGBB` hex literal.
    #[inline]
    pub const fn from_hex(hex: u32) -> Self {
        Self {
            r: ((hex >> 16) & 0xFF) as u8,
            g: ((hex >> 8) & 0xFF) as u8,
            b: (hex & 0xFF) as u8,
            a: 255,
        }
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

    /// WCAG 2.1 relative luminance in `[0.0, 1.0]`.
    pub fn relative_luminance(self) -> f64 {
        let lin = |c: u8| {
            let s = (c as f64) / 255.0;
            if s <= 0.03928 {
                s / 12.92
            } else {
                ((s + 0.055) / 1.055).powf(2.4)
            }
        };
        0.2126 * lin(self.r) + 0.7152 * lin(self.g) + 0.0722 * lin(self.b)
    }

    /// WCAG 2.1 contrast ratio in `[1.0, 21.0]`.
    pub fn contrast_ratio(self, other: Self) -> f64 {
        let l1 = self.relative_luminance();
        let l2 = other.relative_luminance();
        let (hi, lo) = if l1 >= l2 { (l1, l2) } else { (l2, l1) };
        (hi + 0.05) / (lo + 0.05)
    }
}

/// Complete Dusk / Dawn Liquid Glass WCAG 2.1 AA/AAA visual palette (Round 4 parity).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WinPalette {
    pub tone: ThemeTone,
    pub is_dark: bool,
    pub canvas_top: Rgba,
    pub canvas_bottom: Rgba,
    pub accent: Rgba,
    pub on_accent: Rgba,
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
    pub danger_red: Rgba,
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
                canvas_top: Rgba::from_hex(0x0B0D13),
                canvas_bottom: Rgba::from_hex(0x0F121A),
                accent: Rgba::from_hex(0xECC182),
                on_accent: Rgba::from_hex(0x110F0C),
                accent_soft: Rgba::from_hex(0xECC182).with_alpha(46),
                card_bg: Rgba::from_hex(0x1A1D27),
                card_elevated_bg: Rgba::from_hex(0x20232E),
                panel_bg: Rgba::from_hex(0x14161F),
                rim_border: Rgba::from_hex(0x2F3445),
                rim_highlight: Rgba::from_f32(1.0, 1.0, 1.0, 0.24),
                text_primary: Rgba::from_hex(0xF7F6F3),
                text_secondary: Rgba::from_hex(0xBEC2CE),
                text_muted: Rgba::from_hex(0x9197A6),
                input_bg: Rgba::from_hex(0x11131C),
                live_green: Rgba::from_hex(0x49DA91),
                urgent_amber: Rgba::from_hex(0xF9B04D),
                danger_red: Rgba::from_hex(0xFA716B),
                ribbon_select_tint: Rgba::from_hex(0x60CDFF),
                ribbon_pin_tint: Rgba::from_hex(0xFCBF4B),
            },
            ThemeTone::Gallery => Self {
                tone,
                is_dark: false,
                canvas_top: Rgba::from_hex(0xF8F6F2),
                canvas_bottom: Rgba::from_hex(0xEFECE6),
                accent: Rgba::from_hex(0x935412),
                on_accent: Rgba::from_hex(0xFFFEFC),
                accent_soft: Rgba::from_hex(0x935412).with_alpha(33),
                card_bg: Rgba::from_hex(0xFFFDFB),
                card_elevated_bg: Rgba::from_hex(0xFFFFFE),
                panel_bg: Rgba::from_hex(0xFCFBFA),
                rim_border: Rgba::from_hex(0xDFDCD6),
                rim_highlight: Rgba::from_f32(1.0, 1.0, 1.0, 0.85),
                text_primary: Rgba::from_hex(0x191A1F),
                text_secondary: Rgba::from_hex(0x4F5057),
                text_muted: Rgba::from_hex(0x66676E),
                input_bg: Rgba::from_hex(0xF3F1EC),
                live_green: Rgba::from_hex(0x0F733D),
                urgent_amber: Rgba::from_hex(0x975102),
                danger_red: Rgba::from_hex(0xBC2624),
                ribbon_select_tint: Rgba::from_hex(0x0C60BE),
                ribbon_pin_tint: Rgba::from_hex(0x955203),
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
