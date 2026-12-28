const std = @import("std");
const builtin = @import("builtin");

comptime {
    const expected_zig_version = std.SemanticVersion{
        .major = 0,
        .minor = 14,
        .patch = 0,
    };
    const actual_zig_version = builtin.zig_version;
    if (actual_zig_version.order(expected_zig_version).compare(.lt)) {
        @compileError(std.fmt.comptimePrint(
            "unsupported zig version: expected {}, found {}",
            .{ expected_zig_version, actual_zig_version },
        ));
    }
}

pub fn build(b: *std.Build) void {
    const steps = .{
        .run = b.step("run", "Run git-remote-sqlite"),
        .@"test" = b.step("test", "Run tests"),
        .test_unit = b.step("test:unit", "Run unit tests"),
        .test_integration = b.step("test:integration", "Run integration tests"),
        .release = b.step("release", "Build release archives for all platforms"),
        .repo_db = b.step("repo-db", "Create SQLite database of this repository"),
    };

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    build_git_remote_sqlite(b, .{
        .run = steps.run,
        .install = b.getInstallStep(),
    }, .{ .target = target, .optimize = optimize });

    build_test(b, .{ .@"test" = steps.@"test", .test_unit = steps.test_unit, .test_integration = steps.test_integration }, .{ .target = target, .optimize = optimize });

    build_release(b, steps.release);

    build_repo_database(b, steps.repo_db);

    // Add repo database to release step
    steps.release.dependOn(steps.repo_db);
}

const Options = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
};

fn build_git_remote_sqlite(b: *std.Build, steps: struct {
    run: *std.Build.Step,
    install: *std.Build.Step,
}, options: Options) void {
    const exe = add_executable(b, options);
    b.installArtifact(exe);

    // Run it from where it's installed. `zig build run -- arg1 arg2` passes arguments on.
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(steps.install);
    if (b.args) |args| run_cmd.addArgs(args);
    steps.run.dependOn(&run_cmd.step);
}

fn add_executable(b: *std.Build, options: Options) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = "git-remote-sqlite",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = options.target,
            .optimize = options.optimize,
        }),
    });
    link_libraries(b, exe.root_module, options);
    return exe;
}

/// SQLite, libgit2 and zlib are built in, so the program needs nothing installed but git.
/// `-fsys=sqlite3` and `-fsys=git2` use the installed ones instead.
fn link_libraries(b: *std.Build, module: *std.Build.Module, options: Options) void {
    module.link_libc = true;

    if (b.systemIntegrationOption("sqlite3", .{})) {
        module.linkSystemLibrary("sqlite3", .{});
    } else if (b.lazyDependency("sqlite", .{})) |sqlite| {
        module.addIncludePath(sqlite.path("."));
        module.linkLibrary(build_sqlite(b, sqlite, options));
    }

    if (b.systemIntegrationOption("git2", .{})) {
        module.linkSystemLibrary("git2", .{});
        module.linkSystemLibrary("z", .{});
    } else if (b.lazyDependency("libgit2", .{})) |libgit2| {
        module.addIncludePath(libgit2.path("include"));
        module.addIncludePath(libgit2.path("deps/zlib"));
        module.linkLibrary(build_libgit2(b, libgit2, options));
    }
}

fn add_c_library(b: *std.Build, name: []const u8, options: Options) *std.Build.Step.Compile {
    return b.addLibrary(.{
        .name = name,
        .root_module = b.createModule(.{
            .target = options.target,
            // Zig's debug checks for C stop on things these libraries do on purpose
            .optimize = if (options.optimize == .ReleaseSmall) .ReleaseSmall else .ReleaseFast,
            .link_libc = true,
        }),
    });
}

fn build_sqlite(b: *std.Build, source: *std.Build.Dependency, options: Options) *std.Build.Step.Compile {
    const lib = add_c_library(b, "sqlite3", options);
    lib.root_module.addCSourceFile(.{
        .file = source.path("sqlite3.c"),
        // Each run uses one thread, and never loads extensions
        .flags = &.{ "-DSQLITE_THREADSAFE=0", "-DSQLITE_OMIT_LOAD_EXTENSION" },
    });
    return lib;
}

