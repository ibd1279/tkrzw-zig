//! Behavioural golden: replays the operation scenarios of
//! tests/golden/ops/spec.txt through PolyDBM on all six backends and compares
//! every step with tests/golden/ops/expected.txt, which record_ops.py recorded
//! against the official tkrzw library (1.0.34). The rendering below must stay
//! in lockstep with record_ops.py.
//!
//! Steps listed in tests/golden/ops/known_divergences.txt are allowed to
//! differ; the test fails if any other step differs, or if an allowlisted step
//! now matches upstream (so the allowlist only ever shrinks). See
//! tests/golden/ops/README.md.

const std = @import("std");
const tkrzw = @import("tkrzw_zig");
const PolyDBM = tkrzw.PolyDBM;
const PolyCursor = tkrzw.PolyCursor;
const PolyError = tkrzw.dbm_poly.PolyError;
const Status = tkrzw.Status;
const CompareExpected = tkrzw.CompareExpected;
const CompareDesired = tkrzw.CompareDesired;

const ops_dir = "tests/golden/ops";
const exts = [_][]const u8{ "tkh", "tkt", "tks", "tkmt", "tkmb", "tkmc" };

/// Mirrors tuning() in record_ops.py.
fn numBuckets(ext: []const u8) i64 {
    if (std.mem.eql(u8, ext, "tkh") or std.mem.eql(u8, ext, "tkmt")) return 31;
    return 0;
}

fn errName(err: anyerror) []const u8 {
    return switch (err) {
        error.UnknownError => "UNKNOWN_ERROR",
        error.SystemError => "SYSTEM_ERROR",
        error.NotImplemented => "NOT_IMPLEMENTED_ERROR",
        error.PreconditionError => "PRECONDITION_ERROR",
        error.InvalidArgument => "INVALID_ARGUMENT_ERROR",
        error.Canceled => "CANCELED_ERROR",
        error.NotFound => "NOT_FOUND_ERROR",
        error.PermissionError => "PERMISSION_ERROR",
        error.Infeasible => "INFEASIBLE_ERROR",
        error.Duplication => "DUPLICATION_ERROR",
        error.BrokenData => "BROKEN_DATA_ERROR",
        error.NetworkError => "NETWORK_ERROR",
        error.ApplicationError => "APPLICATION_ERROR",
        else => @errorName(err),
    };
}

fn parseBytes(arena: std.mem.Allocator, tok: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, tok, "hex:")) {
        const h = tok[4..];
        const out = try arena.alloc(u8, h.len / 2);
        _ = try std.fmt.hexToBytes(out, h);
        return out;
    }
    if (tok.len >= 2 and tok[0] == '"' and tok[tok.len - 1] == '"') return tok[1 .. tok.len - 1];
    return error.BadSpec;
}

fn parseBool(tok: []const u8) !bool {
    if (std.mem.eql(u8, tok, "true")) return true;
    if (std.mem.eql(u8, tok, "false")) return false;
    return error.BadSpec;
}

fn appendHex(out: *std.ArrayList(u8), arena: std.mem.Allocator, bytes: []const u8) !void {
    const digits = "0123456789abcdef";
    try out.appendSlice(arena, " hex:");
    for (bytes) |b| {
        try out.append(arena, digits[b >> 4]);
        try out.append(arena, digits[b & 15]);
    }
}

