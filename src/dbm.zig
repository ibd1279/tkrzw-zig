const std = @import("std");
const lib_common = @import("lib_common.zig");
const str_util = @import("str_util.zig");
pub const Status = lib_common.Status;

pub const RecordAction = union(enum) {
    noop,
    remove,
    set: []const u8,
};

pub const UpdateLogger = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        writeSet: *const fn (ctx: *anyopaque, key: []const u8, value: []const u8) Status,
        writeRemove: *const fn (ctx: *anyopaque, key: []const u8) Status,
        writeClear: *const fn (ctx: *anyopaque) Status,
        synchronize: ?*const fn (ctx: *anyopaque, hard: bool) Status = null,
    };

    pub fn writeSet(self: UpdateLogger, key: []const u8, value: []const u8) Status {
        return self.vtable.writeSet(self.ctx, key, value);
    }

    pub fn writeRemove(self: UpdateLogger, key: []const u8) Status {
        return self.vtable.writeRemove(self.ctx, key);
    }

    pub fn writeClear(self: UpdateLogger) Status {
        return self.vtable.writeClear(self.ctx);
    }

    pub fn synchronize(self: UpdateLogger, hard: bool) Status {
        if (self.vtable.synchronize) |f| return f(self.ctx, hard);
        return Status.init(.SUCCESS);
    }
};

pub const CompareExpected = union(enum) {
    absent,
    any,
    exact: []const u8,
};

pub const CompareDesired = union(enum) {
    remove,
    noop,
    set: []const u8,
};

/// Named type for a single entry in a compareExchangeMulti expected slice.
/// Defining this here ensures all backends use the same Zig type identity.
pub const CompareExpectedEntry = struct {
    key: []const u8,
    value: CompareExpected,
};

/// Named type for a single entry in a compareExchangeMulti desired slice.
/// Defining this here ensures all backends use the same Zig type identity.
pub const CompareDesiredEntry = struct {
    key: []const u8,
    value: CompareDesired,
};

/// Errors a Zig-style `Iterator.next` / `iterate` / `iterateFrom` can return
/// for a failed cursor step (in addition to OutOfMemory).
pub const IteratorError = error{ Infeasible, PreconditionError, BrokenData, SystemError };

/// Shared status mapping for the Zig-style iterators of every backend:
/// SUCCESS -> true (positioned), NOT_FOUND_ERROR -> false (end of iteration),
/// anything else -> an error, so a lock timeout (INFEASIBLE_ERROR) or a read
/// failure is never mistaken for the end of the data.
pub fn iteratorStep(st: Status) IteratorError!bool {
    return switch (st.code) {
        .SUCCESS => true,
        .NOT_FOUND_ERROR => false,
        .INFEASIBLE_ERROR => error.Infeasible,
        .PRECONDITION_ERROR => error.PreconditionError,
        .BROKEN_DATA_ERROR => error.BrokenData,
        else => error.SystemError,
    };
}

// ---------------------------------------------------------------------------
// Shared built-in record processors
// ---------------------------------------------------------------------------

/// Retrieves a value into `value` (optional: null = existence check only).
/// Sets `status` to SUCCESS on hit, NOT_FOUND_ERROR on miss, or SYSTEM_ERROR on OOM.
pub const ProcessorGet = struct {
    status: *Status,
    value: ?*std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub fn processFull(self: *ProcessorGet, key: []const u8, value: []const u8) RecordAction {
        _ = key;
        if (self.value) |v| {
            v.clearRetainingCapacity();
            v.appendSlice(self.allocator, value) catch {
                self.status.* = Status.init(.SYSTEM_ERROR);
                return .noop;
            };
        }
        self.status.* = Status.init(.SUCCESS);
        return .noop;
    }

    pub fn processEmpty(self: *ProcessorGet, key: []const u8) RecordAction {
        _ = key;
        self.status.* = Status.init(.NOT_FOUND_ERROR);
        return .noop;
    }
};

/// Sets a value, optionally capturing the previous value and/or refusing overwrites.
pub const ProcessorSet = struct {
    status: *Status,
    value: []const u8,
    overwrite: bool,
    old_value: ?*std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub fn processFull(self: *ProcessorSet, key: []const u8, value: []const u8) RecordAction {
        _ = key;
        if (self.old_value) |ov| {
            ov.clearRetainingCapacity();
            ov.appendSlice(self.allocator, value) catch {
                self.status.* = Status.init(.SYSTEM_ERROR);
                return .noop;
            };
        }
        if (self.overwrite) {
            return RecordAction{ .set = self.value };
        }
        self.status.* = Status.init(.DUPLICATION_ERROR);
        return .noop;
    }

    pub fn processEmpty(self: *ProcessorSet, key: []const u8) RecordAction {
        _ = key;
        return RecordAction{ .set = self.value };
    }
};