/// Leaves out HTTPS and SSH, which only matter for libgit2's own fetches and pushes
fn build_libgit2(b: *std.Build, source: *std.Build.Dependency, options: Options) *std.Build.Step.Compile {
    const lib = add_c_library(b, "git2", options);
    const module = lib.root_module;
    const is_macos = options.target.result.os.tag == .macos;

    const features = b.addConfigHeader(.{
        .style = .{ .cmake = source.path("src/util/git2_features.h.in") },
        .include_path = "git2_features.h",
    }, .{
        .GIT_ARCH_64 = 1,
        .GIT_THREADS = 1,
        .GIT_USE_NSEC = 1,
        .GIT_USE_FUTIMENS = 1,
        .GIT_IO_POLL = 1,
        .GIT_IO_SELECT = 1,
        .GIT_SHA1_COLLISIONDETECT = 1,
        .GIT_SHA256_BUILTIN = 1,
        .GIT_COMPRESSION_ZLIB = 1,
        .GIT_HTTPPARSER_BUILTIN = 1,
    });
    if (is_macos) {
        features.addValues(.{ .GIT_USE_STAT_MTIMESPEC = 1, .GIT_REGEX_REGCOMP_L = 1, .GIT_QSORT_BSD = 1 });
    } else {
        features.addValues(.{ .GIT_USE_STAT_MTIM = 1, .GIT_REGEX_REGCOMP = 1, .GIT_RAND_GETENTROPY = 1, .GIT_RAND_GETLOADAVG = 1 });
    }
    module.addConfigHeader(features);

    for ([_][]const u8{ "include", "src/libgit2", "src/util", "deps/llhttp", "deps/xdiff", "deps/zlib" }) |path| {
        module.addIncludePath(source.path(path));
    }
    add_c_files(b, module, source, &.{
        "src/libgit2",
        "src/libgit2/streams",
        "src/libgit2/transports",
        "src/util",
        "src/util/allocators",
        "src/util/hash/rfc6234",
        "src/util/hash/sha1dc",
        "src/util/unix",
        "deps/llhttp",
        "deps/xdiff",
    }, &.{
        "-DHAVE_CONFIG_H",
        "-D_GNU_SOURCE",
        "-DSHA1DC_NO_STANDARD_INCLUDES=1",
        "-DSHA1DC_CUSTOM_INCLUDE_SHA1_C=\"git2_util.h\"",
        "-DSHA1DC_CUSTOM_INCLUDE_UBC_CHECK_C=\"git2_util.h\"",
    });
    module.addCSourceFiles(.{ .root = source.path("src/util/hash"), .files = &.{ "builtin.c", "collisiondetect.c" } });
    add_c_files(b, module, source, &.{"deps/zlib"}, &.{
        "-DNO_VIZ",
        "-DSTDC",
        "-DNO_GZIP",
        "-DHAVE_SYS_TYPES_H",
        "-DHAVE_STDINT_H",
        "-DHAVE_STDDEF_H",
    });
    return lib;
}

/// Add every C file directly in these directories
fn add_c_files(b: *std.Build, module: *std.Build.Module, source: *std.Build.Dependency, paths: []const []const u8, flags: []const []const u8) void {
    for (paths) |path| {
        var files = std.ArrayList([]const u8).init(b.allocator);
        var dir = source.builder.build_root.handle.openDir(path, .{ .iterate = true }) catch @panic("missing C source");
        defer dir.close();
        var entries = dir.iterate();
        while (entries.next() catch @panic("can't list C source")) |entry| {
            if (std.mem.endsWith(u8, entry.name, ".c")) files.append(b.dupe(entry.name)) catch @panic("OOM");
        }
        // The order on disk varies, and shouldn't change the build
        std.mem.sort([]const u8, files.items, {}, struct {
            fn before(_: void, a: []const u8, z: []const u8) bool {
                return std.mem.lessThan(u8, a, z);
            }
        }.before);
        module.addCSourceFiles(.{ .root = source.path(path), .files = files.items, .flags = flags });
    }
}

fn build_test(b: *std.Build, steps: struct {
    @"test": *std.Build.Step,
    test_unit: *std.Build.Step,
    test_integration: *std.Build.Step,
}, options: Options) void {
    const unit = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = options.target,
            .optimize = options.optimize,
        }),
    });
    link_libraries(b, unit.root_module, options);

    const run_unit = b.addRunArtifact(unit);
    steps.test_unit.dependOn(&run_unit.step);

    // Integration tests - run the e2e script
    const integration_cmd = b.addSystemCommand(&[_][]const u8{ "bash", "src/e2e.sh", b.getInstallPath(.bin, "git-remote-sqlite") });
    integration_cmd.step.dependOn(b.getInstallStep()); // Ensure binary is built first
    steps.test_integration.dependOn(&integration_cmd.step);

    // Safety tests - ways a push could lose or refuse data
    const safety_cmd = b.addSystemCommand(&[_][]const u8{ "bash", "src/safety.sh", b.getInstallPath(.bin, "git-remote-sqlite") });
    safety_cmd.step.dependOn(b.getInstallStep());
    steps.test_integration.dependOn(&safety_cmd.step);

    // Main test step runs both unit and integration tests
    steps.@"test".dependOn(&run_unit.step);
    steps.@"test".dependOn(steps.test_integration);
}

