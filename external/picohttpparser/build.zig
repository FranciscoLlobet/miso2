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

    const lib = b.addLibrary(.{
        .name = "picohttpparser",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = !is_freestanding,
        }),
    });

    lib.root_module.addCSourceFiles(.{
        .root = b.path("picohttpparser"),
        .files = &.{
            "picohttpparser.c",
        },
        .flags = &.{
            "-std=c99",
            "-O2",
            "-ffunction-sections",
            "-fdata-sections",
            "-fno-sanitize=undefined",
        },
    });

    lib.root_module.addIncludePath(b.path("picohttpparser"));
    if (is_freestanding) {
        lib.root_module.addIncludePath(b.path("../picolibc/include"));
    }

    lib.installHeadersDirectory(
        b.path("picohttpparser"),
        "picohttpparser/include",
        .{ .include_extensions = &.{".h"} },
    );

    b.installArtifact(lib);

    const mod = b.addModule("picohttpparser", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = !is_freestanding,
    });
    mod.addIncludePath(b.path("picohttpparser"));
    if (is_freestanding) {
        mod.addIncludePath(b.path("../picolibc/include"));
    }
    mod.linkLibrary(lib);

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const test_step = b.step("test", "Run picohttpparser wrapper unit tests");
    test_step.dependOn(&run_mod_tests.step);
}