/// Removes an existing record; sets NOT_FOUND_ERROR on miss.
pub const ProcessorRemove = struct {
    status: *Status,

    pub fn processFull(self: *ProcessorRemove, key: []const u8, value: []const u8) RecordAction {
        _ = key;
        _ = value;
        self.status.* = Status.init(.SUCCESS);
        return .remove;
    }

    pub fn processEmpty(self: *ProcessorRemove, key: []const u8) RecordAction {
        _ = key;
        self.status.* = Status.init(.NOT_FOUND_ERROR);
        return .noop;
    }
};

/// Appends `value` to an existing value separated by `delim` (or sets `value` on miss).
/// Callers must call `deinit()` after the process call completes to release any combined buffer.
pub const ProcessorAppend = struct {
    status: *Status,
    value: []const u8,
    delim: []const u8,
    allocator: std.mem.Allocator,
    combined: ?[]u8 = null,

    pub fn deinit(self: *ProcessorAppend) void {
        if (self.combined) |buf| {
            self.allocator.free(buf);
            self.combined = null;
        }
    }

    pub fn processFull(self: *ProcessorAppend, key: []const u8, existing: []const u8) RecordAction {
        _ = key;
        if (self.combined) |old| {
            self.allocator.free(old);
            self.combined = null;
        }
        const total = existing.len + self.delim.len + self.value.len;
        const new_buf = self.allocator.alloc(u8, total) catch {
            self.status.* = Status.init(.SYSTEM_ERROR);
            return .noop;
        };
        @memcpy(new_buf[0..existing.len], existing);
        @memcpy(new_buf[existing.len .. existing.len + self.delim.len], self.delim);
        @memcpy(new_buf[existing.len + self.delim.len ..], self.value);
        self.combined = new_buf;
        return RecordAction{ .set = new_buf };
    }

    pub fn processEmpty(self: *ProcessorAppend, key: []const u8) RecordAction {
        _ = key;
        return RecordAction{ .set = self.value };
    }
};

/// Atomic compare-and-exchange on a single record's value.
pub const ProcessorCompareExchange = struct {
    status: *Status,
    expected: CompareExpected,
    desired: CompareDesired,
    actual_out: ?*std.ArrayList(u8) = null,
    found_out: ?*bool = null,
    allocator: std.mem.Allocator,

    pub fn processFull(self: *ProcessorCompareExchange, key: []const u8, value: []const u8) RecordAction {
        _ = key;
        if (self.found_out) |f| f.* = true;
        if (self.actual_out) |ao| {
            ao.clearRetainingCapacity();
            ao.appendSlice(self.allocator, value) catch {
                self.status.* = Status.init(.SYSTEM_ERROR);
                return .noop;
            };
        }
        const expected_match = switch (self.expected) {
            .absent => false,
            .any => true,
            .exact => |exp| std.mem.eql(u8, value, exp),
        };
        if (!expected_match) {
            self.status.* = Status.init(.INFEASIBLE_ERROR);
            return .noop;
        }
        return switch (self.desired) {
            .remove => .remove,
            .noop => .noop,
            .set => |s| RecordAction{ .set = s },
        };
    }

    pub fn processEmpty(self: *ProcessorCompareExchange, key: []const u8) RecordAction {
        _ = key;
        if (self.found_out) |f| f.* = false;
        if (self.actual_out) |ao| {
            ao.clearRetainingCapacity();
        }
        const expected_match = switch (self.expected) {
            .absent => true,
            .any => false,
            .exact => false,
        };
        if (!expected_match) {
            self.status.* = Status.init(.INFEASIBLE_ERROR);
            return .noop;
        }
        return switch (self.desired) {
            .remove => .noop,
            .noop => .noop,
            .set => |s| RecordAction{ .set = s },
        };
    }
};

/// Atomically adds `delta` to a big-endian 8-byte signed integer record.
/// When `delta == lib_common.INT64MIN`, reads the current value (or `initial` on miss)
/// without mutating the record.
///
/// The encoded slice returned in `RecordAction.set` points into `self.result_buf`
/// so it remains valid after `processFull`/`processEmpty` returns.
pub const ProcessorIncrement = struct {
    status: *Status,
    delta: i64,
    current_out: ?*i64,
    initial: i64,
    result_buf: [8]u8 = @splat(0),
    result_slice: []const u8 = &[_]u8{},

    pub fn processFull(self: *ProcessorIncrement, key: []const u8, value: []const u8) RecordAction {
        _ = key;
        const current = @as(i64, @bitCast(str_util.strToIntBigEndian(value)));
        if (self.delta == lib_common.INT64MIN) {
            if (self.current_out) |c| c.* = current;
            return .noop;
        }
        const new_val = current +% self.delta;
        const enc = str_util.intToStrBigEndian(@as(u64, @bitCast(new_val)), 8, &self.result_buf);
        self.result_slice = enc;
        if (self.current_out) |c| c.* = new_val;
        return RecordAction{ .set = self.result_slice };
    }

    pub fn processEmpty(self: *ProcessorIncrement, key: []const u8) RecordAction {
        _ = key;
        if (self.delta == lib_common.INT64MIN) {
            if (self.current_out) |c| c.* = self.initial;
            return .noop;
        }
        const new_val = self.initial +% self.delta;
        const enc = str_util.intToStrBigEndian(@as(u64, @bitCast(new_val)), 8, &self.result_buf);
        self.result_slice = enc;
        if (self.current_out) |c| c.* = new_val;
        return RecordAction{ .set = self.result_slice };
    }
};

