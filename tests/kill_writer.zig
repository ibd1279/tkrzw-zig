//! Writer process for the killed-writer durability test
//! (src/kill_writer_test.zig).
//!
//!   kill_writer <database path> <record count>
//!
//! Opens a TreeDBM, writes the records, calls synchronize, prints "synced" on
//! stdout and then waits to be killed with the database still open. It waits
//! by reading stdin, which the test holds open as a pipe: if the test process
//! dies first, the read hits end of file and the writer exits, so it never
//! outlives the test.
const std = @import("std");
const tkrzw = @import("tkrzw_zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const db_path = args.next() orelse return error.MissingDatabasePath;
    const count_arg = args.next() orelse return error.MissingRecordCount;
    const record_count = try std.fmt.parseInt(usize, count_arg, 10);

    const sf = try tkrzw.StdFile.create(allocator);
    var db = try tkrzw.TreeDBM.init(sf.asFile(), allocator);
    const open_st = db.openAdvanced(io, db_path, true, .{ .truncate = true }, .{});
    if (!open_st.isOk()) return error.OpenFailed;

    var key_buf: [16]u8 = undefined;
    for (0..record_count) |i| {
        const key = try std.fmt.bufPrint(&key_buf, "key-{d:0>6}", .{i});
        const set_st = db.set(io, key, "value-0123456789", true, null);
        if (!set_st.isOk()) return error.SetFailed;
    }
    const sync_st = db.synchronize(io, false);
    if (!sync_st.isOk()) return error.SynchronizeFailed;

    var out_buf: [16]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    try stdout.interface.writeAll("synced\n");
    try stdout.interface.flush();

    // The database is left open: the process is killed with it open, as a
    // crashed writer would leave it.
    var in_buf: [16]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &in_buf);
    _ = stdin.interface.takeByte() catch {};
    // Reached only if the test went away without killing the writer. Exit
    // without closing the database, as a killed writer would.
    std.process.exit(3);
}
