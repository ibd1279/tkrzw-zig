const std = @import("std");
const lib_common = @import("lib_common.zig");
pub const Status = lib_common.Status;
pub const StatusCode = lib_common.Code;

/// Bit-flag options for File.open, matching the C++ OpenOptions bit positions.
///   bit 0: truncate   — truncate file to zero length on open
///   bit 1: no_create  — do not create if missing (return NOT_FOUND_ERROR)
///   bit 2: no_wait    — non-blocking lock attempt; returns SYSTEM_ERROR on contention
///   bit 3: no_lock    — skip OS file locking entirely; caller is responsible for
///                       preventing concurrent access
///   bit 4: sync_hard  — use O_SYNC / O_DSYNC on open
pub const OpenOptions = packed struct(i32) {
    truncate: bool = false,
    no_create: bool = false,
    no_wait: bool = false,
    no_lock: bool = false,
    sync_hard: bool = false,
    _pad: i27 = 0,
};

/// Vtable-based file abstraction. The implementation object is stored in ctx;
/// all operations dispatch through vtable. Callers own *File values created
/// via makeFile and must deinit them when done.
pub const File = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        open: *const fn (ctx: *anyopaque, io: std.Io, path: []const u8, writable: bool, options: OpenOptions) Status,
        close: *const fn (ctx: *anyopaque, io: std.Io) Status,
        read: *const fn (ctx: *anyopaque, io: std.Io, off: i64, buf: []u8) Status,
        write: *const fn (ctx: *anyopaque, io: std.Io, off: i64, data: []const u8) Status,
        append: *const fn (ctx: *anyopaque, io: std.Io, data: []const u8, off: ?*i64) Status,
        truncate: *const fn (ctx: *anyopaque, io: std.Io, size: i64) Status,
        synchronize: *const fn (ctx: *anyopaque, io: std.Io, hard: bool) Status,
        getSize: *const fn (ctx: *anyopaque, out: *i64) Status,
        makeFile: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) std.mem.Allocator.Error!*File,
        deinit: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator) void,
    };

    /// Opens the file at `path`. By default acquires an OS advisory lock
    /// (LOCK_EX for writable opens, LOCK_SH for read-only) via flock(2).
    /// Pass `options.no_lock = true` to skip locking (caller must ensure safety).
    /// Pass `options.no_wait = true` for a non-blocking attempt; returns
    /// SYSTEM_ERROR immediately if the lock is held by another opener.
    pub fn open(self: File, io: std.Io, path: []const u8, writable: bool, options: OpenOptions) Status {
        return self.vtable.open(self.ctx, io, path, writable, options);
    }

    pub fn close(self: File, io: std.Io) Status {
        return self.vtable.close(self.ctx, io);
    }

    pub fn read(self: File, io: std.Io, off: i64, buf: []u8) Status {
        return self.vtable.read(self.ctx, io, off, buf);
    }

    pub fn write(self: File, io: std.Io, off: i64, data: []const u8) Status {
        return self.vtable.write(self.ctx, io, off, data);
    }

    pub fn append(self: File, io: std.Io, data: []const u8, off: ?*i64) Status {
        return self.vtable.append(self.ctx, io, data, off);
    }

    pub fn truncate(self: File, io: std.Io, size: i64) Status {
        return self.vtable.truncate(self.ctx, io, size);
    }

    pub fn synchronize(self: File, io: std.Io, hard: bool) Status {
        return self.vtable.synchronize(self.ctx, io, hard);
    }

    pub fn getSize(self: File, out: *i64) Status {
        return self.vtable.getSize(self.ctx, out);
    }

    pub fn makeFile(self: File, allocator: std.mem.Allocator) std.mem.Allocator.Error!*File {
        return self.vtable.makeFile(self.ctx, allocator);
    }

    pub fn deinit(self: File, allocator: std.mem.Allocator) void {
        self.vtable.deinit(self.ctx, allocator);
    }

    /// Returns the file size, or -1 on any error.
    pub fn getSizeSimple(self: File) i64 {
        var size: i64 = 0;
        const st = self.getSize(&size);
        if (!st.isOk()) return -1;
        return size;
    }
};

// ---------------------------------------------------------------------------
// StdFile — concrete File implementation backed by a POSIX file descriptor
// ---------------------------------------------------------------------------

/// Test hook, null outside tests. Fired by StdFile.vtAppend after it has
/// reserved [position, position + len) and before it writes the data, so a
/// test can run a second append (or a read of the reserved region) at exactly
/// that point instead of relying on thread interleaving.
var append_reserved_hook: ?*const fn (self: *StdFile, position: i64, len: usize) void = null;

