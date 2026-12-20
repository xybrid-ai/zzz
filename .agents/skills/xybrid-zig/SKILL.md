---
name: xybrid-zig
description: Write, refactor, or review Zig using Xybrid conventions. Use for API design, bounded work, buffer ownership, error handling, data layout, hot loops and correctness tests.
---

# Xybrid Zig

We borrow a design priority from [TigerBeetle’s TigerStyle](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/TIGER_STYLE.md).
Protect **safety** first, then **performance**, then **developer experience**.
Make the tradeoff concrete. A borrowed slice saves a copy only if its caller
can guarantee the backing storage outlives every reader.

Read the target project's instructions and relevant nested `AGENTS.md` files.
Local contracts, naming, build steps and test requirements take precedence.
Check `zig version` against the project pin. Use the matching language guide
when available and `zig env` to locate the installed standard library.

## Design the contract

Before coding, identify the inputs you can trust, the resource that limits
the operation and an observable result that would catch a broken implementation.

- **Ownership.** Say who allocates, who frees and what invalidates each
  borrowed view. For example, growing a list can invalidate slices into it.
  Let the caller supply a buffer or allocator when it controls the lifetime.
- **Bounds.** Give requests a limit on bytes and work. Bound queue depth and
  retries. Define what happens at capacity. For a long-running loop, show how
  it makes progress, waits when idle and responds to cancellation.
- **State.** Keep the data and the operations that maintain its invariants
  together. Prefer a tagged union when states carry different data. Specify
  what the caller can still use after a partial failure.
- **Representation.** Use explicit widths and byte order for stored and wire
  values. Use `usize` for in-memory indexing. Check conversions at the boundary.
  Specify units in names and document non-obvious layout, alignment and strides.

## Make failure paths explicit

Validate external lengths, offsets and conversions before allocating or
slicing. Return errors for malformed input. Reserve assertions for internal
invariants. Check fixed layout relationships at comptime. Where two components
share an invariant, verify it on both sides, such as before encoding a record
and after decoding it.

Put `defer` beside each temporary resource and `errdefer` beside acquisitions
that must unwind on failed initialization. Propagate errors with `try`. Catch
them for recovery, useful context or translation. At a C ABI boundary, map
failures to the status or error value the C header specifies. Keep Zig error
unions inside Zig.

This view borrows the input. Checking the offset first makes subtraction safe
and avoids computing an untrusted sum.

```zig
const std = @import("std");

fn window(bytes: []const u8, offset: usize, len: usize) error{Truncated}![]const u8 {
    if (offset > bytes.len or len > bytes.len - offset) return error.Truncated;
    return bytes[offset..][0..len];
}

test "a view may end at the boundary but never wrap around" {
    try std.testing.expectEqualStrings("bc", try window("abc", 1, 2));
    try std.testing.expectEqualStrings("", try window("abc", 3, 0));
    try std.testing.expectError(error.Truncated, window("abc", 4, 0));
    try std.testing.expectError(error.Truncated, window("abc", 1, std.math.maxInt(usize)));
}
```

## Make costs visible

- Estimate the bytes moved, allocations and calls per unit of work. For a
  scan that only reads timestamps, consider a contiguous timestamp slice.
  When every field travels together, a slice of records may be simpler.
- Choose the implementation and validate dimensions once outside hot loops.
  Pass the loop the slices and parameters it uses. Reuse scratch space where
  allocations dominate. Account for the peak memory retained by reuse.
- Preserve a simple reference or fallback when specializing. Compare equivalent
  inputs on the target hardware with the same build mode and concurrency.
  Report the time saved alongside any extra memory or change in precision.

## Write for the next reader

Use `zig fmt`. Default to `PascalCase` types, `camelCase` functions and
`snake_case` variables and fields. Preserve established domain terms and public
names. Import modules by namespace. Keep policy decisions in the caller and
extract helpers around one operation with a clear contract. Explain the reason
for unusual constraints. Keep diagnostics off stdout when it carries data.

## Test and review

- For a fix, reproduce the failure on the old code. Exercise the smallest valid
  input, the exact limit and one beyond it. Test cleanup on partial failure
  when acquiring multiple resources.
- For optimized code, compare against a simple implementation and an independent
  expected result. Two implementations can share the same bug. For example,
  a codec round trip can pass with the wrong byte order. Check a known byte
  sequence from the format specification too. State numerical tolerances.
- In review, lead with the failing input, violated invariant and observable
  consequence. Give a test that would detect it. Separate correctness issues
  from style preferences.
- Run the project's relevant checks. Report what ran, what skipped and what
  remains unverified. Keep correctness results separate from timing claims.
