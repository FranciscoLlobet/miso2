const std = @import("std");

const p256_spki_prefix = [_]u8{
    0x30, 0x59,
    0x30, 0x13,
    0x06, 0x07,
    0x2a, 0x86,
    0x48, 0xce,
    0x3d, 0x02,
    0x01, 0x06,
    0x08, 0x2a,
    0x86, 0x48,
    0xce, 0x3d,
    0x03, 0x01,
    0x07, 0x03,
    0x42, 0x00,
};
const p256_spki_der_len: usize = p256_spki_prefix.len + 65;

/// Parse and validate a NIST P-256 SubjectPublicKeyInfo public key from raw DER (91 B),
/// PEM (`-----BEGIN PUBLIC KEY-----`), or raw Base64 text. Panics on invalid or private keys.
fn parseP256SpkiDer(allocator: std.mem.Allocator, raw: []const u8, path_label: []const u8) []const u8 {
    if (raw.len == p256_spki_der_len and
        std.mem.eql(u8, raw[0..p256_spki_prefix.len], &p256_spki_prefix) and
        raw[p256_spki_prefix.len] == 0x04)
    {
        return allocator.dupe(u8, raw) catch @panic("OOM");
    }

    // Reject PEM private keys explicitly to prevent accidental secret embedding.
    if (std.mem.indexOf(u8, raw, "PRIVATE KEY") != null) {
        std.debug.panic("fw_signing_pub_key '{s}' appears to be a PRIVATE key; pass a PUBLIC key instead", .{path_label});
    }

    // Extract Base64 body from PEM if markers are present, otherwise treat entire file as Base64.
    const body: []const u8 = blk: {
        const begin_marker = "-----BEGIN PUBLIC KEY-----";
        const end_marker = "-----END PUBLIC KEY-----";
        if (std.mem.indexOf(u8, raw, begin_marker)) |start| {
            const body_start = start + begin_marker.len;
            const end = std.mem.indexOfPos(u8, raw, body_start, end_marker) orelse
                std.debug.panic("fw_signing_pub_key '{s}': missing PEM END PUBLIC KEY marker", .{path_label});
            break :blk raw[body_start..end];
        }
        break :blk raw;
    };

    var clean: [256]u8 = undefined;
    var clean_len: usize = 0;
    for (body) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') continue;
        if (clean_len >= clean.len) {
            std.debug.panic("fw_signing_pub_key '{s}': Base64 content too large for P-256 SPKI", .{path_label});
        }
        clean[clean_len] = ch;
        clean_len += 1;
    }

    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(clean[0..clean_len]) catch
        std.debug.panic("fw_signing_pub_key '{s}': invalid Base64 or DER public key", .{path_label});
    if (decoded_len != p256_spki_der_len) {
        std.debug.panic("fw_signing_pub_key '{s}': decoded length {d} != {d} bytes (expected NIST P-256 SPKI DER)", .{ path_label, decoded_len, p256_spki_der_len });
    }

    const der = allocator.alloc(u8, p256_spki_der_len) catch @panic("OOM");
    std.base64.standard.Decoder.decode(der, clean[0..clean_len]) catch
        std.debug.panic("fw_signing_pub_key '{s}': failed to decode Base64 public key", .{path_label});

    if (!std.mem.eql(u8, der[0..p256_spki_prefix.len], &p256_spki_prefix) or der[p256_spki_prefix.len] != 0x04) {
        std.debug.panic("fw_signing_pub_key '{s}': not a valid uncompressed NIST P-256 SubjectPublicKeyInfo public key", .{path_label});
    }
    return der;
}