pub const StdFile = struct {
    /// `null` means closed.
    file: ?std.Io.File = null,
    /// Heap-allocated copy of the path, freed on close/deinit.
    path: ?[]u8 = null,
    writable: bool = false,
    /// Logical file size tracked after open. Atomic because HashDBM appends from
    /// writers holding different bucket locks concurrently; append reserves its
    /// region atomically, as C++ PositionalParallelFileImpl::Append does with a
    /// compare-and-swap on file_size_.
    logical_size: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    allocator: std.mem.Allocator,

    const vtable = File.VTable{
        .open = vtOpen,
        .close = vtClose,
        .read = vtRead,
        .write = vtWrite,
        .append = vtAppend,
        .truncate = vtTruncate,
        .synchronize = vtSynchronize,
        .getSize = vtGetSize,
        .makeFile = vtMakeFile,
        .deinit = vtDeinit,
    };

    /// Allocates and initializes a new StdFile with the given allocator.
    pub fn create(allocator: std.mem.Allocator) std.mem.Allocator.Error!*StdFile {
        const self = try allocator.create(StdFile);
        self.* = .{ .allocator = allocator };
        return self;
    }

    /// Returns a File interface value pointing to self.
    pub fn asFile(self: *StdFile) File {
        return .{
            .ctx = self,
            .vtable = &vtable,
        };
    }

    // -----------------------------------------------------------------------
    // Vtable implementations
    // -----------------------------------------------------------------------

    /// Maps std.Io.Dir open/create errors to Status codes.
    fn mapOpenErr(err: anyerror, no_wait: bool) Status {
        _ = no_wait;
        return switch (err) {
            error.FileNotFound => Status.init(.NOT_FOUND_ERROR),
            error.WouldBlock => Status.init(.SYSTEM_ERROR),
            error.AccessDenied,
            error.PermissionDenied,
            => Status.init(.SYSTEM_ERROR),
            error.IsDir,
            error.NotDir,
            => Status.init(.INVALID_ARGUMENT_ERROR),
            // All other errors (SystemResources, FileTooBig, NoSpaceLeft,
            // ReadOnlyFileSystem, PathAlreadyExists, FileBusy, etc.)
            else => Status.init(.SYSTEM_ERROR),
        };
    }

    fn vtOpen(ctx: *anyopaque, io: std.Io, path: []const u8, writable: bool, options: OpenOptions) Status {
        const self: *StdFile = @ptrCast(@alignCast(ctx));
        if (self.file != null) return Status.init(.PRECONDITION_ERROR);

        // Dir.*Absolute asserts the path is absolute in debug builds; return
        // INVALID_ARGUMENT_ERROR instead of panicking on relative paths.
        if (!std.fs.path.isAbsolute(path)) return Status.init(.INVALID_ARGUMENT_ERROR);

        const lock_kind: std.Io.File.Lock =
            if (options.no_lock) .none else if (writable) .exclusive else .shared;

        const file: std.Io.File = blk: {
            if (writable) {
                if (options.no_create) {
                    break :blk std.Io.Dir.openFileAbsolute(io, path, .{
                        .mode = .read_write,
                        .allow_directory = false,
                        .lock = lock_kind,
                        .lock_nonblocking = options.no_wait,
                    }) catch |err| return mapOpenErr(err, options.no_wait);
                } else {
                    break :blk std.Io.Dir.createFileAbsolute(io, path, .{
                        .read = true,
                        .truncate = options.truncate,
                        .lock = lock_kind,
                        .lock_nonblocking = options.no_wait,
                    }) catch |err| return mapOpenErr(err, options.no_wait);
                }
            } else {
                break :blk std.Io.Dir.openFileAbsolute(io, path, .{
                    .mode = .read_only,
                    .allow_directory = false,
                    .lock = lock_kind,
                    .lock_nonblocking = options.no_wait,
                }) catch |err| return mapOpenErr(err, options.no_wait);
            }
        };

        const file_size: u64 = file.length(io) catch {
            file.close(io);
            return Status.init(.SYSTEM_ERROR);
        };

        const path_copy = self.allocator.dupe(u8, path) catch {
            file.close(io);
            return Status.init(.SYSTEM_ERROR);
        };

        self.file = file;
        self.path = path_copy;
        self.writable = writable;
        self.logical_size.store(@intCast(file_size), .release);
        return Status.init(.SUCCESS);
    }

    fn vtClose(ctx: *anyopaque, io: std.Io) Status {
        const self: *StdFile = @ptrCast(@alignCast(ctx));
        if (self.file) |f| {
            f.close(io);
            self.file = null;
        }
        if (self.path) |p| {
            self.allocator.free(p);
            self.path = null;
        }
        self.writable = false;
        self.logical_size.store(0, .release);
        return Status.init(.SUCCESS);
    }

    fn vtRead(ctx: *anyopaque, io: std.Io, off: i64, buf: []u8) Status {
        const self: *StdFile = @ptrCast(@alignCast(ctx));
        if (self.file == null) return Status.init(.PRECONDITION_ERROR);
        if (buf.len == 0) return Status.init(.SUCCESS);
        if (off < 0) return Status.init(.INVALID_ARGUMENT_ERROR);

        const n = self.file.?.readPositionalAll(io, buf, @intCast(off)) catch
            return Status.init(.SYSTEM_ERROR);
        if (n < buf.len) {
            // As C++ PositionalParallelFileImpl::ReadImpl, only a read past the
            // logical size is "excessive". A region below it that is not yet on
            // disk was reserved by a concurrent append still writing it; upstream
            // pre-extends the file (AllocateSpace) so such bytes read as zeros.
            const end = std.math.add(i64, off, @intCast(buf.len)) catch
                return Status.initMsg(.INFEASIBLE_ERROR, "excessive size");
            if (end > self.logical_size.load(.acquire))
                return Status.initMsg(.INFEASIBLE_ERROR, "excessive size");
            @memset(buf[n..], 0);
        }
        return Status.init(.SUCCESS);
    }

    fn vtWrite(ctx: *anyopaque, io: std.Io, off: i64, data: []const u8) Status {
        const self: *StdFile = @ptrCast(@alignCast(ctx));
        if (self.file == null) return Status.init(.PRECONDITION_ERROR);
        if (data.len == 0) return Status.init(.SUCCESS);
        if (off < 0) return Status.init(.INVALID_ARGUMENT_ERROR);

        self.file.?.writePositionalAll(io, data, @intCast(off)) catch
            return Status.initMsg(.SYSTEM_ERROR, "short write");
        return Status.init(.SUCCESS);
    }

    fn vtAppend(ctx: *anyopaque, io: std.Io, data: []const u8, off: ?*i64) Status {
        const self: *StdFile = @ptrCast(@alignCast(ctx));
        if (self.file == null) return Status.init(.PRECONDITION_ERROR);
        if (data.len == 0) {
            if (off) |p| p.* = self.logical_size.load(.acquire);
            return Status.init(.SUCCESS);
        }

        // Reserve [position, position + len) atomically before writing, so two
        // concurrent appenders never get the same offset (C++
        // PositionalParallelFileImpl::Append: CAS on file_size_, then write).
        const len: i64 = @intCast(data.len);
        const position = self.logical_size.fetchAdd(len, .acq_rel);
        if (off) |p| p.* = position;
        if (@import("builtin").is_test) {
            if (append_reserved_hook) |hook| hook(self, position, data.len);
        }

        self.file.?.writePositionalAll(io, data, @intCast(position)) catch
            return Status.initMsg(.SYSTEM_ERROR, "short append write");
        return Status.init(.SUCCESS);
    }

    fn vtTruncate(ctx: *anyopaque, io: std.Io, size: i64) Status {
        const self: *StdFile = @ptrCast(@alignCast(ctx));
        if (self.file == null) return Status.init(.PRECONDITION_ERROR);
        if (size < 0) return Status.init(.INVALID_ARGUMENT_ERROR);

        self.file.?.setLength(io, @intCast(size)) catch
            return Status.init(.SYSTEM_ERROR);
        self.logical_size.store(size, .release);
        return Status.init(.SUCCESS);
    }

    fn vtSynchronize(ctx: *anyopaque, io: std.Io, hard: bool) Status {
        _ = hard; // std.Io.File.sync is always fsync; no fdatasync distinction
        const self: *StdFile = @ptrCast(@alignCast(ctx));
        if (self.file == null) return Status.init(.PRECONDITION_ERROR);

        self.file.?.sync(io) catch return Status.init(.SYSTEM_ERROR);
        return Status.init(.SUCCESS);
    }

    fn vtGetSize(ctx: *anyopaque, out: *i64) Status {
        const self: *StdFile = @ptrCast(@alignCast(ctx));
        if (self.file == null) return Status.init(.PRECONDITION_ERROR);
        out.* = self.logical_size.load(.acquire);
        return Status.init(.SUCCESS);
    }

    fn vtMakeFile(ctx: *anyopaque, allocator: std.mem.Allocator) std.mem.Allocator.Error!*File {
        // ctx provides the "model" type; we ignore its state and create a fresh instance.
        _ = ctx;
        const new_std_file = try allocator.create(StdFile);
        errdefer allocator.destroy(new_std_file);
        new_std_file.* = .{ .allocator = allocator };

        const file_ptr = try allocator.create(File);
        file_ptr.* = new_std_file.asFile();
        return file_ptr;
    }

    fn vtDeinit(ctx: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *StdFile = @ptrCast(@alignCast(ctx));
        // Best-effort close on deinit. Cannot call vtClose(std.Io.failing) because
        // std.Io.failing's fileClose slot calls unreachable. Close the fd directly;
        // this also releases any advisory flock held on the file.
        if (self.file) |f| {
            _ = std.c.close(f.handle);
            self.file = null;
        }
        if (self.path) |p| {
            self.allocator.free(p);
            self.path = null;
        }
        allocator.destroy(self);
    }
};

