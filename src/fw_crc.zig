//! Runtime firmware integrity self-check using IEEE 802.3 CRC-32.
//!
//! Reads the build-time patched `__fw_length` and `__fw_crc32` symbols from
//! `.fw_meta` via volatile loads (preventing compile-time constant folding),
//! validates image bounds against the MCXE247 internal flash geometry, and
//! hashes `0x00000000 .. __fw_length` in a single contiguous CRC-32 pass.
//! Because `__fw_crc32` holds the GF(2) compensating word, a valid image
//! yields exactly `0x00000000`.

const std = @import("std");

/// MCXE247 internal program flash base address.
pub const flash_base: usize = 0x0000_0000;

/// MCXE247 total internal program flash size (1,536 KiB).
pub const flash_size: u32 = 0x0018_0000;

/// Minimum valid firmware image size: `.interrupts` (0x400) + `.flash_config`
/// (0x10) + `.fw_meta` (0x30).
pub const min_fw_length: u32 = 0x0000_0440;

/// Standard IEEE 802.3 CRC-32 known-answer test vector and expected digest.
/// Verified before accepting a `0x00000000` compensating CRC result so a
/// stuck-at-zero or unclocked hardware CRC peripheral cannot falsely pass.
pub const kat_input = "123456789";
pub const kat_expected: u32 = 0xCBF4_3926;

pub const Status = enum {
    pass,
    invalid_length,
    crc_mismatch,
    hw_error,
};

pub const Report = struct {
    status: Status,
    fw_length: u32,
    crc_word: u32,
    computed_crc: u32,
};

extern const __fw_length: u32;
extern const __fw_crc32: u32;

/// Read the build-time patched firmware length word from `.fw_meta` without
/// allowing compile-time constant folding.
pub fn readFwLength() u32 {
    const ptr: *const volatile u32 = @ptrCast(&__fw_length);
    return ptr.*;
}

/// Read the build-time patched compensating CRC-32 word from `.fw_meta` without
/// allowing compile-time constant folding.
pub fn readFwCrc32() u32 {
    const ptr: *const volatile u32 = @ptrCast(&__fw_crc32);
    return ptr.*;
}

/// Validate firmware length bounds (rejecting 0, 0xFFFFFFFF, unaligned lengths,
/// and lengths outside `[min_len, max_len]`).
pub fn isValidLength(fw_length: u32, min_len: u32, max_len: u32) bool {
    if (fw_length == 0 or fw_length == 0xFFFF_FFFF) return false;
    if (fw_length < min_len or fw_length > max_len) return false;
    if ((fw_length & 3) != 0) return false;
    return true;
}

/// Verify an in-memory firmware image slice (used by host unit tests and OTA
/// staging verification).
pub fn verifySlice(
    image: []const u8,
    fw_length: u32,
    crc_word: u32,
    min_len: u32,
    max_len: u32,
) Report {
    if (!isValidLength(fw_length, min_len, max_len) or fw_length > image.len) {
        return .{
            .status = .invalid_length,
            .fw_length = fw_length,
            .crc_word = crc_word,
            .computed_crc = 0xFFFF_FFFF,
        };
    }

    const computed = std.hash.Crc32.hash(image[0..fw_length]);
    return .{
        .status = if (computed == 0) .pass else .crc_mismatch,
        .fw_length = fw_length,
        .crc_word = crc_word,
        .computed_crc = computed,
    };
}

