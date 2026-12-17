//! Helper process for the cross-process no_wait file-lock test
//! (src/file_lock_test.zig).
//!
//!   lock-holder <kind: file|hash|tree|skip> <path> <writable: 0|1>
//!
//! Opens the requested file or database (holding its OS file lock), prints
//! "locked\n" on stdout, and waits until stdin reaches EOF before closing
//! cleanly and exiting 0.
const std = @import("std");
const tkrzw = @import("tkrzw_zig");

fn signalAndWait(io: std.Io) !void {
    var out_buf: [16]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    try stdout.interface.writeAll("locked\n");
    try stdout.interface.flush();

    var in_buf: [16]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &in_buf);
    _ = stdin.interface.takeByte() catch {};
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const kind = args.next() orelse return error.MissingKind;
    const path = args.next() orelse return error.MissingPath;
    const writable_arg = args.next() orelse return error.MissingWritable;
    const writable = std.mem.eql(u8, writable_arg, "1");

    const sf = try tkrzw.StdFile.create(allocator);
    if (std.mem.eql(u8, kind, "file")) {
        defer sf.asFile().deinit(allocator);
        const st = sf.asFile().open(io, path, writable, .{});
        if (!st.isOk()) return error.OpenFailed;
        try signalAndWait(io);
        _ = sf.asFile().close(io);
    } else if (std.mem.eql(u8, kind, "hash")) {
        var db = try tkrzw.HashDBM.init(sf.asFile(), 16, allocator);
        defer db.deinit(io);
        const st = db.open(io, path, writable, .{});
        if (!st.isOk()) return error.OpenFailed;
        try signalAndWait(io);
        _ = db.close(io);
    } else if (std.mem.eql(u8, kind, "tree")) {
        var db = try tkrzw.TreeDBM.init(sf.asFile(), allocator);
        defer db.deinit(io);
        const st = db.open(io, path, writable, .{});
        if (!st.isOk()) return error.OpenFailed;
        try signalAndWait(io);
        _ = db.close(io);
    } else if (std.mem.eql(u8, kind, "skip")) {
        var db = try tkrzw.SkipDBM.init(sf.asFile(), allocator, .{});
        defer db.deinit(io);
        const st = db.open(io, path, writable, .{});
        if (!st.isOk()) return error.OpenFailed;
        try signalAndWait(io);
        _ = db.close(io);
    } else {
        sf.asFile().deinit(allocator);
        return error.UnknownKind;
    }
}