const Replayer = struct {
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    ext: []const u8,
    db: PolyDBM,
    cur: PolyCursor,
    open: bool = true,
    aborted: bool = false,

    fn openDb(self: *Replayer, truncate: bool) !PolyDBM {
        return PolyDBM.open(self.path, .{
            .writable = true,
            .file_options = .{ .truncate = truncate },
            .num_buckets = numBuckets(self.ext),
        }, self.io, self.alloc);
    }

    fn deinit(self: *Replayer) void {
        if (!self.open) return;
        self.cur.deinit(self.io);
        _ = self.db.close(self.io);
        self.db.deinit(self.io);
        self.open = false;
    }

    /// Runs one step; returns "<STATUS>[ result...]".
    fn run(self: *Replayer, toks: []const []const u8) ![]const u8 {
        const a = self.arena;
        var out: std.ArrayList(u8) = .empty;
        if (self.aborted) return "ABORTED";
        const op = toks[0];
        const args = toks[1..];
        const io = self.io;
        const db = &self.db;
        var k: std.ArrayList(u8) = .empty;
        defer k.deinit(self.alloc);
        var v: std.ArrayList(u8) = .empty;
        defer v.deinit(self.alloc);

        const eq = std.mem.eql;
        var st: Status = undefined;
        var with_kv = false;
        if (eq(u8, op, "set")) {
            st = db.set(io, try parseBytes(a, args[0]), try parseBytes(a, args[1]), try parseBool(args[2]));
        } else if (eq(u8, op, "get") or eq(u8, op, "remove_get")) {
            // The port has no RemoveAndGet; get + remove is equivalent in a
            // single-threaded replay.
            const key = try parseBytes(a, args[0]);
            const val = db.get(a, io, key) catch |err| return errName(err);
            if (eq(u8, op, "remove_get")) {
                const rst = db.remove(io, key);
                if (!rst.isOk()) return @tagName(rst.code);
            }
            try out.appendSlice(a, "SUCCESS");
            try appendHex(&out, a, val);
            return out.items;
        } else if (eq(u8, op, "remove")) {
            st = db.remove(io, try parseBytes(a, args[0]));
        } else if (eq(u8, op, "append")) {
            st = db.append(io, try parseBytes(a, args[0]), try parseBytes(a, args[1]), try parseBytes(a, args[2]));
        } else if (eq(u8, op, "cas")) {
            const exp: CompareExpected = if (eq(u8, args[1], "any")) .any else if (eq(u8, args[1], "absent")) .absent else .{ .exact = try parseBytes(a, args[1]) };
            const des: CompareDesired = if (eq(u8, args[2], "remove")) .remove else .{ .set = try parseBytes(a, args[2]) };
            st = db.compareExchange(io, try parseBytes(a, args[0]), exp, des, null, null);
        } else if (eq(u8, op, "increment")) {
            var current: i64 = 0;
            const delta = try std.fmt.parseInt(i64, args[1], 10);
            const initial = try std.fmt.parseInt(i64, args[2], 10);
            st = db.increment(io, try parseBytes(a, args[0]), delta, &current, initial);
            if (st.isOk()) return std.fmt.allocPrint(a, "SUCCESS {d}", .{current});
        } else if (eq(u8, op, "count")) {
            return std.fmt.allocPrint(a, "SUCCESS {d}", .{db.count(io)});
        } else if (eq(u8, op, "clear")) {
            st = db.clear(io);
        } else if (eq(u8, op, "sync")) {
            st = db.synchronize(io, false);
        } else if (eq(u8, op, "rebuild")) {
            st = db.rebuild(io);
        } else if (eq(u8, op, "close_reopen")) {
            self.cur.deinit(io);
            st = db.close(io);
            db.deinit(io);
            self.open = false;
            if (!st.isOk()) {
                self.aborted = true;
                return @tagName(st.code);
            }
            self.db = self.openDb(false) catch |err| {
                self.aborted = true;
                return errName(err);
            };
            self.cur = try PolyCursor.init(&self.db, io);
            self.open = true;
            return "SUCCESS";
        } else if (eq(u8, op, "pop_first")) {
            st = db.popFirst(io, &k, &v) catch |err| return errName(err);
            with_kv = true;
        } else if (eq(u8, op, "cur_first")) {
            st = self.cur.first(io);
        } else if (eq(u8, op, "cur_last")) {
            st = self.cur.last(io);
        } else if (eq(u8, op, "cur_jump")) {
            st = self.cur.jump(io, try parseBytes(a, args[0]));
        } else if (eq(u8, op, "cur_jump_lower")) {
            st = self.cur.jumpLower(io, try parseBytes(a, args[0]), try parseBool(args[1]));
        } else if (eq(u8, op, "cur_jump_upper")) {
            st = self.cur.jumpUpper(io, try parseBytes(a, args[0]), try parseBool(args[1]));
        } else if (eq(u8, op, "cur_next")) {
            st = self.cur.next(io);
        } else if (eq(u8, op, "cur_prev")) {
            st = self.cur.previous(io);
        } else if (eq(u8, op, "cur_get")) {
            st = self.cur.get(self.alloc, io, &k, &v);
            with_kv = true;
        } else if (eq(u8, op, "cur_step")) {
            st = self.cur.step(io, &k, &v);
            with_kv = true;
        } else if (eq(u8, op, "cur_set")) {
            st = self.cur.set(io, try parseBytes(a, args[0]), null, null);
        } else if (eq(u8, op, "cur_remove")) {
            st = self.cur.remove(io, null, null);
        } else {
            std.debug.print("unknown op {s}\n", .{op});
            return error.BadSpec;
        }
        try out.appendSlice(a, @tagName(st.code));
        if (with_kv and st.isOk()) {
            try appendHex(&out, a, k.items);
            try appendHex(&out, a, v.items);
        }
        return out.items;
    }
};