/// Verify an in-memory firmware image slice using a hardware (or mock) CRC-32
/// device providing `hash([]const u8) !u32` and `hashSlices([]const []const u8) !u32`.
pub fn verifySliceWith(
    crc_dev: anytype,
    image: []const u8,
    fw_length: u32,
    crc_word: u32,
    min_len: u32,
    max_len: u32,
) Report {
    if (!isValidLength(fw_length, min_len, max_len) or fw_length > image.len) {
        return .{
            .status = .invalid_length,
            .fw_length = fw_length,
            .crc_word = crc_word,
            .computed_crc = 0xFFFF_FFFF,
        };
    }

    const kat = crc_dev.hash(kat_input) catch {
        return .{
            .status = .hw_error,
            .fw_length = fw_length,
            .crc_word = crc_word,
            .computed_crc = 0xFFFF_FFFF,
        };
    };
    if (kat != kat_expected) {
        return .{
            .status = .hw_error,
            .fw_length = fw_length,
            .crc_word = crc_word,
            .computed_crc = kat,
        };
    }

    const computed = crc_dev.hashSlices(&.{image[0..fw_length]}) catch {
        return .{
            .status = .hw_error,
            .fw_length = fw_length,
            .crc_word = crc_word,
            .computed_crc = 0xFFFF_FFFF,
        };
    };
    return .{
        .status = if (computed == 0) .pass else .crc_mismatch,
        .fw_length = fw_length,
        .crc_word = crc_word,
        .computed_crc = computed,
    };
}

/// Perform the on-target startup CRC-32 self-check over internal flash
/// `0x00000000 .. __fw_length` using the hardware CRC-32 peripheral `crc_dev`.
pub fn selfTest(crc_dev: anytype) Report {
    const fw_len = readFwLength();
    const crc_word = readFwCrc32();

    if (!isValidLength(fw_len, min_fw_length, flash_size)) {
        return .{
            .status = .invalid_length,
            .fw_length = fw_len,
            .crc_word = crc_word,
            .computed_crc = 0xFFFF_FFFF,
        };
    }

    // Known-answer check guards against a stuck-at-zero or uninitialized CRC block.
    const kat = crc_dev.hash(kat_input) catch {
        return .{
            .status = .hw_error,
            .fw_length = fw_len,
            .crc_word = crc_word,
            .computed_crc = 0xFFFF_FFFF,
        };
    };
    if (kat != kat_expected) {
        return .{
            .status = .hw_error,
            .fw_length = fw_len,
            .crc_word = crc_word,
            .computed_crc = kat,
        };
    }

    // Address 0x00000000 requires `allowzero` in Zig; copy the initial 64 bytes
    // into a stack buffer and feed both segments in a single hardware CRC pass.
    const base: [*]allowzero const u8 = @ptrFromInt(flash_base);
    var head: [64]u8 = undefined;
    for (&head, 0..) |*dst, i| {
        dst.* = base[i];
    }

    const rest: [*]const u8 = @ptrFromInt(flash_base + head.len);
    const computed = crc_dev.hashSlices(&.{
        &head,
        rest[0 .. fw_len - head.len],
    }) catch {
        return .{
            .status = .hw_error,
            .fw_length = fw_len,
            .crc_word = crc_word,
            .computed_crc = 0xFFFF_FFFF,
        };
    };

    return .{
        .status = if (computed == 0) .pass else .crc_mismatch,
        .fw_length = fw_len,
        .crc_word = crc_word,
        .computed_crc = computed,
    };
}

// ============================================================================
// Host Unit Tests
// ============================================================================

const testing = std.testing;

test "isValidLength enforces bounds, alignment, and rejects sentinel values" {
    try testing.expect(!isValidLength(0, min_fw_length, flash_size));
    try testing.expect(!isValidLength(0xFFFF_FFFF, min_fw_length, flash_size));
    try testing.expect(!isValidLength(min_fw_length - 4, min_fw_length, flash_size));
    try testing.expect(!isValidLength(min_fw_length + 1, min_fw_length, flash_size));
    try testing.expect(!isValidLength(flash_size + 4, min_fw_length, flash_size));

    try testing.expect(isValidLength(min_fw_length, min_fw_length, flash_size));
    try testing.expect(isValidLength(flash_size, min_fw_length, flash_size));
    try testing.expect(isValidLength(0x0009_8000, min_fw_length, flash_size));
}