// ---------------------------------------------------------------------------
// Path utilities
// ---------------------------------------------------------------------------

pub fn normalizePath(path: []const u8) []const u8 {
    return path;
}

pub fn renameFile(old_path: []const u8, new_path: []const u8) Status {
    var old_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var new_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (old_path.len >= old_buf.len or new_path.len >= new_buf.len)
        return Status.init(.INVALID_ARGUMENT_ERROR);
    @memcpy(old_buf[0..old_path.len], old_path);
    old_buf[old_path.len] = 0;
    @memcpy(new_buf[0..new_path.len], new_path);
    new_buf[new_path.len] = 0;
    const rc = std.c.rename(old_buf[0..old_path.len :0].ptr, new_buf[0..new_path.len :0].ptr);
    if (rc != 0) return Status.init(.SYSTEM_ERROR);
    return Status.init(.SUCCESS);
}

pub fn removeFile(path: []const u8) Status {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return Status.init(.INVALID_ARGUMENT_ERROR);
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = std.c.unlink(buf[0..path.len :0].ptr);
    return Status.init(.SUCCESS);
}

/// Test-only: number of directories syncParentDirectory has synchronized, so
/// tests can check that a hard-sync path reaches it. Never read outside tests.
pub var test_dir_sync_count: std.atomic.Value(usize) = .init(0);

