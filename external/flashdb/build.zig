// Copyright 2026 Francisco Llobet-Blandino
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//    http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const is_freestanding = target.result.os.tag == .freestanding;

    // =========================================================================
    // FlashDB compile-time configuration options
    // =========================================================================
    const enable_kvdb = b.option(bool, "kvdb", "Enable FlashDB KVDB support (default: true)") orelse true;
    const enable_tsdb = b.option(bool, "tsdb", "Enable FlashDB TSDB support (default: true)") orelse true;
    const enable_kv_auto_update = b.option(bool, "kv_auto_update", "Enable KV auto-update on version change (default: false)") orelse false;
    const use_fal = b.option(bool, "use_fal", "Enable FAL storage backend mode (default: true)") orelse true;
    const include_fal_src = b.option(bool, "include_fal_src", "Compile bundled FAL C sources (requires consumer-injected fal_cfg.h; default: false)") orelse false;
    const use_file_posix = b.option(bool, "use_file_posix", "Enable POSIX file storage mode (default: false)") orelse false;
    const use_file_libc = b.option(bool, "use_file_libc", "Enable libc FILE storage mode (default: false)") orelse false;
    const write_gran = b.option(u32, "write_gran", "Flash write granularity in bits: 1, 8, 32, 64, 128, or 256 (default: 64)") orelse 64;
    const kv_name_max = b.option(u32, "kv_name_max", "Maximum KV key name length in bytes (default: 64)") orelse 64;
    const kv_cache_table_size = b.option(u32, "kv_cache_table_size", "KV lookup cache entries, 0 disables (default: 64)") orelse 64;
    const sector_cache_table_size = b.option(u32, "sector_cache_table_size", "Sector cache entries, 0 disables (default: 8)") orelse 8;
    const timestamp_64bit = b.option(bool, "timestamp_64bit", "Use 64-bit timestamps in TSDB (default: false)") orelse false;
    const debug = b.option(bool, "debug", "Enable FlashDB debug logging (default: false)") orelse false;

    switch (write_gran) {
        1, 8, 32, 64, 128, 256 => {},
        else => @panic("flashdb: write_gran must be one of 1, 8, 32, 64, 128, or 256"),
    }

    const fdb_cfg_header = b.addConfigHeader(.{
        .style = .blank,
        .include_path = "fdb_cfg.h",
    }, .{
        .FDB_USING_KVDB = if (enable_kvdb) @as(?i64, 1) else null,
        .FDB_KV_AUTO_UPDATE = if (enable_kvdb and enable_kv_auto_update) @as(?i64, 1) else null,
        .FDB_USING_TSDB = if (enable_tsdb) @as(?i64, 1) else null,
        .FDB_USING_FAL_MODE = if (use_fal) @as(?i64, 1) else null,
        .FDB_WRITE_GRAN = @as(i64, write_gran),
        .FDB_USING_FILE_POSIX_MODE = if (use_file_posix) @as(?i64, 1) else null,
        .FDB_USING_FILE_LIBC_MODE = if (use_file_libc) @as(?i64, 1) else null,
        .FDB_KV_NAME_MAX = @as(i64, kv_name_max),
        .FDB_KV_CACHE_TABLE_SIZE = @as(i64, kv_cache_table_size),
        .FDB_SECTOR_CACHE_TABLE_SIZE = @as(i64, sector_cache_table_size),
        .FDB_USING_TIMESTAMP_64BIT = if (timestamp_64bit) @as(?i64, 1) else null,
        .FDB_DEBUG_ENABLE = if (debug) @as(?i64, 1) else null,
    });

    // =========================================================================
    // Static C Library (libflashdb.a)
    // =========================================================================
    const lib = b.addLibrary(.{
        .name = "flashdb",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = !is_freestanding,
        }),
    });

    const c_flags: []const []const u8 = &.{
        "-std=c99",
        "-O2",
        "-ffunction-sections",
        "-fdata-sections",
        "-fno-common",
        "-fno-sanitize=undefined",
    };

    var src_files: std.ArrayList([]const u8) = .empty;
    src_files.append(b.allocator, "fdb.c") catch @panic("OOM");
    src_files.append(b.allocator, "fdb_utils.c") catch @panic("OOM");
    if (enable_kvdb) {
        src_files.append(b.allocator, "fdb_kvdb.c") catch @panic("OOM");
    }
    if (enable_tsdb) {
        src_files.append(b.allocator, "fdb_tsdb.c") catch @panic("OOM");
    }
    if (use_file_posix or use_file_libc) {
        src_files.append(b.allocator, "fdb_file.c") catch @panic("OOM");
    }

    lib.root_module.addCSourceFiles(.{
        .root = b.path("FlashDB/src"),
        .files = src_files.items,
        .flags = c_flags,
    });

    if (use_fal and include_fal_src) {
        lib.root_module.addCSourceFiles(.{
            .root = b.path("FlashDB/port/fal/src"),
            .files = &.{
                "fal.c",
                "fal_flash.c",
                "fal_partition.c",
            },
            .flags = c_flags,
        });
    }

    lib.root_module.addConfigHeader(fdb_cfg_header);
    lib.root_module.addIncludePath(b.path("FlashDB/inc"));
    if (use_fal) {
        lib.root_module.addIncludePath(b.path("FlashDB/port/fal/inc"));
        if (!include_fal_src) {
            lib.root_module.addIncludePath(b.path("src/config"));
        }
    }
    if (is_freestanding) {
        lib.root_module.addIncludePath(b.path("../picolibc/include"));
    }

    // Export public headers for C/Zig consumers under `flashdb/include/`.
    lib.installHeader(fdb_cfg_header.getOutputFile(), "flashdb/include/fdb_cfg.h");
    lib.installHeadersDirectory(
        b.path("FlashDB/inc"),
        "flashdb/include",
        .{
            .include_extensions = &.{".h"},
            .exclude_extensions = &.{"_template.h"},
        },
    );
    if (use_fal) {
        lib.installHeadersDirectory(
            b.path("FlashDB/port/fal/inc"),
            "flashdb/include",
            .{ .include_extensions = &.{".h"} },
        );
        if (!include_fal_src) {
            lib.installHeadersDirectory(
                b.path("src/config"),
                "flashdb/include",
                .{ .include_extensions = &.{".h"} },
            );
        }
    }

    b.installArtifact(lib);

    // =========================================================================
    // Zig Module ("flashdb")
    // =========================================================================
    const mod = b.addModule("flashdb", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = !is_freestanding,
    });
    mod.addConfigHeader(fdb_cfg_header);
    mod.addIncludePath(b.path("src"));
    mod.addIncludePath(b.path("FlashDB/inc"));
    if (use_fal) {
        mod.addIncludePath(b.path("FlashDB/port/fal/inc"));
        if (!include_fal_src) {
            mod.addIncludePath(b.path("src/config"));
        }
    }
    if (is_freestanding) {
        mod.addIncludePath(b.path("../picolibc/include"));
    }
    mod.linkLibrary(lib);

    // =========================================================================
    // Host Unit Tests (separate test root so downstream test suites can supply
    // their own FAL mocks without `fal_*` symbol collisions)
    // =========================================================================
    const test_mod = b.addModule("flashdb_tests", .{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = !is_freestanding,
        .imports = &.{
            .{ .name = "flashdb", .module = mod },
        },
    });
    const mod_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const test_step = b.step("test", "Run FlashDB Zig package unit tests");
    test_step.dependOn(&run_mod_tests.step);
}
