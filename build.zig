const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("tkrzw_zig", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run library tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("tkrzw_zig", mod);

    const exe = b.addExecutable(.{
        .name = "tkrzw-box",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    // C API library: shared module used by both static and dynamic artifacts.
    const c_api_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_api_mod.addImport("tkrzw_zig", mod);

    const c_static = b.addLibrary(.{
        .linkage = .static,
        .name = "tkrzw",
        .root_module = c_api_mod,
    });
    b.installArtifact(c_static);

    const c_shared = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "tkrzw",
        .root_module = c_api_mod,
    });
    b.installArtifact(c_shared);

    b.getInstallStep().dependOn(&b.addInstallHeaderFile(b.path("include/tkrzw.h"), "tkrzw.h").step);

    // C API tests: exercise the exported tkrzw_* surface from Zig.
    const c_api_test_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_api_test_mod.addImport("tkrzw_zig", mod);
    const c_api_tests = b.addTest(.{ .root_module = c_api_test_mod });
    test_step.dependOn(&b.addRunArtifact(c_api_tests).step);

    // Golden-dataset compatibility tests: read files created by the official
    // tkrzw library (tests/golden/, see generate_golden.py).
    const golden_test_mod = b.createModule(.{
        .root_source_file = b.path("src/golden_compat_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    golden_test_mod.addImport("tkrzw_zig", mod);
    const golden_tests = b.addTest(.{ .root_module = golden_test_mod });
    test_step.dependOn(&b.addRunArtifact(golden_tests).step);

    // Behavioural golden: replay tests/golden/ops/spec.txt against the port and
    // compare with the upstream-recorded expected.txt (see record_ops.py).
    const golden_ops_test_mod = b.createModule(.{
        .root_source_file = b.path("src/golden_ops_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    golden_ops_test_mod.addImport("tkrzw_zig", mod);
    const golden_ops_tests = b.addTest(.{ .root_module = golden_ops_test_mod });
    const golden_ops_run = b.addRunArtifact(golden_ops_tests);
    // The test reads these at run time; declare them so editing the recorded
    // expectations or the allowlist re-runs the test instead of reusing a
    // cached pass.
    golden_ops_run.addFileInput(b.path("tests/golden/ops/spec.txt"));
    golden_ops_run.addFileInput(b.path("tests/golden/ops/expected.txt"));
    golden_ops_run.addFileInput(b.path("tests/golden/ops/known_divergences.txt"));
    test_step.dependOn(&golden_ops_run.step);

    // Exact KNN vector search test harness (oracle + 6-backend matrix).
    const knn_test_mod = b.createModule(.{
        .root_source_file = b.path("src/knn_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    knn_test_mod.addImport("tkrzw_zig", mod);
    const knn_tests = b.addTest(.{ .root_module = knn_test_mod });
    test_step.dependOn(&b.addRunArtifact(knn_tests).step);

    // Killed-writer durability: a writer process is spawned, killed after it
    // synchronises, and the store is reopened and read back.
    const kill_writer_mod = b.createModule(.{
        .root_source_file = b.path("tests/kill_writer.zig"),
        .target = target,
        .optimize = optimize,
    });
    kill_writer_mod.addImport("tkrzw_zig", mod);
    const kill_writer = b.addExecutable(.{
        .name = "kill-writer",
        .root_module = kill_writer_mod,
    });
    const kill_writer_options = b.addOptions();
    kill_writer_options.addOptionPath("writer_path", kill_writer.getEmittedBin());
    const kill_writer_test_mod = b.createModule(.{
        .root_source_file = b.path("src/kill_writer_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    kill_writer_test_mod.addImport("tkrzw_zig", mod);
    kill_writer_test_mod.addImport("kill_writer_options", kill_writer_options.createModule());
    const kill_writer_tests = b.addTest(.{ .root_module = kill_writer_test_mod });
    kill_writer_tests.step.dependOn(&kill_writer.step);
    test_step.dependOn(&b.addRunArtifact(kill_writer_tests).step);

    // Cross-process no_wait file-lock contention tests (#38, #42).
    const lock_holder_mod = b.createModule(.{
        .root_source_file = b.path("tests/lock_holder.zig"),
        .target = target,
        .optimize = optimize,
    });
    lock_holder_mod.addImport("tkrzw_zig", mod);
    const lock_holder = b.addExecutable(.{
        .name = "lock-holder",
        .root_module = lock_holder_mod,
    });
    const lock_holder_options = b.addOptions();
    lock_holder_options.addOptionPath("holder_path", lock_holder.getEmittedBin());
    const file_lock_test_mod = b.createModule(.{
        .root_source_file = b.path("src/file_lock_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    file_lock_test_mod.addImport("tkrzw_zig", mod);
    file_lock_test_mod.addImport("lock_holder_options", lock_holder_options.createModule());
    const file_lock_tests = b.addTest(.{ .root_module = file_lock_test_mod });
    file_lock_tests.step.dependOn(&lock_holder.step);
    test_step.dependOn(&b.addRunArtifact(file_lock_tests).step);

    // Generic comptime common DBM contract suite across all backends (#38, #41).
    const common_dbm_test_mod = b.createModule(.{
        .root_source_file = b.path("src/dbm_test_common.zig"),
        .target = target,
        .optimize = optimize,
    });
    common_dbm_test_mod.addImport("tkrzw_zig", mod);
    const common_dbm_tests = b.addTest(.{ .root_module = common_dbm_test_mod });
    test_step.dependOn(&b.addRunArtifact(common_dbm_tests).step);

    // Multi-threaded stress suite: four threads per DBM, ~30 s of serial work
    // in Debug. Tests inside one binary run one after another, but separate
    // test binaries run in parallel, so the suite is compiled into several
    // shards (selected by test-name filters) that `zig build test` runs
    // alongside everything else. `zig build test-stress` runs only the shards.
    // Each binary includes only the root module's tests (dbm_test_common is an
    // imported module, so its tests are not duplicated here).
    const stress_test_mod = b.createModule(.{
        .root_source_file = b.path("src/dbm_stress_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    stress_test_mod.addImport("tkrzw_zig", mod);
    stress_test_mod.addImport("dbm_test_common", common_dbm_test_mod);
    const stress_step = b.step("test-stress", "Run only the multi-threaded stress tests");
    // ~10 s per shard; every test name in src/dbm_stress_test.zig must match
    // exactly one shard's filters.
    const stress_shards = [_][]const []const u8{
        &.{ "TinyDBM", "BabyDBM", "CacheDBM", "TreeDBM", "PolyDBM in-memory", "StdFile append" },
        &.{ "HashDBM", "SkipDBM" },
        &.{ "PolyDBM .tkh", "PolyDBM .tkt", "PolyDBM .tks" },
    };
    for (stress_shards) |filters| {
        const stress_tests = b.addTest(.{ .root_module = stress_test_mod, .filters = filters });
        const run_stress = b.addRunArtifact(stress_tests);
        stress_step.dependOn(&run_stress.step);
        test_step.dependOn(&run_stress.step);
    }
}