/// Synchronizes the directory containing `path` to the device, so that a
/// rename onto `path` (or its creation) survives a crash. As C++ tkrzw's
/// hard-sync Rebuild: GetRealPath, PathToDirectoryName, SynchronizeFile
/// (tkrzw_file_util.cc:152-169, 180-211, 632-668). Where directories cannot
/// be synchronized (Windows, where C++ SynchronizeFile skips directories,
/// and WASI) this is a no-op returning SUCCESS. A missing `path` is
/// NOT_FOUND_ERROR; any other failure is SYSTEM_ERROR.
pub fn syncParentDirectory(io: std.Io, path: []const u8) Status {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return Status.init(.SUCCESS);

    var real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const real_len = std.Io.Dir.cwd().realPathFile(io, path, &real_buf) catch |err| return switch (err) {
        error.FileNotFound => Status.initMsg(.NOT_FOUND_ERROR, "realpath failed"),
        else => Status.initMsg(.SYSTEM_ERROR, "realpath failed"),
    };
    const dir_path = std.fs.path.dirname(real_buf[0..real_len]) orelse "/";

    // iterate = true opens the directory O_RDONLY rather than O_PATH (Linux),
    // which fsync rejects.
    const dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| return switch (err) {
        error.FileNotFound => Status.initMsg(.NOT_FOUND_ERROR, "open directory failed"),
        else => Status.initMsg(.SYSTEM_ERROR, "open directory failed"),
    };
    defer dir.close(io);

    if (builtin.is_test) _ = test_dir_sync_count.fetchAdd(1, .monotonic);
    while (true) {
        switch (std.posix.errno(std.c.fsync(dir.handle))) {
            .SUCCESS => return Status.init(.SUCCESS),
            .INTR => continue,
            // The file system cannot synchronize a directory.
            .INVAL => return Status.init(.SUCCESS),
            else => return Status.initMsg(.SYSTEM_ERROR, "fsync directory failed"),
        }
    }
}

pub fn deleteFileAbsolute(path: []const u8) void {
    _ = removeFile(path);
}

/// Copies a file from src_path to dest_path using POSIX I/O.
/// Both paths must be absolute (or valid relative paths).
pub fn copyFileAbsolute(src_path: []const u8, dest_path: []const u8) !void {
    // Open source.
    var src_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var dst_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (src_path.len >= src_buf.len or dest_path.len >= dst_buf.len) return error.NameTooLong;
    @memcpy(src_buf[0..src_path.len], src_path);
    src_buf[src_path.len] = 0;
    @memcpy(dst_buf[0..dest_path.len], dest_path);
    dst_buf[dest_path.len] = 0;

    const src_fd = try std.posix.openatZ(std.posix.AT.FDCWD, src_buf[0..src_path.len :0], .{ .ACCMODE = .RDONLY }, 0);
    defer _ = std.c.close(src_fd);

    const dst_fd = try std.posix.openatZ(std.posix.AT.FDCWD, dst_buf[0..dest_path.len :0], .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o644);
    defer _ = std.c.close(dst_fd);

    var copy_buf: [65536]u8 = undefined;
    var offset: i64 = 0;
    while (true) {
        const nr = std.c.pread(src_fd, &copy_buf, copy_buf.len, offset);
        if (nr < 0) return error.InputOutput;
        const n: usize = @intCast(nr);
        if (n == 0) break;
        var written: usize = 0;
        while (written < n) {
            const nw = std.c.pwrite(dst_fd, copy_buf[written..n].ptr, n - written, offset + @as(i64, @intCast(written)));
            if (nw <= 0) return error.InputOutput;
            written += @intCast(nw);
        }
        offset += @intCast(n);
    }
}

