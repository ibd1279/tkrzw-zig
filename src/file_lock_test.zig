//! Cross-process no_wait file-lock contention tests (#38, #42).
//!
//! Spawns `lock-holder` in a separate OS process to hold a real shared or
//! exclusive OS file lock on StdFile, HashDBM, TreeDBM, and SkipDBM, then
//! verifies that `open(..., .{ .no_wait = true })` fails immediately with
//! SYSTEM_ERROR on conflict, allows compatible shared readers, and succeeds
//! once the child releases the lock.
const std = @import("std");
const tkrzw = @import("tkrzw_zig");
const options = @import("lock_holder_options");

const testing = std.testing;

const Kind = enum { file, hash, tree, skip };

fn kindArg(k: Kind) []const u8 {
    return switch (k) {
        .file => "file",
        .hash => "hash",
        .tree => "tree",
        .skip => "skip",
    };
}

fn spawnHolder(io: std.Io, kind: Kind, path: []const u8, writable: bool) !std.process.Child {
    var child = try std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = options.holder_path } },
        .argv = &.{ options.holder_path, kindArg(kind), path, if (writable) "1" else "0" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    errdefer child.kill(io);

    var line_buf: [64]u8 = undefined;
    var out = child.stdout.?.reader(io, &line_buf);
    const line = out.interface.takeDelimiterExclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return error.HolderExitedEarly,
        else => return err,
    };
    try testing.expectEqualStrings("locked", line);
    return child;
}

fn releaseHolder(io: std.Io, child: *std.process.Child) !void {
    if (child.stdin) |stdin_file| {
        stdin_file.close(io);
        child.stdin = null;
    }
    const term = try child.wait(io);
    try testing.expect(term == .exited and term.exited == 0);
}

fn createEmptyTarget(io: std.Io, allocator: std.mem.Allocator, kind: Kind, path: []const u8) !void {
    const sf = try tkrzw.StdFile.create(allocator);
    switch (kind) {
        .file => {
            defer sf.asFile().deinit(allocator);
            try testing.expect(sf.asFile().open(io, path, true, .{ .truncate = true }).isOk());
            try testing.expect(sf.asFile().close(io).isOk());
        },
        .hash => {
            var db = try tkrzw.HashDBM.init(sf.asFile(), 16, allocator);
            defer db.deinit(io);
            try testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());
            try testing.expect(db.close(io).isOk());
        },
        .tree => {
            var db = try tkrzw.TreeDBM.init(sf.asFile(), allocator);
            defer db.deinit(io);
            try testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());
            try testing.expect(db.close(io).isOk());
        },
        .skip => {
            var db = try tkrzw.SkipDBM.init(sf.asFile(), allocator, .{});
            defer db.deinit(io);
            try testing.expect(db.open(io, path, true, .{ .truncate = true }).isOk());
            try testing.expect(db.close(io).isOk());
        },
    }
}

fn tryOpenNoWait(io: std.Io, allocator: std.mem.Allocator, kind: Kind, path: []const u8, writable: bool) !tkrzw.Status {
    const sf = try tkrzw.StdFile.create(allocator);
    const opts = tkrzw.OpenOptions{ .no_wait = true };
    switch (kind) {
        .file => {
            defer sf.asFile().deinit(allocator);
            const st = sf.asFile().open(io, path, writable, opts);
            if (st.isOk()) _ = sf.asFile().close(io);
            return st;
        },
        .hash => {
            var db = try tkrzw.HashDBM.init(sf.asFile(), 16, allocator);
            defer db.deinit(io);
            const st = db.open(io, path, writable, opts);
            if (st.isOk()) _ = db.close(io);
            return st;
        },
        .tree => {
            var db = try tkrzw.TreeDBM.init(sf.asFile(), allocator);
            defer db.deinit(io);
            const st = db.open(io, path, writable, opts);
            if (st.isOk()) _ = db.close(io);
            return st;
        },
        .skip => {
            var db = try tkrzw.SkipDBM.init(sf.asFile(), allocator, .{});
            defer db.deinit(io);
            const st = db.open(io, path, writable, opts);
            if (st.isOk()) _ = db.close(io);
            return st;
        },
    }
}

fn runCrossProcessLockSuite(kind: Kind, filename: []const u8) !void {
    const io = testing.io;
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf_a: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var buf_b: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = buf_a[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &buf_a)];
    const path = try std.fmt.bufPrint(&buf_b, "{s}/{s}", .{ dir_path, filename });

    try createEmptyTarget(io, allocator, kind, path);

    // 1. Child holds exclusive writable lock -> both writable and read-only no_wait fail immediately.
    {
        var holder = try spawnHolder(io, kind, path, true);
        errdefer holder.kill(io);

        const wr_st = try tryOpenNoWait(io, allocator, kind, path, true);
        try testing.expectEqual(tkrzw.Code.SYSTEM_ERROR, wr_st.code);

        const ro_st = try tryOpenNoWait(io, allocator, kind, path, false);
        try testing.expectEqual(tkrzw.Code.SYSTEM_ERROR, ro_st.code);

        try releaseHolder(io, &holder);

        // Once the child releases the lock, writable open succeeds.
        const after_st = try tryOpenNoWait(io, allocator, kind, path, true);
        try testing.expectEqual(tkrzw.Code.SUCCESS, after_st.code);
    }

    // 2. Child holds shared read-only lock -> read-only no_wait succeeds, writable fails immediately.
    {
        var holder = try spawnHolder(io, kind, path, false);
        errdefer holder.kill(io);

        const ro_st = try tryOpenNoWait(io, allocator, kind, path, false);
        try testing.expectEqual(tkrzw.Code.SUCCESS, ro_st.code);

        const wr_st = try tryOpenNoWait(io, allocator, kind, path, true);
        try testing.expectEqual(tkrzw.Code.SYSTEM_ERROR, wr_st.code);

        try releaseHolder(io, &holder);
    }
}

test "cross-process no_wait: StdFile" {
    try runCrossProcessLockSuite(.file, "lock.dat");
}

test "cross-process no_wait: HashDBM" {
    try runCrossProcessLockSuite(.hash, "lock.tkh");
}

test "cross-process no_wait: TreeDBM" {
    try runCrossProcessLockSuite(.tree, "lock.tkt");
}

test "cross-process no_wait: SkipDBM" {
    try runCrossProcessLockSuite(.skip, "lock.tks");
}
