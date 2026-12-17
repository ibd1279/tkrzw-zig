//! Killed-writer durability test: a separate process fills a TreeDBM and
//! synchronises it, the test kills that process with SIGKILL while the database
//! is still open, and the database is reopened and read back.
//!
//! Built only by `zig build test`, which passes the writer executable's path
//! through the `kill_writer_options` module.
const std = @import("std");
const tkrzw = @import("tkrzw_zig");
const options = @import("kill_writer_options");

const testing = std.testing;

/// Enough records for several TreeDBM leaves (8 KiB pages, about 28 bytes
/// per record) so splits and inner pages are written too. Every mutant of
/// synchronize tried (no flush at all, no leaf flush, no metadata) fails
/// at 1 record already; 5000 caught nothing more and took 4x as long.
const record_count: usize = 1000;

test "TreeDBM: records survive a writer killed after synchronize" {
    const io = testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf_a: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var buf_b: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = buf_a[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &buf_a)];
    const db_path = try std.fmt.bufPrint(&buf_b, "{s}/killed-writer.tkt", .{dir_path});
    var count_buf: [20]u8 = undefined;
    const count_arg = try std.fmt.bufPrint(&count_buf, "{d}", .{record_count});

    // stdin stays open until the writer is killed: the writer exits on its
    // own when it reads end of file, so it cannot outlive this process.
    var child = try std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = options.writer_path } },
        .argv = &.{ options.writer_path, db_path, count_arg },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    // Kills and reaps the writer on any failure; a no-op once it was waited for.
    errdefer child.kill(io);

    // The writer prints "synced" after synchronize. End of stream means it
    // exited first, which fails at once instead of waiting for the timeout.
    var line_buf: [64]u8 = undefined;
    var out = child.stdout.?.reader(io, &line_buf);
    const line = out.interface.takeDelimiterExclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return error.WriterExitedBeforeSync,
        else => return err,
    };
    try testing.expectEqualStrings("synced", line);

    try std.posix.kill(child.id.?, .KILL);
    const term = try child.wait(io);
    try testing.expect(term == .signal);

    var sf = try tkrzw.StdFile.create(allocator);
    var db = try tkrzw.TreeDBM.init(sf.asFile(), allocator);
    defer db.deinit(io);
    try testing.expect(db.openAdvanced(io, db_path, false, .{}, .{}).isOk());

    try testing.expectEqual(@as(i64, record_count), db.countSimple());
    var got = std.ArrayList(u8).empty;
    defer got.deinit(allocator);
    var key_buf: [16]u8 = undefined;
    for (0..record_count) |i| {
        got.clearRetainingCapacity();
        const key = try std.fmt.bufPrint(&key_buf, "key-{d:0>6}", .{i});
        const st = db.get(io, key, &got);
        try testing.expect(st.isOk());
        try testing.expectEqualStrings("value-0123456789", got.items);
    }
}