// ---------------------------------------------------------------------------
// NullFile: noop File implementation for in-memory-only use (e.g., MemIndex)
// ---------------------------------------------------------------------------

fn nullFileOpen(ctx: *anyopaque, io: std.Io, path: []const u8, writable: bool, options: OpenOptions) Status {
    _ = ctx;
    _ = io;
    _ = path;
    _ = writable;
    _ = options;
    return Status.init(.NOT_IMPLEMENTED_ERROR);
}

fn nullFileClose(ctx: *anyopaque, io: std.Io) Status {
    _ = ctx;
    _ = io;
    return Status.init(.NOT_IMPLEMENTED_ERROR);
}

fn nullFileRead(ctx: *anyopaque, io: std.Io, off: i64, buf: []u8) Status {
    _ = ctx;
    _ = io;
    _ = off;
    _ = buf;
    return Status.init(.NOT_IMPLEMENTED_ERROR);
}

fn nullFileWrite(ctx: *anyopaque, io: std.Io, off: i64, data: []const u8) Status {
    _ = ctx;
    _ = io;
    _ = off;
    _ = data;
    return Status.init(.NOT_IMPLEMENTED_ERROR);
}

fn nullFileAppend(ctx: *anyopaque, io: std.Io, data: []const u8, off: ?*i64) Status {
    _ = ctx;
    _ = io;
    _ = data;
    _ = off;
    return Status.init(.NOT_IMPLEMENTED_ERROR);
}

fn nullFileTruncate(ctx: *anyopaque, io: std.Io, size: i64) Status {
    _ = ctx;
    _ = io;
    _ = size;
    return Status.init(.NOT_IMPLEMENTED_ERROR);
}

fn nullFileSynchronize(ctx: *anyopaque, io: std.Io, hard: bool) Status {
    _ = ctx;
    _ = io;
    _ = hard;
    return Status.init(.NOT_IMPLEMENTED_ERROR);
}

fn nullFileGetSize(ctx: *anyopaque, out: *i64) Status {
    _ = ctx;
    _ = out;
    return Status.init(.NOT_IMPLEMENTED_ERROR);
}

fn nullFileMakeFile(ctx: *anyopaque, allocator: std.mem.Allocator) std.mem.Allocator.Error!*File {
    _ = ctx;
    // Return a copy of NullFile itself
    const file_ptr = try allocator.create(File);
    file_ptr.* = NullFile;
    return file_ptr;
}

fn nullFileDeinit(ctx: *anyopaque, allocator: std.mem.Allocator) void {
    _ = ctx;
    _ = allocator;
    // noop; NullFile uses a static ctx
}

var null_file_vtable: File.VTable = .{
    .open = nullFileOpen,
    .close = nullFileClose,
    .read = nullFileRead,
    .write = nullFileWrite,
    .append = nullFileAppend,
    .truncate = nullFileTruncate,
    .synchronize = nullFileSynchronize,
    .getSize = nullFileGetSize,
    .makeFile = nullFileMakeFile,
    .deinit = nullFileDeinit,
};

var null_file_ctx: u8 = 0; // dummy non-null context

pub const NullFile: File = .{
    .ctx = @ptrCast(&null_file_ctx),
    .vtable = &null_file_vtable,
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "OpenOptions default value is 0 as i32" {
    const opts = OpenOptions{};
    try std.testing.expectEqual(@as(i32, 0), @as(i32, @bitCast(opts)));
}

test "StdFile open/write/read/close round-trip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..path_len];

    const file_name = try std.fmt.allocPrint(std.testing.allocator, "{s}/roundtrip.bin", .{tmp_path});
    defer std.testing.allocator.free(file_name);

    const sf = try StdFile.create(std.testing.allocator);
    var f = sf.asFile();
    defer f.deinit(std.testing.allocator);

    // Open for writing (create).
    var st = f.open(std.testing.io, file_name, true, .{});
    try std.testing.expect(st.isOk());

    // Write some bytes at offset 0.
    const data = "hello, world";
    st = f.write(std.testing.io, 0, data);
    try std.testing.expect(st.isOk());

    // Close.
    st = f.close(std.testing.io);
    try std.testing.expect(st.isOk());

    // Re-open read-only.
    st = f.open(std.testing.io, file_name, false, .{});
    try std.testing.expect(st.isOk());

    // Read back.
    var buf: [12]u8 = undefined;
    st = f.read(std.testing.io, 0, &buf);
    try std.testing.expect(st.isOk());
    try std.testing.expectEqualStrings(data, &buf);

    st = f.close(std.testing.io);
    try std.testing.expect(st.isOk());
}

