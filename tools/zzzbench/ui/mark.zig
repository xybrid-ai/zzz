//! Half-block mark art: what `--logo` puts beside the headline number.
//!
//! No art is bundled (see `logos.zig`); the tests draw synthetic marks.

const tui = @import("tuiz");

/// Widest a mark may be, in cells. A row that carries one is buffered for a
/// mark this wide: art takes up to two truecolor escapes a cell, far more than
/// the canvas scratch holds (`tui.logo.maxRowBytes`).
pub const max_cells: usize = 128;

/// One mark, in the art format its source needs: a bitmap for art with colours
/// of its own, and a mask for art of a single colour, which gets its ink from
/// the palette because the colour of the source is often too dark for the
/// screen.
pub const Mark = union(enum) {
    bitmap: tui.logo.Bitmap,
    mask: Inked,

    const Inked = struct { art: tui.logo.Mask, ink: tui.Rgb };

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