fn loadBootstrapFwPubKey(b: *std.Build, explicit_path: ?[]const u8) []const u8 {
    if (explicit_path) |path| {
        if (path.len == 0) return &.{};
        const raw = b.build_root.handle.readFileAlloc(b.graph.io, path, b.allocator, .limited(4096)) catch |err| {
            std.debug.panic("failed to read -Dfw_signing_pub_key='{s}': {s}", .{ path, @errorName(err) });
        };
        return parseP256SpkiDer(b.allocator, raw, path);
    }

    // Auto-embed keys/fw_public_key.{der,pem,b64} if generated locally (e.g. via `uv run inv private-key`).
    const default_candidates = [_][]const u8{
        "keys/fw_public_key.der",
        "keys/fw_public_key.pem",
        "keys/fw_public_key.b64",
    };
    for (default_candidates) |candidate| {
        if (b.build_root.handle.readFileAlloc(b.graph.io, candidate, b.allocator, .limited(4096))) |raw| {
            return parseP256SpkiDer(b.allocator, raw, candidate);
        } else |_| {}
    }

    return &.{};
}

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) void {

    //const target = b.standardTargetOptions(.{});
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .os_tag = .freestanding,
        .abi = .eabihf,
        .cpu_model = .{
            .explicit = &std.Target.arm.cpu.cortex_m4,
        },
    });
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    const http_test_url = b.option(
        []const u8,
        "http_test_url",
        "Target URL for the startup HTTP HEAD test (default: http://192.168.16.158:80/)",
    ) orelse "http://192.168.16.158:80/";
    const fw_signing_pub_key_opt = b.option(
        []const u8,
        "fw_signing_pub_key",
        "Path to P-256 firmware verification public key (.der, .pem, or .b64) to embed for bootstrapping (auto-detects keys/fw_public_key.{der,pem,b64} if present)",
    );
    const fw_signing_pub_key_der = loadBootstrapFwPubKey(b, fw_signing_pub_key_opt);

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "http_test_url", http_test_url);
    build_options.addOption([]const u8, "fw_signing_pub_key_der", fw_signing_pub_key_der);
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    // This creates a module, which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Zig modules are the preferred way of making Zig code available to consumers.
    // addModule defines a module that we intend to make available for importing
    // to our consumers. We must give it a name because a Zig package can expose
    // multiple modules and consumers will need to be able to specify which
    // module they want to access.
    const mod = b.addModule("miso2", .{
        // The root source file is the "entry point" of this module. Users of
        // this module will only be able to access public declarations contained
        // in this file, which means that if you have declarations that you
        // intend to expose to consumers that were defined in other files part
        // of this module, you will have to make sure to re-export them from
        // the root file.
        .root_source_file = b.path("src/root.zig"),
        // Later on we'll use this module as the root module of a test executable
        // which requires us to specify a target.
        .target = target,
    });

    const board = b.dependency("frdmmcxe247", .{});

    // Here we define an executable. An executable needs to have a root module
    // which needs to expose a `main` function. While we could add a main function
    // to the module defined above, it's sometimes preferable to split business
    // logic and the CLI into two separate modules.
    //
    // If your goal is to create a Zig library for others to use, consider if
    // it might benefit from also exposing a CLI tool. A parser library for a
    // data serialization format could also bundle a CLI syntax checker, for example.
    //
    // If instead your goal is to create an executable, consider if users might
    // be interested in also being able to embed the core functionality of your
    // program in their own executable in order to avoid the overhead involved in
    // subprocessing your CLI tool.
    //
    // If neither case applies to you, feel free to delete the declaration you
    // don't need and to put everything under a single module.
    const exe = b.addExecutable(.{
        .name = "miso2.elf",
        .root_module = b.createModule(.{
            // b.createModule defines a new module just like b.addModule but,
            // unlike b.addModule, it does not expose the module to consumers of
            // this package, which is why in this case we don't have to give it a name.
            .root_source_file = b.path("src/main.zig"),
            // Target and optimization levels must be explicitly wired in when
            // defining an executable or library (in the root module), and you
            // can also hardcode a specific target for an executable or library
            // definition if desireable (e.g. firmware for embedded devices).
            .target = target,
            .optimize = optimize,
            // List of modules available for import in source files part of the
            // root module.
            .imports = &.{
                // Here "miso2" is the name you will use in your source code to
                // import this module (e.g. `@import("miso2")`). The name is
                // repeated because you are allowed to rename your imports, which
                // can be extremely useful in case of collisions (which can happen
                // importing modules from different packages).
                .{ .name = "miso2", .module = mod },
            },
        }),
    });

    exe.root_module.addImport("board", board.module("board"));
    exe.root_module.addImport("cmsis_rtx", board.module("cmsis_rtx"));
    exe.root_module.addImport("lwip", board.module("lwip"));
    exe.root_module.addImport("paho_mqtt_embedded_c", board.module("paho_mqtt_embedded_c"));
    exe.root_module.addImport("picohttpparser", board.module("picohttpparser"));
    exe.root_module.addImport("flashdb", board.module("flashdb"));
    exe.root_module.addImport("mbedtls", board.module("mbedtls"));
    exe.root_module.addOptions("build_options", build_options);

    exe.root_module.addObjectFile(b.path("external/picolibc/libc.a"));

    // Link against the board library (contains startup code, clock config, pin mux, system init)
    exe.root_module.linkLibrary(board.artifact("board"));

    // Enable linker section GC in all build modes (including Debug) so unused
    // compiler_rt and C library functions compiled with -ffunction-sections /
    // -fdata-sections do not bloat MCXE247 Flash while preserving full DWARF debug info.
    exe.link_function_sections = true;
    exe.link_data_sections = true;
    exe.link_gc_sections = true;

    exe.setLinkerScript(b.path("board/frdmmcxe247/linker/MCXE247_flash.ld"));

    // Host-side ELF patcher that embeds __fw_length and compensating __fw_crc32
    // so that IEEE 802.3 CRC-32 over 0x00000000 .. __fw_length equals 0x00000000.
    const patcher_mod = b.createModule(.{
        .root_source_file = b.path("tools/patch_fw_crc.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const patcher = b.addExecutable(.{
        .name = "patch_fw_crc",
        .root_module = patcher_mod,
    });

    const patch_elf = b.addRunArtifact(patcher);
    patch_elf.addFileArg(exe.getEmittedBin());
    const patched_elf = patch_elf.addOutputFileArg("miso2.elf");

    const hex = b.addObjCopy(patched_elf, .{
        .format = .hex,
    });
    const bin = b.addObjCopy(patched_elf, .{
        .format = .bin,
    });

    // Install patched firmware ELF and derived HEX/BIN images into <prefix>/bin/.
    b.getInstallStep().dependOn(&b.addInstallBinFile(patched_elf, "miso2.elf").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(hex.getOutput(), "miso2.hex").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(bin.getOutput(), "miso2.bin").step);

    const docs_obj = b.addObject(.{
        .name = "miso2",
        .root_module = exe.root_module,
    });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_obj.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate HTML documentation from Zig source");
    docs_step.dependOn(&install_docs.step);

    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    // Host unit tests for the build-time ELF CRC patcher and firmware CRC self-check logic.
    const patcher_tests = b.addTest(.{
        .root_module = patcher_mod,
    });
    const run_patcher_tests = b.addRunArtifact(patcher_tests);

    const fw_crc_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fw_crc.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run_fw_crc_tests = b.addRunArtifact(fw_crc_tests);

    const picohttp_host_dep = b.dependency("picohttpparser", .{
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const picohttp_tests = b.addTest(.{
        .root_module = picohttp_host_dep.module("picohttpparser"),
    });
    const run_picohttp_tests = b.addRunArtifact(picohttp_tests);

    const http_client_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/http.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "picohttpparser", .module = picohttp_host_dep.module("picohttpparser") },
            },
        }),
    });
    const run_http_client_tests = b.addRunArtifact(http_client_tests);

    const test_picohttp_step = b.step("test-picohttp", "Run picohttpparser and HTTP client host unit tests");
    test_picohttp_step.dependOn(&run_picohttp_tests.step);
    test_picohttp_step.dependOn(&run_http_client_tests.step);

    const flashdb_host_dep = b.dependency("flashdb", .{
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const flashdb_tests = b.addTest(.{
        .root_module = flashdb_host_dep.module("flashdb_tests"),
    });
    const run_flashdb_tests = b.addRunArtifact(flashdb_tests);

    const test_flashdb_step = b.step("test-flashdb", "Run FlashDB package host unit tests");
    test_flashdb_step.dependOn(&run_flashdb_tests.step);

    const settings_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/settings.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "flashdb", .module = flashdb_host_dep.module("flashdb") },
            },
        }),
    });
    const run_settings_tests = b.addRunArtifact(settings_tests);

    const test_settings_step = b.step("test-settings", "Run FlashDB settings module host unit tests");
    test_settings_step.dependOn(&run_settings_tests.step);

    const mbedtls_host_dep = b.dependency("mbedtls", .{
        .target = b.graph.host,
        .optimize = .Debug,
    });
    const mbedtls_tests = b.addTest(.{
        .root_module = mbedtls_host_dep.module("mbedtls_tests"),
    });
    const run_mbedtls_tests = b.addRunArtifact(mbedtls_tests);

    const test_mbedtls_step = b.step("test-mbedtls", "Run Mbed TLS package host unit tests");
    test_mbedtls_step.dependOn(&run_mbedtls_tests.step);

    const device_key_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/device_key.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "flashdb", .module = flashdb_host_dep.module("flashdb") },
                .{ .name = "mbedtls", .module = mbedtls_host_dep.module("mbedtls") },
            },
        }),
    });
    const run_device_key_tests = b.addRunArtifact(device_key_tests);

    const test_device_key_step = b.step("test-device-key", "Run EC device key KV persistence host unit tests");
    test_device_key_step.dependOn(&run_device_key_tests.step);

    const fw_key_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fw_key.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "flashdb", .module = flashdb_host_dep.module("flashdb") },
                .{ .name = "mbedtls", .module = mbedtls_host_dep.module("mbedtls") },
            },
        }),
    });
    fw_key_tests.root_module.addOptions("build_options", build_options);
    const run_fw_key_tests = b.addRunArtifact(fw_key_tests);

    const test_fw_key_step = b.step("test-fw-key", "Run firmware verification bootstrap + KV public key host unit tests");
    test_fw_key_step.dependOn(&run_fw_key_tests.step);

    const test_step = b.step("test", "Run host unit tests");
    test_step.dependOn(&run_patcher_tests.step);
    test_step.dependOn(&run_fw_crc_tests.step);
    test_step.dependOn(&run_picohttp_tests.step);
    test_step.dependOn(&run_http_client_tests.step);
    test_step.dependOn(&run_flashdb_tests.step);
    test_step.dependOn(&run_settings_tests.step);
    test_step.dependOn(&run_mbedtls_tests.step);
    test_step.dependOn(&run_device_key_tests.step);
    test_step.dependOn(&run_fw_key_tests.step);

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.
}