test "StdFile append increases logical size correctly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..path_len];

    const file_name = try std.fmt.allocPrint(std.testing.allocator, "{s}/append_test.bin", .{tmp_path});
    defer std.testing.allocator.free(file_name);

    const sf = try StdFile.create(std.testing.allocator);
    var f = sf.asFile();
    defer f.deinit(std.testing.allocator);

    var st = f.open(std.testing.io, file_name, true, .{});
    try std.testing.expect(st.isOk());

    var off1: i64 = -1;
    st = f.append(std.testing.io, "abc", &off1);
    try std.testing.expect(st.isOk());
    try std.testing.expectEqual(@as(i64, 0), off1);

    var off2: i64 = -1;
    st = f.append(std.testing.io, "de", &off2);
    try std.testing.expect(st.isOk());
    try std.testing.expectEqual(@as(i64, 3), off2);

    var size: i64 = 0;
    st = f.getSize(&size);
    try std.testing.expect(st.isOk());
    try std.testing.expectEqual(@as(i64, 5), size);

    _ = f.close(std.testing.io);
}

test "renameFile and removeFile" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf);
    const tmp_path = path_buf[0..path_len];

    const src = try std.fmt.allocPrint(std.testing.allocator, "{s}/src.bin", .{tmp_path});
    defer std.testing.allocator.free(src);
    const dst = try std.fmt.allocPrint(std.testing.allocator, "{s}/dst.bin", .{tmp_path});
    defer std.testing.allocator.free(dst);

    // Create source file.
    {
        var src_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        if (src.len < src_buf.len) {
            @memcpy(src_buf[0..src.len], src);
            src_buf[src.len] = 0;
            const fd = try std.posix.openatZ(std.posix.AT.FDCWD, src_buf[0..src.len :0], .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644);
            _ = std.c.close(fd);
        }
    }

    var st = renameFile(src, dst);
    try std.testing.expect(st.isOk());

    // src should be gone; dst should exist.
    {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        @memcpy(buf[0..src.len], src);
        buf[src.len] = 0;
        try std.testing.expectEqual(@as(c_int, -1), std.c.access(buf[0..src.len :0].ptr, std.c.F_OK));
    }
    {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        @memcpy(buf[0..dst.len], dst);
        buf[dst.len] = 0;
        try std.testing.expectEqual(@as(c_int, 0), std.c.access(buf[0..dst.len :0].ptr, std.c.F_OK));
    }

    st = removeFile(dst);
    try std.testing.expect(st.isOk());

    {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        @memcpy(buf[0..dst.len], dst);
        buf[dst.len] = 0;
        try std.testing.expectEqual(@as(c_int, -1), std.c.access(buf[0..dst.len :0].ptr, std.c.F_OK));
    }
}

/// Test helper: a file path in a fresh temporary directory, created empty.
const LockFixture = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn init() !LockFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(dir);
        const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/lock.bin", .{dir});
        errdefer std.testing.allocator.free(path);
        const sf = try StdFile.create(std.testing.allocator);
        var f = sf.asFile();
        defer f.deinit(std.testing.allocator);
        try std.testing.expect(f.open(std.testing.io, path, true, .{ .no_lock = true }).isOk());
        try std.testing.expect(f.close(std.testing.io).isOk());
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *LockFixture) void {
        std.testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    /// Opens a first handle with `first`, then tries a second handle with
    /// `second` plus no_wait, so a lock conflict fails at once instead of
    /// blocking the test. Returns the second open's status.
    fn second(self: *LockFixture, first_writable: bool, first: OpenOptions, second_writable: bool, second_opts: OpenOptions) !Status {
        const sf1 = try StdFile.create(std.testing.allocator);
        var f1 = sf1.asFile();
        defer f1.deinit(std.testing.allocator);
        const sf2 = try StdFile.create(std.testing.allocator);
        var f2 = sf2.asFile();
        defer f2.deinit(std.testing.allocator);
        try std.testing.expect(f1.open(std.testing.io, self.path, first_writable, first).isOk());
        defer _ = f1.close(std.testing.io);
        var opts = second_opts;
        opts.no_wait = true;
        const st = f2.open(std.testing.io, self.path, second_writable, opts);
        if (st.isOk()) _ = f2.close(std.testing.io);
        return st;
    }
};

