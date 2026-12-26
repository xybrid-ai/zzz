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