/// Zig can build for every platform from any one of them. Linux ones use musl, which is built in
/// too, so they run on any distribution.
const release_targets = [_]struct { name: []const u8, query: std.Target.Query }{
    .{ .name = "aarch64-linux", .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl } },
    .{ .name = "x86_64-linux", .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl } },
    .{ .name = "aarch64-macos", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } } } },
    .{ .name = "x86_64-macos", .query = .{ .cpu_arch = .x86_64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 13, .minor = 0, .patch = 0 } } } },
};

fn build_release(b: *std.Build, release_step: *std.Build.Step) void {
    for (release_targets) |release| {
        const exe = add_executable(b, .{
            .target = b.resolveTargetQuery(release.query),
            .optimize = .ReleaseSafe,
        });
        exe.root_module.strip = true;

        // Extracting this shouldn't replace someone's own LICENSE
        const files = b.addWriteFiles();
        _ = files.addCopyFile(exe.getEmittedBin(), "git-remote-sqlite");
        _ = files.addCopyFile(b.path("LICENSE"), "LICENSE-git-remote-sqlite");
        if (!b.systemIntegrationOption("git2", .{})) {
            if (b.lazyDependency("libgit2", .{})) |libgit2| {
                _ = files.addCopyFile(libgit2.path("COPYING"), "LICENSE-libgit2");
            }
        }

        const name = b.fmt("git-remote-sqlite-{s}.tar.gz", .{release.name});
        const tar = b.addSystemCommand(&.{ "tar", "-czf" });
        const archive = tar.addOutputFileArg(name);
        tar.addArg("-C");
        tar.addDirectoryArg(files.getDirectory());
        tar.addArgs(&.{ "git-remote-sqlite", "LICENSE-git-remote-sqlite", "LICENSE-libgit2" });
        release_step.dependOn(&b.addInstallFile(archive, name).step);
    }
}

fn build_repo_database(b: *std.Build, repo_db_step: *std.Build.Step) void {
    const db_filename = "git-remote-sqlite.db";
    const db_path = b.fmt("{s}/{s}", .{ b.install_path, db_filename });
    
    // Remove existing database if it exists
    const rm_cmd = b.addSystemCommand(&[_][]const u8{ "rm", "-f", db_path });
    
    // Script to create the database
    const script = b.fmt(
        \\#!/bin/bash
        \\set -euo pipefail
        \\
        \\# Remove existing database
        \\rm -f {s}
        \\
        \\# Create temp directory
        \\TEMP_DIR=$(mktemp -d)
        \\trap "rm -rf $TEMP_DIR" EXIT
        \\
        \\# Initialize bare repo in temp dir
        \\cd "$TEMP_DIR"
        \\git init --bare
        \\
        \\# Configure the SQLite remote
        \\git remote add sqlite "sqlite://{s}"
        \\
        \\# Push current repo to temp bare repo
        \\cd {s}
        \\git push --mirror "file://$TEMP_DIR"
        \\
        \\# Push from temp repo to SQLite
        \\cd "$TEMP_DIR"
        \\export PATH="{s}/bin:$PATH"
        \\git push --mirror sqlite
        \\
        \\# Verify the database was created
        \\if [ -f "{s}" ]; then
        \\    echo "Repository database created: {s}"
        \\    echo "Database size: $(du -h {s} | cut -f1)"
        \\    echo "Objects: $(sqlite3 {s} 'SELECT COUNT(*) FROM git_objects')"
        \\    echo "Refs: $(sqlite3 {s} 'SELECT COUNT(*) FROM git_refs')"
        \\else
        \\    echo "ERROR: Database was not created"
        \\    exit 1
        \\fi
    , .{ db_path, db_path, b.build_root.path orelse ".", b.install_path, db_path, db_path, db_path, db_path, db_path });
    
    // Write and execute the script
    const script_path = b.fmt("{s}/create-repo-db.sh", .{b.cache_root.path orelse "."});
    const write_script = b.addWriteFile(script_path, script);
    
    const create_db = b.addSystemCommand(&[_][]const u8{ "bash", script_path });
    create_db.step.dependOn(b.getInstallStep()); // The script pushes with the program
    create_db.step.dependOn(&write_script.step);
    create_db.step.dependOn(&rm_cmd.step);
    
    repo_db_step.dependOn(&create_db.step);
}