test "StdFile no_lock skips flock" {
    var fx = try LockFixture.init();
    defer fx.deinit();
    // A no_lock writer holds no lock, so an exclusive writer gets in.
    try std.testing.expect((try fx.second(true, .{ .no_lock = true }, true, .{})).isOk());
    // A no_lock writer is not stopped by another writer's exclusive lock.
    try std.testing.expect((try fx.second(true, .{}, true, .{ .no_lock = true })).isOk());
}

test "StdFile no_wait fails at once on contention" {
    var fx = try LockFixture.init();
    defer fx.deinit();
    // Upstream reports SYSTEM_ERROR on non-blocking lock contention (#22).
    try std.testing.expectEqual(lib_common.Code.SYSTEM_ERROR, (try fx.second(true, .{}, true, .{})).code);
}

test "StdFile shared locks coexist" {
    var fx = try LockFixture.init();
    defer fx.deinit();
    // Two read-only handles both take LOCK_SH.
    try std.testing.expect((try fx.second(false, .{}, false, .{})).isOk());
}

test "StdFile writer and reader locks exclude each other" {
    var fx = try LockFixture.init();
    defer fx.deinit();
    // Upstream differs on the status code and on same-process handles; see #22.
    try std.testing.expect(!(try fx.second(true, .{}, false, .{})).isOk());
    try std.testing.expect(!(try fx.second(false, .{}, true, .{})).isOk());
}

test "StdFile no_create on missing file returns NOT_FOUND_ERROR" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);
    const missing = try std.fmt.allocPrint(std.testing.allocator, "{s}/does_not_exist.bin", .{tmp_path});
    defer std.testing.allocator.free(missing);

    const sf = try StdFile.create(std.testing.allocator);
    var f = sf.asFile();
    defer f.deinit(std.testing.allocator);
    const st = f.open(std.testing.io, missing, true, .{ .no_create = true });
    try std.testing.expectEqual(lib_common.Code.NOT_FOUND_ERROR, st.code);
}

test "StdFile no_create on existing file succeeds" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);
    const file_name = try std.fmt.allocPrint(std.testing.allocator, "{s}/existing.bin", .{tmp_path});
    defer std.testing.allocator.free(file_name);

    // Create the file first.
    {
        const sf2 = try StdFile.create(std.testing.allocator);
        var f2 = sf2.asFile();
        defer f2.deinit(std.testing.allocator);
        try std.testing.expect(f2.open(std.testing.io, file_name, true, .{}).isOk());
        try std.testing.expect(f2.close(std.testing.io).isOk());
    }

    const sf = try StdFile.create(std.testing.allocator);
    var f = sf.asFile();
    defer f.deinit(std.testing.allocator);
    const st = f.open(std.testing.io, file_name, true, .{ .no_create = true });
    try std.testing.expect(st.isOk());
    _ = f.close(std.testing.io);
}

test "StdFile read-only open of missing file returns NOT_FOUND_ERROR" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);
    const missing = try std.fmt.allocPrint(std.testing.allocator, "{s}/also_missing.bin", .{tmp_path});
    defer std.testing.allocator.free(missing);

    const sf = try StdFile.create(std.testing.allocator);
    var f = sf.asFile();
    defer f.deinit(std.testing.allocator);
    const st = f.open(std.testing.io, missing, false, .{});
    try std.testing.expectEqual(lib_common.Code.NOT_FOUND_ERROR, st.code);
}

test "StdFile read beyond EOF fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try std.Io.Dir.realPathFileAlloc(tmp.dir, std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);
    const file_name = try std.fmt.allocPrint(std.testing.allocator, "{s}/short.bin", .{tmp_path});
    defer std.testing.allocator.free(file_name);

    {
        const sf = try StdFile.create(std.testing.allocator);
        var f = sf.asFile();
        defer f.deinit(std.testing.allocator);
        try std.testing.expect(f.open(std.testing.io, file_name, true, .{}).isOk());
        try std.testing.expect(f.write(std.testing.io, 0, "hi").isOk());
        try std.testing.expect(f.close(std.testing.io).isOk());
    }

    const sf2 = try StdFile.create(std.testing.allocator);
    var f2 = sf2.asFile();
    defer f2.deinit(std.testing.allocator);
    try std.testing.expect(f2.open(std.testing.io, file_name, false, .{}).isOk());
    defer _ = f2.close(std.testing.io);
    var buf: [8]u8 = undefined;
    // Upstream File::Read returns INFEASIBLE_ERROR "excessive size" past EOF (#22).
    try std.testing.expectEqual(lib_common.Code.INFEASIBLE_ERROR, f2.read(std.testing.io, 0, &buf).code);
    var two: [2]u8 = undefined;
    try std.testing.expect(f2.read(std.testing.io, 0, &two).isOk());
    try std.testing.expectEqualStrings("hi", &two);
}