const Scenario = struct {
    name: []const u8,
    steps: std.ArrayList([]const []const u8) = .empty,
};

fn parseSpec(arena: std.mem.Allocator, text: []const u8) !std.ArrayList(Scenario) {
    var list: std.ArrayList(Scenario) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var toks: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, line, " \t");
        while (it.next()) |t| try toks.append(arena, t);
        if (std.mem.eql(u8, toks.items[0], "scenario")) {
            try list.append(arena, .{ .name = toks.items[1] });
        } else {
            try list.items[list.items.len - 1].steps.append(arena, toks.items);
        }
    }
    return list;
}

/// Maps "<ext> <scenario> <idx>" to the rest of the line.
fn parseLines(arena: std.mem.Allocator, text: []const u8, strip_comment: bool) !std.StringHashMap([]const u8) {
    var map = std.StringHashMap([]const u8).init(arena);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var reason: []const u8 = "";
        if (strip_comment) {
            if (std.mem.indexOfScalar(u8, line, '#')) |h| {
                reason = std.mem.trim(u8, line[h + 1 ..], " ");
                line = std.mem.trim(u8, line[0..h], " ");
            }
        }
        var end: usize = line.len;
        var n: usize = 0;
        for (line, 0..) |c, i| {
            if (c != ' ') continue;
            n += 1;
            if (n == 3) {
                end = i;
                break;
            }
        }
        const id = line[0..end];
        try map.put(id, if (strip_comment) reason else if (end < line.len) line[end + 1 ..] else "");
    }
    return map;
}

test "golden ops: port replays upstream-recorded operation scenarios" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cwd = std.Io.Dir.cwd();
    const spec_text = try cwd.readFileAlloc(io, ops_dir ++ "/spec.txt", arena, .unlimited);
    const exp_text = try cwd.readFileAlloc(io, ops_dir ++ "/expected.txt", arena, .unlimited);
    const known_text = cwd.readFileAlloc(io, ops_dir ++ "/known_divergences.txt", arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    const scenarios = try parseSpec(arena, spec_text);
    const expected = try parseLines(arena, exp_text, false);
    const known = try parseLines(arena, known_text, true);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, io, ".", arena);

    var steps: usize = 0;
    var unexpected: usize = 0;
    var fixed: usize = 0;
    var seen = std.StringHashMap(void).init(arena);
    for (exts) |ext| {
        for (scenarios.items) |sc| {
            const path = try std.fmt.allocPrint(arena, "{s}/{s}.{s}", .{ tmp_path, sc.name, ext });
            var r = Replayer{ .alloc = alloc, .arena = arena, .io = io, .path = path, .ext = ext, .db = undefined, .cur = undefined };
            r.db = try r.openDb(true);
            r.cur = try PolyCursor.init(&r.db, io);
            defer r.deinit();
            for (sc.steps.items, 0..) |toks, idx| {
                const result = try r.run(toks);
                const id = try std.fmt.allocPrint(arena, "{s} {s} {d}", .{ ext, sc.name, idx });
                const got = try std.fmt.allocPrint(arena, "{s} -> {s}", .{ toks[0], result });
                steps += 1;
                try seen.put(id, {});
                const want = expected.get(id) orelse {
                    std.debug.print("golden ops: {s} missing from expected.txt (re-run record_ops.py)\n", .{id});
                    unexpected += 1;
                    continue;
                };
                const same = std.mem.eql(u8, want, got);
                const allowed = known.contains(id);
                if (!same and !allowed) {
                    std.debug.print("golden ops DIFF {s}: upstream `{s}`, port `{s}`\n", .{ id, want, got });
                    unexpected += 1;
                } else if (same and allowed) {
                    std.debug.print("golden ops FIXED {s} now matches upstream; remove it from known_divergences.txt\n", .{id});
                    fixed += 1;
                }
            }
        }
    }
    var stale: usize = 0;
    var kit = known.keyIterator();
    while (kit.next()) |id| if (!seen.contains(id.*)) {
        std.debug.print("golden ops: allowlisted {s} is not a spec step\n", .{id.*});
        stale += 1;
    };
    try std.testing.expectEqual(expected.count(), steps);
    try std.testing.expectEqual(@as(usize, 0), unexpected);
    try std.testing.expectEqual(@as(usize, 0), fixed);
    try std.testing.expectEqual(@as(usize, 0), stale);
}
