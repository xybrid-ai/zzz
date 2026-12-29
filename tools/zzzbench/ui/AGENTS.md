# Rendering

Screens render into a caller-supplied writer through `tuiz`; only `tty.zig`
writes to the terminal, which `zig build test` checks.

- `testdata/dashboard.golden` pins the dashboard bytes across terminal sizes and
  states. After an intended visual change, run `zig build update-golden`, read
  `git diff` on the snapshot, and commit it with the change. Never regenerate it
  to silence a failure you have not explained.
- `test_viewport.zig` asserts that a frame does not overflow its terminal, and
  lists the terminal sizes to try, some too small for any layout. Draw a new
  screen at all of them. `zig build test` samples the dashboard's cases; run
  `-Dexhaustive` (or `zig build ci`) after layout changes.
- Check narrow and wide layouts, and wide (CJK) text: widths are measured in
  cells, not bytes or code points.
- Device-supplied or engine-supplied text is untrusted: sanitize it before it
  reaches the terminal.
- Fixtures and snapshots use synthetic device names, IDs, paths, and numbers.
  Artwork is deferred; use the synthetic marks in `test_marks.zig`.