test "StdFile append: a nested append between reserve and write gets a disjoint offset; the reserved region reads as zeros" {
    // Deterministic form of the concurrent-append race: the hook runs a second
    // append (and a read of the first append's region) after the first append
    // has reserved its offset and before it has written, the exact point where
    // two unsynchronised appenders used to collide.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try std.Io.Dir.realPathFile(tmp.dir, std.testing.io, ".", &path_buf);
    const file_name = try std.fmt.allocPrint(std.testing.allocator, "{s}/append_hook.bin", .{path_buf[0..path_len]});
    defer std.testing.allocator.free(file_name);

    const sf = try StdFile.create(std.testing.allocator);
    var f = sf.asFile();
    defer f.deinit(std.testing.allocator);
    try std.testing.expect(f.open(std.testing.io, file_name, true, .{}).isOk());
    try std.testing.expect(f.append(std.testing.io, "head", null).isOk());

    const Hook = struct {
        var fired: usize = 0;
        var outer_position: i64 = -1;
        var inner_off: i64 = -1;
        var inner_code: StatusCode = .UNKNOWN_ERROR;
        var reserved_code: StatusCode = .UNKNOWN_ERROR;
        var reserved: [8]u8 = @splat(0xff);

        fn run(self: *StdFile, position: i64, len: usize) void {
            fired += 1;
            if (fired != 1) return; // the nested append below fires it again
            outer_position = position;
            const file = self.asFile();
            // Reserved but not yet written: below the logical size, so zeros
            // rather than "excessive size".
            reserved_code = file.read(std.testing.io, position, reserved[0..len]).code;
            inner_code = file.append(std.testing.io, "BBBBBBBB", &inner_off).code;
        }
    };
    append_reserved_hook = Hook.run;
    defer append_reserved_hook = null;

    var outer_off: i64 = -1;
    try std.testing.expect(f.append(std.testing.io, "AAAAAAAA", &outer_off).isOk());

    try std.testing.expectEqual(@as(usize, 2), Hook.fired);
    try std.testing.expectEqual(@as(i64, 4), Hook.outer_position);
    try std.testing.expectEqual(StatusCode.SUCCESS, Hook.inner_code);
    try std.testing.expectEqual(@as(i64, 4), outer_off);
    try std.testing.expect(Hook.inner_off != outer_off);
    try std.testing.expectEqual(@as(i64, 12), Hook.inner_off);
    try std.testing.expectEqual(StatusCode.SUCCESS, Hook.reserved_code);
    try std.testing.expectEqualSlices(u8, &(@as([8]u8, @splat(0))), &Hook.reserved);
    try std.testing.expectEqual(@as(i64, 20), f.getSizeSimple());

    var got: [8]u8 = undefined;
    try std.testing.expect(f.read(std.testing.io, outer_off, &got).isOk());
    try std.testing.expectEqualStrings("AAAAAAAA", &got);
    try std.testing.expect(f.read(std.testing.io, Hook.inner_off, &got).isOk());
    try std.testing.expectEqualStrings("BBBBBBBB", &got);
    var all: [20]u8 = undefined;
    try std.testing.expect(f.read(std.testing.io, 0, &all).isOk());
    try std.testing.expectEqualStrings("headAAAAAAAABBBBBBBB", &all);
    // Past the logical size a short read is "excessive", as in upstream ReadImpl.
    var past: [1]u8 = undefined;
    try std.testing.expectEqual(StatusCode.INFEASIBLE_ERROR, f.read(std.testing.io, 20, &past).code);
    try std.testing.expect(f.close(std.testing.io).isOk());
}

test "syncParentDirectory: syncs the directory of an existing path, NOT_FOUND for a missing one" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try std.Io.Dir.realPathFile(tmp.dir, io, ".", &dir_buf)];
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file_path = try std.fmt.bufPrint(&path_buf, "{s}/present.dat", .{dir_path});
    const f = try tmp.dir.createFile(io, "present.dat", .{});
    f.close(io);

    const before = test_dir_sync_count.load(.monotonic);
    try std.testing.expectEqual(StatusCode.SUCCESS, syncParentDirectory(io, file_path).code);
    // A directory itself: its parent is synchronized.
    try std.testing.expectEqual(StatusCode.SUCCESS, syncParentDirectory(io, dir_path).code);
    try std.testing.expectEqual(before + 2, test_dir_sync_count.load(.monotonic));

    var missing_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const missing = try std.fmt.bufPrint(&missing_buf, "{s}/no-such-dir/no-such-file", .{dir_path});
    try std.testing.expectEqual(StatusCode.NOT_FOUND_ERROR, syncParentDirectory(io, missing).code);
}
