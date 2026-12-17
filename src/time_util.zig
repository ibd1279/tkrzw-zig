const std = @import("std");

/// Returns the current wall-clock time as seconds since the Unix epoch.
/// Faithful port of tkrzw GetWallTime.
pub fn getWallTime(io: std.Io) f64 {
    const ts = std.Io.Clock.real.now(io);
    return @as(f64, @floatFromInt(ts.nanoseconds)) / 1_000_000_000.0;
}

/// Computes the 10-nanosecond-granularity timestamp base used by pushLast key
/// generation. Returns the number of 10ns units (1e-8 s) since the Unix epoch,
/// derived from wtime if non-negative or from the wall clock otherwise.
/// Faithful port of tkrzw's pushLast key quantization (WTIME_UNIT = 1e-8 s).
pub fn pushLastKeyBase(wtime: f64, io: std.Io) u64 {
    const t = if (wtime < 0) getWallTime(io) else wtime;
    const base: u64 = @trunc(t * 100_000_000.0);
    return base;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "getWallTime returns seconds since the epoch" {
    const t = getWallTime(std.testing.io);
    // Between 2023-11-14 and 2100-01-01 in seconds. A clock read in ms, us
    // or ns, or one returning 0, falls outside. Depends on the host clock
    // being set, not on timing.
    try std.testing.expect(t > 1_700_000_000.0);
    try std.testing.expect(t < 4_102_444_800.0);
}

test "pushLastKeyBase truncates wtime to 10 ns units like upstream PushLast" {
    // Upstream PushLast computes static_cast<int64_t>(wtime * 100000000)
    // (seq 0); oracle.cc gives these values.
    const cases = [_]struct { wtime: f64, base: u64 }{
        .{ .wtime = 0.0, .base = 0 },
        .{ .wtime = 0.29, .base = 28999999 },
        .{ .wtime = 1.5, .base = 150000000 },
        .{ .wtime = 1e-8, .base = 1 },
        .{ .wtime = 1764000000.25, .base = 176400000025000000 },
        .{ .wtime = 1764000000.123456789, .base = 176400000012345664 },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.base, pushLastKeyBase(c.wtime, std.testing.io));
    }
}
