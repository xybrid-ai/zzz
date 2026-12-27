//! The colours and layout constants of every screen: muted teal-greys for
//! chrome, one gold accent, and the data ramps. This is the only file that
//! names a colour; the `tuiz` widgets take theirs as arguments.

const tui = @import("tuiz");

const viewport = @import("../viewport.zig");

pub const bold = tui.color.bold;
pub const reset = tui.color.reset;

const fg = tui.color.fg;

pub const text_hex = "#f5f7f7";
pub const export_background = "#0a1418";
pub const text = fg(text_hex); // headline + primary values
pub const sub = fg("#8fb3ba"); // secondary values
pub const mid = fg("#6f959c"); // row labels
pub const label = fg("#4d777f"); // section labels / captions
pub const faint = fg("#37565c"); // denominators, hints, idle chrome
pub const disabled = fg("#6f7d82"); // unavailable actions and model choices
pub const sep = fg("#2c525a"); // title-bar separators, idle units
pub const idle_number = fg("#2f5c64"); // hero number while idle (last run)
pub const accent = fg("#f5c518"); // gold — title, hero number, keys
pub const accent_dark = fg("#8a6f1e"); // unit under the hero number
pub const green = fg("#37d67a"); // status dot while running
pub const teal = fg("#2dd4bf"); // thermals-nominal verdict
pub const orange = fg("#fb923c"); // soc-warm verdict
pub const red = fg("#ef4444"); // throttling / disconnected
/// The three `z`s of the wordmark in the title bar, left to right: the hues
/// of the zzz icon's own ramp. They are the same whatever is running.
pub const logo = [3][]const u8{ fg("#328AE6"), fg("#A641D3"), fg("#EC46F4") };

pub const rule = fg("#14343a"); // horizontal rules
pub const axis = fg("#1e4249"); // chart axis

/// Race-column sparklines: the leader in the accent, the rest in a teal that
/// is still clearly brighter than `axis`.
pub const spark_lead = accent;
pub const spark_rest = fg("#3d7b85");

/// The prime-load lane under each race column's decode lane: dimmer than
/// either decode tone, since it is read second, and brighter than `axis`.
pub const spark_prime = fg("#26535e");

/// Hero chart ramp: light gold at the baseline (t=0, the first stop) to deep
/// teal at the peaks.
pub const chart_ramp = tui.Ramp{ .stops = &.{
    tui.Rgb.hex("#ffe08a"),
    tui.Rgb.hex("#f5c518"),
    tui.Rgb.hex("#c98a12"),
    tui.Rgb.hex("#2a6a78"),
} };

/// The ramp of the prime-load chart behind an idle hero, brightest at the
/// baseline.
pub const idle_ramp = tui.Ramp{ .stops = &.{
    tui.Rgb.hex("#2a6a78"),
    tui.Rgb.hex("#1f5561"),
    tui.Rgb.hex("#17454f"),
    tui.Rgb.hex("#123840"),
} };

/// Utilisation / temperature ramp, cool teal → red.
pub const heat_ramp = tui.Ramp{ .stops = &.{
    tui.Rgb.hex("#2dd4bf"),
    tui.Rgb.hex("#a3e635"),
    tui.Rgb.hex("#f5c518"),
    tui.Rgb.hex("#fb923c"),
    tui.Rgb.hex("#ef4444"),
} };

/// Memory bar fill: sky blue while a run is live, dim teal at idle.
pub const memory_fill = tui.Rgb.hex("#38bdf8");
pub const memory_fill_idle = tui.Rgb.hex("#1f5561");

/// Unfilled meter remainder: faint dots, so a near-zero reading still
/// shows the slot it could fill.
pub const meter_track = tui.meter.Track{ .glyph = "·", .sgr = faint };

pub const margin = viewport.margin;
pub const margin_pad = "  ";

comptime {
    @import("std").debug.assert(margin_pad.len == margin);
}

/// Chrome colours handed to the canvas.
pub const canvas_style = tui.Style{ .rule = rule, .label = label };

pub const limits = viewport.limits;
pub const rowWidth = viewport.rowWidth;