test "verifySlice detects valid, corrupt, and out-of-bounds images" {
    var img: [0x480]u8 = undefined;
    for (&img, 0..) |*b, i| b.* = @truncate(i *% 17 +% 3);

    // Embed length and trailer compensating word for a quick self-contained vector.
    const fw_len: u32 = img.len;
    std.mem.writeInt(u32, img[0x410..][0..4], fw_len, .little);
    const crc_word = std.hash.Crc32.hash(img[0 .. img.len - 4]) ^ 0x6DD9_0A9D;
    std.mem.writeInt(u32, img[img.len - 4 ..][0..4], crc_word, .little);

    const pass_report = verifySlice(&img, fw_len, crc_word, min_fw_length, flash_size);
    try testing.expectEqual(Status.pass, pass_report.status);
    try testing.expectEqual(@as(u32, 0), pass_report.computed_crc);

    // Corrupt a single byte and expect crc_mismatch.
    img[0x440] ^= 0x80;
    const fail_report = verifySlice(&img, fw_len, crc_word, min_fw_length, flash_size);
    try testing.expectEqual(Status.crc_mismatch, fail_report.status);
    try testing.expect(fail_report.computed_crc != 0);

    // Reject unpatched 0xFFFFFFFF length.
    const bad_len_report = verifySlice(&img, 0xFFFF_FFFF, 0xFFFF_FFFF, min_fw_length, flash_size);
    try testing.expectEqual(Status.invalid_length, bad_len_report.status);
}

test "verifySliceWith exercises hardware CRC backend and catches stuck-at-zero HW" {
    const MockCrc = struct {
        mode: enum { normal, stuck_zero, fail_error } = .normal,

        pub fn hash(self: *@This(), data: []const u8) error{hw_fault}!u32 {
            return switch (self.mode) {
                .normal => std.hash.Crc32.hash(data),
                .stuck_zero => 0,
                .fail_error => error.hw_fault,
            };
        }

        pub fn hashSlices(self: *@This(), slices: []const []const u8) error{hw_fault}!u32 {
            return switch (self.mode) {
                .normal => blk: {
                    var h = std.hash.Crc32.init();
                    for (slices) |s| h.update(s);
                    break :blk h.final();
                },
                .stuck_zero => 0,
                .fail_error => error.hw_fault,
            };
        }
    };

    var img: [0x480]u8 = undefined;
    for (&img, 0..) |*b, i| b.* = @truncate(i *% 17 +% 3);

    const fw_len: u32 = img.len;
    std.mem.writeInt(u32, img[0x410..][0..4], fw_len, .little);
    const crc_word = std.hash.Crc32.hash(img[0 .. img.len - 4]) ^ 0x6DD9_0A9D;
    std.mem.writeInt(u32, img[img.len - 4 ..][0..4], crc_word, .little);

    var mock: MockCrc = .{ .mode = .normal };
    const pass_report = verifySliceWith(&mock, &img, fw_len, crc_word, min_fw_length, flash_size);
    try testing.expectEqual(Status.pass, pass_report.status);
    try testing.expectEqual(@as(u32, 0), pass_report.computed_crc);

    // Stuck-at-zero peripheral must NOT falsely pass.
    mock.mode = .stuck_zero;
    const stuck_report = verifySliceWith(&mock, &img, fw_len, crc_word, min_fw_length, flash_size);
    try testing.expectEqual(Status.hw_error, stuck_report.status);

    // Hardware driver error must report hw_error.
    mock.mode = .fail_error;
    const err_report = verifySliceWith(&mock, &img, fw_len, crc_word, min_fw_length, flash_size);
    try testing.expectEqual(Status.hw_error, err_report.status);

    // Single-bit corruption is detected as crc_mismatch.
    mock.mode = .normal;
    img[0x440] ^= 0x80;
    const mismatch_report = verifySliceWith(&mock, &img, fw_len, crc_word, min_fw_length, flash_size);
    try testing.expectEqual(Status.crc_mismatch, mismatch_report.status);
    try testing.expect(mismatch_report.computed_crc != 0);
}