/// Captures the first record's key/value and removes it (aborts with SYSTEM_ERROR on OOM).
pub const ProcessorPopFirst = struct {
    status: *Status,
    key_out: ?*std.ArrayList(u8),
    value_out: ?*std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub fn processFull(self: *ProcessorPopFirst, key: []const u8, value: []const u8) RecordAction {
        if (self.key_out) |ko| {
            ko.clearRetainingCapacity();
            ko.appendSlice(self.allocator, key) catch {
                self.status.* = Status.init(.SYSTEM_ERROR);
                return .noop;
            };
        }
        if (self.value_out) |vo| {
            vo.clearRetainingCapacity();
            vo.appendSlice(self.allocator, value) catch {
                self.status.* = Status.init(.SYSTEM_ERROR);
                return .noop;
            };
        }
        return .remove;
    }

    pub fn processEmpty(self: *ProcessorPopFirst, key: []const u8) RecordAction {
        _ = self;
        _ = key;
        return .noop;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectIncrementValueInProcessor(proc: *const ProcessorIncrement, value: []const u8) !void {
    const lo = @intFromPtr(proc);
    const hi = lo + @sizeOf(ProcessorIncrement);
    const p = @intFromPtr(value.ptr);
    try std.testing.expect(p >= lo and p + value.len <= hi);
}

test "dbm.ProcessorIncrement: set value outlives call and INT64MIN is read-only" {
    var status = Status.init(.SUCCESS);
    var current: i64 = undefined;
    var proc = ProcessorIncrement{
        .status = &status,
        .delta = 3,
        .current_out = &current,
        .initial = 10,
    };

    const fresh = proc.processEmpty("counter");
    try expectIncrementValueInProcessor(&proc, fresh.set);
    try std.testing.expectEqual(@as(i64, 13), current);
    try std.testing.expectEqual(@as(i64, 13), @as(i64, @bitCast(str_util.strToIntBigEndian(fresh.set))));

    var buf: [8]u8 = undefined;
    const ten = str_util.intToStrBigEndian(10, 8, &buf);
    const full = proc.processFull("counter", ten);
    try expectIncrementValueInProcessor(&proc, full.set);
    try std.testing.expectEqual(@as(i64, 13), current);
    try std.testing.expectEqual(@as(i64, 13), @as(i64, @bitCast(str_util.strToIntBigEndian(full.set))));

    // Read-only probe via INT64MIN returns .noop and reports existing/initial value.
    proc.delta = lib_common.INT64MIN;
    try std.testing.expectEqual(RecordAction.noop, proc.processFull("counter", ten));
    try std.testing.expectEqual(@as(i64, 10), current);
    try std.testing.expectEqual(RecordAction.noop, proc.processEmpty("counter"));
    try std.testing.expectEqual(@as(i64, 10), current);
}

test "dbm.ProcessorCompareExchange: clears actual_out on miss and checks expected" {
    const alloc = std.testing.allocator;
    var actual: std.ArrayList(u8) = .empty;
    defer actual.deinit(alloc);
    try actual.appendSlice(alloc, "stale");

    var status = Status.init(.SUCCESS);
    var found = true;
    var proc = ProcessorCompareExchange{
        .status = &status,
        .expected = .any,
        .desired = .{ .set = "new" },
        .actual_out = &actual,
        .found_out = &found,
        .allocator = alloc,
    };
    try std.testing.expectEqual(RecordAction.noop, proc.processEmpty("k"));
    try std.testing.expect(!found);
    try std.testing.expectEqualStrings("", actual.items);
    try std.testing.expectEqual(lib_common.Code.INFEASIBLE_ERROR, status.code);
}

test "dbm.ProcessorAppend: joins with delimiter and frees combined buffer" {
    const alloc = std.testing.allocator;
    var status = Status.init(.SUCCESS);
    var proc = ProcessorAppend{
        .status = &status,
        .value = "b",
        .delim = ",",
        .allocator = alloc,
    };
    defer proc.deinit();

    const empty_act = proc.processEmpty("k");
    try std.testing.expectEqualStrings("b", empty_act.set);

    const full_act = proc.processFull("k", "a");
    try std.testing.expectEqualStrings("a,b", full_act.set);
    try std.testing.expect(status.isOk());
}
