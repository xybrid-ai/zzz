//! How large a screen the open layout is drawn for, in cells.
//!
//! Apart from the palette, because more than drawing depends on it: `ui/theme`
//! lays every screen out within these limits, and `series` keeps enough
//! history to fill the widest chart they allow.

const tui = @import("tuiz");

/// Outer gutter approximating the mock's card padding. Every row
/// starts this far in, and rules plus right-aligned content stop the
/// same distance before the terminal edge.
pub const margin: usize = 2;

/// The stacked header + hero + stats needs both a minimum width and a
/// minimum height: below 20 rows the hero number and its chart can't
/// coexist, so the bench bails to the too-small message rather than
/// drawing a broken frame.
pub const limits = tui.Limits{
    .min_cols = 56,
    .min_rows = 20,
    .max_cols = 200,
    .margin = margin,
};

/// Cells a row may take between the gutters, also on a terminal below
/// `limits`. For the screens drawn there all the same, because what they show
/// goes on for minutes and is said nowhere else.
pub fn rowWidth(port: tui.Viewport) usize {
    if (!port.too_small) return port.content_w;
    // A terminal that does not say how wide it is, is taken for the narrowest.
    const cols: usize = if (port.cols == 0) limits.min_cols else port.cols;
    return @min(cols - 1, limits.max_cols) -| 2 * margin;
}
