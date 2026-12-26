//! Half-block mark art: what `--logo` puts beside the headline number.
//!
//! No art is bundled (see `logos.zig`); the tests draw synthetic marks.

const tui = @import("tuiz");

/// Widest a mark may be, in cells. A row that carries one is buffered for a
/// mark this wide: art takes up to two truecolor escapes a cell, far more than
/// the canvas scratch holds (`tui.logo.maxRowBytes`).
pub const max_cells: usize = 128;

/// One mark, in whichever of the two art formats suits it.
///
/// The choice is a property of the source, not a preference. Art with a
/// colour ramp or gradient of its own has to be a bitmap or it stops being
/// that brand. Art that is a single flat ink has no reason to spend 32 bytes
/// a cell carrying one repeated colour, and vector exports are very often
/// near-black, which on a dark panel means a bitmap renders an invisible
/// mark. Those take the mask and get their ink from the palette.
pub const Mark = union(enum) {
    bitmap: tui.logo.Bitmap,
    mask: Inked,

    pub const Inked = struct { art: tui.logo.Mask, ink: tui.Rgb };

    pub fn cols(self: Mark) usize {
        return switch (self) {
            .bitmap => |b| b.w,
            .mask => |m| m.art.w,
        };
    }

    pub fn rows(self: Mark) usize {
        return switch (self) {
            .bitmap => |b| b.rows(),
            .mask => |m| m.art.rows(),
        };
    }

    pub fn writeRow(self: Mark, w: anytype, row: usize) !void {
        switch (self) {
            .bitmap => |b| try tui.logo.writeBitmapRow(w, b, row),
            .mask => |m| try tui.logo.writeMaskRow(w, m.art, m.ink, row),
        }
    }
};
