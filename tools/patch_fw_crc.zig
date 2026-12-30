//! Host-side ELF firmware metadata & compensating CRC-32 patcher.
//!
//! Resolves `__fw_length` and `__fw_crc32` from an ARM Cortex-M ELF file,
//! reconstructs the contiguous flash image (`flash_base .. image_end`, 4-byte
//! aligned with `0xFF` gap fill), embeds `fw_length` (LE u32), solves in O(N)
//! closed form over GF(2) for the unique compensating 32-bit IEEE 802.3 CRC-32
//! word such that `Crc32.hash(flash_image) == 0x00000000`, self-verifies the
//! result, and writes the patched ELF.

const std = @import("std");
const elf = std.elf;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

/// Reflected IEEE 802.3 CRC-32 polynomial (bit-reversal of 0x04C11DB7).
pub const crc32_poly_reflected: u32 = 0xEDB8_8320;

/// Closed-form trailer XOR constant: `0xFFFFFFFF ^ (F^-1)^32(0xFFFFFFFF)`.
/// When placed as the final 4 little-endian bytes of a message `M`,
/// `P = Crc32.hash(M) ^ trailer_xor_const` makes `Crc32.hash(M || P) == 0`.
pub const trailer_xor_const: u32 = 0x6DD9_0A9D;

/// Lookup table inverting 8 reflected CRC-32 shift steps from the top byte.
const rev_table: [256]u32 = blk: {
    @setEvalBranchQuota(4000);
    var table: [256]u32 = undefined;
    for (&table, 0..) |*entry, i| {
        var s: u32 = @as(u32, @intCast(i)) << 24;
        for (0..8) |_| {
            if ((s & 0x8000_0000) != 0) {
                s = ((s ^ crc32_poly_reflected) << 1) | 1;
            } else {
                s = s << 1;
            }
        }
        entry.* = s;
    }
    break :blk table;
};

/// Invert one reflected IEEE 802.3 CRC-32 byte step:
/// given `next = F^8(prev ^ byte)`, returns `prev = (F^-1)^8(next) ^ byte`.
pub inline fn reverseStepByte(state: u32, byte: u8) u32 {
    return (state << 8) ^ rev_table[@as(u8, @intCast(state >> 24))] ^ @as(u32, byte);
}

/// General O(N) reverse-GF(2) solver for the compensating 32-bit LE word `P`
/// at `crc_offset` (`0 <= crc_offset <= img.len - 4`) such that
/// `std.hash.Crc32.hash(img_with_P) == 0x00000000`.
pub fn solveCompensatingCrc32General(img: []const u8, crc_offset: usize) u32 {
    std.debug.assert(img.len >= 4);
    std.debug.assert(crc_offset + 4 <= img.len);

    // Internal CRC state immediately before `crc_offset`.
    const s_pre: u32 = std.hash.Crc32.hash(img[0..crc_offset]) ^ 0xFFFF_FFFF;

    // Reverse backwards from desired final internal state (0xFFFFFFFF -> xorOut = 0)
    // over the suffix bytes after the 4-byte CRC slot.
    var s_target: u32 = 0xFFFF_FFFF;
    var i: usize = img.len;
    while (i > crc_offset + 4) {
        i -= 1;
        s_target = reverseStepByte(s_target, img[i]);
    }

    // Invert 32 zero-bits (F^-32) across the 4-byte CRC slot.
    inline for (0..4) |_| {
        s_target = reverseStepByte(s_target, 0);
    }

    return s_pre ^ s_target;
}

/// Solve for the compensating 32-bit LE word `P` at `crc_offset` so that
/// `std.hash.Crc32.hash(img) == 0x00000000`. Uses the O(N) trailer fast path
/// when `crc_offset == img.len - 4`, and the general reverse solver otherwise.
pub fn solveCompensatingCrc32(img: []const u8, crc_offset: usize) u32 {
    std.debug.assert(img.len >= 4);
    std.debug.assert(crc_offset + 4 <= img.len);

    if (crc_offset == img.len - 4) {
        return std.hash.Crc32.hash(img[0 .. img.len - 4]) ^ trailer_xor_const;
    }
    return solveCompensatingCrc32General(img, crc_offset);
}

pub const PatchResult = struct {
    fw_length: u32,
    crc_word: u32,
    length_lma: u64,
    crc_lma: u64,
};

pub const PatchOptions = struct {
    flash_base: u64 = 0x0000_0000,
    flash_size: u64 = 0x0018_0000,
    length_symbol: []const u8 = "__fw_length",
    crc_symbol: []const u8 = "__fw_crc32",
    meta_section: []const u8 = ".fw_meta",
};

pub const PatchError = error{
    InvalidElf,
    UnsupportedElfClass,
    UnsupportedElfEndian,
    MissingSymtab,
    MissingStrtab,
    MissingFwLengthSymbol,
    MissingFwCrcSymbol,
    InvalidSymbolAlignment,
    OverlappingMetadataSymbols,
    SymbolNotInLoadSegment,
    NoFlashLoadSegments,
    FlashOverflow,
    OverlappingFlashSegments,
    InvalidImageBounds,
    CrcSelfCheckFailed,
} || Allocator.Error;

/// Write `fw_length` and compensating `crc_word` into a reconstructed flat
/// flash image buffer and self-verify that `Crc32.hash(img) == 0`.
pub fn patchImageBuffer(
    img: []u8,
    len_offset: usize,
    crc_offset: usize,
) error{ InvalidImageBounds, OverlappingMetadataSymbols, CrcSelfCheckFailed }!struct { fw_length: u32, crc_word: u32 } {
    if (img.len < 8 or img.len > std.math.maxInt(u32)) return error.InvalidImageBounds;
    if (len_offset + 4 > img.len or crc_offset + 4 > img.len) return error.InvalidImageBounds;
    if (len_offset < crc_offset + 4 and crc_offset < len_offset + 4) {
        return error.OverlappingMetadataSymbols;
    }

    const fw_length: u32 = @intCast(img.len);
    mem.writeInt(u32, img[len_offset..][0..4], fw_length, .little);

    const crc_word = solveCompensatingCrc32(img, crc_offset);
    mem.writeInt(u32, img[crc_offset..][0..4], crc_word, .little);

    if (std.hash.Crc32.hash(img) != 0) {
        return error.CrcSelfCheckFailed;
    }

    return .{
        .fw_length = fw_length,
        .crc_word = crc_word,
    };
}

const SymbolLocation = struct {
    lma: u64,
    file_off: usize,
};

const FlashSegment = struct {
    p_paddr: u64,
    p_vaddr: u64,
    p_offset: usize,
    p_filesz: usize,
};

const MetaAddresses = struct {
    len_vma: u64,
    crc_vma: u64,
};

fn findMetaSectionAddresses(
    hdr: *const elf.Header,
    elf_bytes: []const u8,
    meta_section_name: []const u8,
) PatchError!MetaAddresses {
    var shstrtab_sh: ?elf.Elf64_Shdr = null;
    var sh_iter = hdr.iterateSectionHeadersBuffer(elf_bytes);
    var idx: u32 = 0;
    while (sh_iter.next() catch return error.InvalidElf) |sh| : (idx += 1) {
        if (idx == hdr.shstrndx) {
            shstrtab_sh = sh;
            break;
        }
    }
    const shstrtab = shstrtab_sh orelse return error.MissingSymtab;
    if (shstrtab.sh_type != elf.SHT_STRTAB) return error.MissingSymtab;
    if (shstrtab.sh_offset + shstrtab.sh_size > elf_bytes.len) return error.InvalidElf;
    const shstrtab_bytes = elf_bytes[@intCast(shstrtab.sh_offset)..][0..@intCast(shstrtab.sh_size)];

    var sh_iter2 = hdr.iterateSectionHeadersBuffer(elf_bytes);
    while (sh_iter2.next() catch return error.InvalidElf) |sh| {
        if (sh.sh_type != elf.SHT_PROGBITS) continue;
        if (sh.sh_name >= shstrtab_bytes.len) continue;
        const name = mem.sliceTo(shstrtab_bytes[sh.sh_name..], 0);
        if (mem.eql(u8, name, meta_section_name)) {
            if (sh.sh_size < 8) return error.InvalidImageBounds;
            return .{
                .len_vma = sh.sh_addr,
                .crc_vma = sh.sh_addr + 4,
            };
        }
    }
    return error.MissingSymtab;
}

fn findSymbolAddresses(
    hdr: *const elf.Header,
    elf_bytes: []const u8,
    length_name: []const u8,
    crc_name: []const u8,
    meta_section_name: []const u8,
) PatchError!MetaAddresses {
    var sh_iter = hdr.iterateSectionHeadersBuffer(elf_bytes);
    var symtab_sh: ?elf.Elf64_Shdr = null;
    while (sh_iter.next() catch return error.InvalidElf) |sh| {
        if (sh.sh_type == elf.SHT_SYMTAB) {
            symtab_sh = sh;
            break;
        }
    }
    // Stripped ELFs (e.g. Zig ReleaseSmall) omit SHT_SYMTAB; fall back to the
    // .fw_meta section header where __fw_length is at +0 and __fw_crc32 at +4.
    const symtab = symtab_sh orelse return findMetaSectionAddresses(hdr, elf_bytes, meta_section_name);
    if (symtab.sh_entsize < @sizeOf(elf.Elf32_Sym)) return error.InvalidElf;
    if (symtab.sh_offset + symtab.sh_size > elf_bytes.len) return error.InvalidElf;

    // Locate the linked string table (sh_link).
    var strtab_sh: ?elf.Elf64_Shdr = null;
    var sh_iter2 = hdr.iterateSectionHeadersBuffer(elf_bytes);
    var idx: u32 = 0;
    while (sh_iter2.next() catch return error.InvalidElf) |sh| : (idx += 1) {
        if (idx == symtab.sh_link) {
            strtab_sh = sh;
            break;
        }
    }
    const strtab = strtab_sh orelse return error.MissingStrtab;
    if (strtab.sh_type != elf.SHT_STRTAB) return error.MissingStrtab;
    if (strtab.sh_offset + strtab.sh_size > elf_bytes.len) return error.InvalidElf;

    const strtab_bytes = elf_bytes[@intCast(strtab.sh_offset)..][0..@intCast(strtab.sh_size)];

    var len_vma: ?u64 = null;
    var crc_vma: ?u64 = null;

    var off: u64 = 0;
    while (off + symtab.sh_entsize <= symtab.sh_size) : (off += symtab.sh_entsize) {
        const entry_off: usize = @intCast(symtab.sh_offset + off);
        const sym = mem.bytesToValue(elf.Elf32_Sym, elf_bytes[entry_off..][0..@sizeOf(elf.Elf32_Sym)]);
        if (sym.st_shndx == elf.SHN_UNDEF) continue;
        if (sym.st_name >= strtab_bytes.len) continue;

        const name = mem.sliceTo(strtab_bytes[sym.st_name..], 0);
        if (mem.eql(u8, name, length_name)) {
            len_vma = sym.st_value;
        } else if (mem.eql(u8, name, crc_name)) {
            crc_vma = sym.st_value;
        }
    }

    return .{
        .len_vma = len_vma orelse return error.MissingFwLengthSymbol,
        .crc_vma = crc_vma orelse return error.MissingFwCrcSymbol,
    };
}

/// Parse a 32-bit little-endian ELF image in memory, solve for `__fw_length`
/// and `__fw_crc32`, self-verify CRC-32 == 0, and patch both words in place.
pub fn patchElfInPlace(
    allocator: Allocator,
    elf_bytes: []u8,
    options: PatchOptions,
) PatchError!PatchResult {
    var reader = Io.Reader.fixed(elf_bytes);
    const hdr = elf.Header.read(&reader) catch return error.InvalidElf;
    if (hdr.is_64) return error.UnsupportedElfClass;
    if (hdr.endian != .little) return error.UnsupportedElfEndian;

    const syms = try findSymbolAddresses(
        &hdr,
        elf_bytes,
        options.length_symbol,
        options.crc_symbol,
        options.meta_section,
    );
    if ((syms.len_vma & 3) != 0 or (syms.crc_vma & 3) != 0) {
        return error.InvalidSymbolAlignment;
    }

    const flash_end_limit = options.flash_base + options.flash_size;

    var segments: std.ArrayList(FlashSegment) = .empty;
    defer segments.deinit(allocator);

    var len_loc: ?SymbolLocation = null;
    var crc_loc: ?SymbolLocation = null;
    var raw_image_end: u64 = options.flash_base;

    var ph_iter = hdr.iterateProgramHeadersBuffer(elf_bytes);
    while (ph_iter.next() catch return error.InvalidElf) |ph| {
        if (ph.p_type != elf.PT_LOAD or ph.p_filesz == 0) continue;

        if (ph.p_offset + ph.p_filesz > elf_bytes.len) return error.InvalidElf;

        // Check if either metadata symbol lives in this PT_LOAD segment (by VMA).
        if (syms.len_vma >= ph.p_vaddr and syms.len_vma + 4 <= ph.p_vaddr + ph.p_filesz) {
            const delta = syms.len_vma - ph.p_vaddr;
            len_loc = .{
                .lma = ph.p_paddr + delta,
                .file_off = @intCast(ph.p_offset + delta),
            };
        }
        if (syms.crc_vma >= ph.p_vaddr and syms.crc_vma + 4 <= ph.p_vaddr + ph.p_filesz) {
            const delta = syms.crc_vma - ph.p_vaddr;
            crc_loc = .{
                .lma = ph.p_paddr + delta,
                .file_off = @intCast(ph.p_offset + delta),
            };
        }

        // Include segments whose load address (LMA / p_paddr) resides in flash.
        if (ph.p_paddr >= options.flash_base and ph.p_paddr < flash_end_limit) {
            const seg_end = ph.p_paddr + ph.p_filesz;
            if (seg_end > flash_end_limit) return error.FlashOverflow;
            if (seg_end > raw_image_end) raw_image_end = seg_end;

            try segments.append(allocator, .{
                .p_paddr = ph.p_paddr,
                .p_vaddr = ph.p_vaddr,
                .p_offset = @intCast(ph.p_offset),
                .p_filesz = @intCast(ph.p_filesz),
            });
        }
    }

    if (segments.items.len == 0) return error.NoFlashLoadSegments;

    const length_loc = len_loc orelse return error.SymbolNotInLoadSegment;
    const crc32_loc = crc_loc orelse return error.SymbolNotInLoadSegment;

    const image_end = mem.alignForward(u64, raw_image_end, 4);
    if (image_end > flash_end_limit) return error.FlashOverflow;

    const fw_len_u64 = image_end - options.flash_base;
    if (fw_len_u64 < 8 or fw_len_u64 > options.flash_size) return error.InvalidImageBounds;
    if (length_loc.lma < options.flash_base or length_loc.lma + 4 > image_end) return error.InvalidImageBounds;
    if (crc32_loc.lma < options.flash_base or crc32_loc.lma + 4 > image_end) return error.InvalidImageBounds;

    // Sort flash segments by LMA and verify none overlap.
    mem.sort(FlashSegment, segments.items, {}, struct {
        fn lessThan(_: void, a: FlashSegment, b: FlashSegment) bool {
            return a.p_paddr < b.p_paddr;
        }
    }.lessThan);

    for (segments.items, 0..) |seg, i| {
        if (i > 0) {
            const prev = segments.items[i - 1];
            if (seg.p_paddr < prev.p_paddr + prev.p_filesz) {
                return error.OverlappingFlashSegments;
            }
        }
    }

    // Reconstruct the contiguous flat flash image (gaps filled with erased flash 0xFF).
    const flat_img = try allocator.alloc(u8, @intCast(fw_len_u64));
    defer allocator.free(flat_img);
    @memset(flat_img, 0xFF);

    for (segments.items) |seg| {
        const dst_off: usize = @intCast(seg.p_paddr - options.flash_base);
        @memcpy(flat_img[dst_off..][0..seg.p_filesz], elf_bytes[seg.p_offset..][0..seg.p_filesz]);
    }

    const len_off: usize = @intCast(length_loc.lma - options.flash_base);
    const crc_off: usize = @intCast(crc32_loc.lma - options.flash_base);

    const patched = try patchImageBuffer(flat_img, len_off, crc_off);

    // Patch both 32-bit LE words into the ELF file buffer.
    mem.writeInt(u32, elf_bytes[length_loc.file_off..][0..4], patched.fw_length, .little);
    mem.writeInt(u32, elf_bytes[crc32_loc.file_off..][0..4], patched.crc_word, .little);

    return .{
        .fw_length = patched.fw_length,
        .crc_word = patched.crc_word,
        .length_lma = length_loc.lma,
        .crc_lma = crc32_loc.lma,
    };
}

fn parseUintArg(str: []const u8) !u64 {
    return std.fmt.parseInt(u64, str, 0);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var input_path: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var options: PatchOptions = .{};

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (mem.eql(u8, arg, "--flash-base")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            options.flash_base = try parseUintArg(args[i]);
        } else if (mem.eql(u8, arg, "--flash-size")) {
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            options.flash_size = try parseUintArg(args[i]);
        } else if (input_path == null) {
            input_path = arg;
        } else if (output_path == null) {
            output_path = arg;
        } else {
            return error.InvalidArguments;
        }
    }

    const in_path = input_path orelse {
        std.log.err("usage: patch_fw_crc <input.elf> <output.elf> [--flash-base ADDR] [--flash-size SIZE]", .{});
        return error.InvalidArguments;
    };
    const out_path = output_path orelse {
        std.log.err("usage: patch_fw_crc <input.elf> <output.elf> [--flash-base ADDR] [--flash-size SIZE]", .{});
        return error.InvalidArguments;
    };

    const max_elf_bytes = 64 * 1024 * 1024;
    const elf_bytes = try Io.Dir.cwd().readFileAlloc(
        init.io,
        in_path,
        allocator,
        .limited(max_elf_bytes),
    );
    defer allocator.free(elf_bytes);

    _ = patchElfInPlace(allocator, elf_bytes, options) catch |err| {
        std.log.err("patch_fw_crc failed for '{s}': {s}", .{ in_path, @errorName(err) });
        return err;
    };

    try Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = out_path,
        .data = elf_bytes,
    });
}

// ============================================================================
// Host Unit Tests
// ============================================================================

const testing = std.testing;

fn forwardStepByte(state: u32, byte: u8) u32 {
    var s = state ^ @as(u32, byte);
    for (0..8) |_| {
        if ((s & 1) != 0) {
            s = (s >> 1) ^ crc32_poly_reflected;
        } else {
            s = s >> 1;
        }
    }
    return s;
}

test "reverseStepByte is exact inverse of forward IEEE 802.3 CRC-32 byte step" {
    const test_states = [_]u32{
        0x0000_0000,
        0xFFFF_FFFF,
        0x1234_5678,
        0x8000_0001,
        0xDEAD_BEEF,
        0xEDB8_8320,
    };

    for (test_states) |initial| {
        for (0..256) |b| {
            const byte: u8 = @intCast(b);
            const next = forwardStepByte(initial, byte);
            const recovered = reverseStepByte(next, byte);
            try testing.expectEqual(initial, recovered);
        }
    }
}

test "trailer compensating CRC-32 yields 0x00000000 and matches general solver" {
    const sizes = [_]usize{ 4, 8, 12, 17, 64, 257, 4096 };
    var prng = std.Random.DefaultPrng.init(0x5A17_C0DE);
    const rng = prng.random();

    for (sizes) |size| {
        const buf = try testing.allocator.alloc(u8, size);
        defer testing.allocator.free(buf);
        rng.bytes(buf);

        const crc_off = size - 4;
        const p_fast = solveCompensatingCrc32(buf, crc_off);
        const p_general = solveCompensatingCrc32General(buf, crc_off);
        try testing.expectEqual(p_fast, p_general);

        mem.writeInt(u32, buf[crc_off..][0..4], p_fast, .little);
        try testing.expectEqual(@as(u32, 0), std.hash.Crc32.hash(buf));
    }
}

test "fixed header compensating CRC-32 at 0x410/0x414 yields 0x00000000 and detects any bit flip" {
    var img: [2048]u8 = undefined;
    @memset(&img, 0xFF);

    var prng = std.Random.DefaultPrng.init(0xCAFE_BABE);
    const rng = prng.random();
    // Populate .interrupts (0..0x400), .flash_config (0x400..0x410), and .text (0x440..2048).
    rng.bytes(img[0..0x400]);
    rng.bytes(img[0x400..0x410]);
    rng.bytes(img[0x440..]);

    const res = try patchImageBuffer(&img, 0x410, 0x414);
    try testing.expectEqual(@as(u32, img.len), res.fw_length);
    try testing.expectEqual(@as(u32, img.len), mem.readInt(u32, img[0x410..][0..4], .little));
    try testing.expectEqual(res.crc_word, mem.readInt(u32, img[0x414..][0..4], .little));
    try testing.expectEqual(@as(u32, 0), std.hash.Crc32.hash(&img));

    // Flipping any bit in vectors, length field, CRC field, gap fill, or text must fail CRC.
    const probe_offsets = [_]usize{ 0, 0x3FF, 0x400, 0x410, 0x413, 0x414, 0x417, 0x420, 0x440, img.len - 1 };
    for (probe_offsets) |off| {
        img[off] ^= 0x01;
        try testing.expect(std.hash.Crc32.hash(&img) != 0);
        img[off] ^= 0x01;
    }
    try testing.expectEqual(@as(u32, 0), std.hash.Crc32.hash(&img));
}

test "general solver works at start, unaligned middle, and end offsets" {
    var img: [137]u8 = undefined;
    for (&img, 0..) |*b, i| {
        b.* = @truncate(i *% 37 +% 13);
    }

    const offsets = [_]usize{ 0, 1, 3, 4, 65, 132, 133 };
    for (offsets) |off| {
        var copy = img;
        const p = solveCompensatingCrc32(&copy, off);
        mem.writeInt(u32, copy[off..][0..4], p, .little);
        try testing.expectEqual(@as(u32, 0), std.hash.Crc32.hash(&copy));
    }
}

/// Build a minimal valid 32-bit little-endian ELF with two PT_LOAD segments
/// (flash code + .data with SRAM VMA and flash LMA) to test `patchElfInPlace`.
fn buildSyntheticElf(
    allocator: Allocator,
    seg0_bytes: []const u8,
    seg1_vma: u32,
    seg1_lma: u32,
    seg1_bytes: []const u8,
    len_vma: u32,
    crc_vma: u32,
) ![]u8 {
    // Layout:
    //   0x000: Elf32_Ehdr (52)
    //   0x034: 2 * Elf32_Phdr (64)
    //   0x100: seg0 payload
    //   seg1_off (aligned 4): seg1 payload
    //   strtab_off: "\x00__fw_length\x00__fw_crc32\x00"
    //   symtab_off (aligned 4): 3 * Elf32_Sym (null, __fw_length, __fw_crc32)
    //   shdr_off (aligned 4): 3 * Elf32_Shdr (null, .strtab, .symtab)
    const strtab = "\x00__fw_length\x00__fw_crc32\x00";
    const seg0_off: usize = 0x100;
    const seg1_off: usize = mem.alignForward(usize, seg0_off + seg0_bytes.len, 4);
    const strtab_off: usize = mem.alignForward(usize, seg1_off + seg1_bytes.len, 4);
    const symtab_off: usize = mem.alignForward(usize, strtab_off + strtab.len, 4);
    const symtab_size: usize = 3 * @sizeOf(elf.Elf32_Sym);
    const shdr_off: usize = mem.alignForward(usize, symtab_off + symtab_size, 4);
    const total_size: usize = shdr_off + 3 * @sizeOf(elf.Elf32_Shdr);

    const buf = try allocator.alloc(u8, total_size);
    @memset(buf, 0);

    var ehdr = mem.zeroes(elf.Elf32_Ehdr);
    @memcpy(ehdr.e_ident[0..4], elf.MAGIC);
    ehdr.e_ident[elf.EI.CLASS] = elf.ELFCLASS32;
    ehdr.e_ident[elf.EI.DATA] = elf.ELFDATA2LSB;
    ehdr.e_ident[elf.EI.VERSION] = 1;
    ehdr.e_type = .EXEC;
    ehdr.e_machine = .ARM;
    ehdr.e_version = 1;
    ehdr.e_phoff = @sizeOf(elf.Elf32_Ehdr);
    ehdr.e_shoff = @intCast(shdr_off);
    ehdr.e_ehsize = @sizeOf(elf.Elf32_Ehdr);
    ehdr.e_phentsize = @sizeOf(elf.Elf32_Phdr);
    ehdr.e_phnum = 2;
    ehdr.e_shentsize = @sizeOf(elf.Elf32_Shdr);
    ehdr.e_shnum = 3;
    ehdr.e_shstrndx = 1;
    @memcpy(buf[0..@sizeOf(elf.Elf32_Ehdr)], mem.asBytes(&ehdr));

    const ph0: elf.Elf32_Phdr = .{
        .p_type = elf.PT_LOAD,
        .p_offset = @intCast(seg0_off),
        .p_vaddr = 0x0000_0000,
        .p_paddr = 0x0000_0000,
        .p_filesz = @intCast(seg0_bytes.len),
        .p_memsz = @intCast(seg0_bytes.len),
        .p_flags = elf.PF_R | elf.PF_X,
        .p_align = 4,
    };
    const ph1: elf.Elf32_Phdr = .{
        .p_type = elf.PT_LOAD,
        .p_offset = @intCast(seg1_off),
        .p_vaddr = seg1_vma,
        .p_paddr = seg1_lma,
        .p_filesz = @intCast(seg1_bytes.len),
        .p_memsz = @intCast(seg1_bytes.len),
        .p_flags = elf.PF_R | elf.PF_W,
        .p_align = 4,
    };
    @memcpy(buf[ehdr.e_phoff..][0..@sizeOf(elf.Elf32_Phdr)], mem.asBytes(&ph0));
    @memcpy(buf[ehdr.e_phoff + @sizeOf(elf.Elf32_Phdr) ..][0..@sizeOf(elf.Elf32_Phdr)], mem.asBytes(&ph1));

    @memcpy(buf[seg0_off..][0..seg0_bytes.len], seg0_bytes);
    @memcpy(buf[seg1_off..][0..seg1_bytes.len], seg1_bytes);
    @memcpy(buf[strtab_off..][0..strtab.len], strtab);

    const syms = [3]elf.Elf32_Sym{
        mem.zeroes(elf.Elf32_Sym),
        .{
            .st_name = 1, // "__fw_length"
            .st_value = len_vma,
            .st_size = 4,
            .st_info = (@as(u8, elf.STB_GLOBAL) << 4) | elf.STT_OBJECT,
            .st_other = 0,
            .st_shndx = 1,
        },
        .{
            .st_name = 13, // "__fw_crc32"
            .st_value = crc_vma,
            .st_size = 4,
            .st_info = (@as(u8, elf.STB_GLOBAL) << 4) | elf.STT_OBJECT,
            .st_other = 0,
            .st_shndx = 1,
        },
    };
    @memcpy(buf[symtab_off..][0..symtab_size], mem.sliceAsBytes(&syms));

    const shdrs = [3]elf.Elf32_Shdr{
        mem.zeroes(elf.Elf32_Shdr),
        .{
            .sh_name = 0,
            .sh_type = elf.SHT_STRTAB,
            .sh_flags = 0,
            .sh_addr = 0,
            .sh_offset = @intCast(strtab_off),
            .sh_size = strtab.len,
            .sh_link = 0,
            .sh_info = 0,
            .sh_addralign = 1,
            .sh_entsize = 0,
        },
        .{
            .sh_name = 0,
            .sh_type = elf.SHT_SYMTAB,
            .sh_flags = 0,
            .sh_addr = 0,
            .sh_offset = @intCast(symtab_off),
            .sh_size = symtab_size,
            .sh_link = 1,
            .sh_info = 1,
            .sh_addralign = 4,
            .sh_entsize = @sizeOf(elf.Elf32_Sym),
        },
    };
    @memcpy(buf[shdr_off..][0..@sizeOf(@TypeOf(shdrs))], mem.sliceAsBytes(&shdrs));

    return buf;
}

test "patchElfInPlace patches header metadata across flash code, 0xFF gap, and .data LMA" {
    var seg0: [0x480]u8 = undefined;
    for (&seg0, 0..) |*b, i| b.* = @truncate(i ^ 0xA5);
    @memset(seg0[0x410..0x418], 0xFF);

    var seg1 = [_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 };
    // Leave a 16-byte gap (0x480..0x490) between seg0 and seg1 LMA.
    const elf_buf = try buildSyntheticElf(testing.allocator, &seg0, 0x1FFE_0000, 0x0000_0490, &seg1, 0x410, 0x414);
    defer testing.allocator.free(elf_buf);

    const res = try patchElfInPlace(testing.allocator, elf_buf, .{});
    try testing.expectEqual(@as(u32, 0x498), res.fw_length);
    try testing.expectEqual(@as(u64, 0x410), res.length_lma);
    try testing.expectEqual(@as(u64, 0x414), res.crc_lma);

    // Reconstruct the flat image externally from the patched ELF and verify CRC-32 == 0.
    var flat: [0x498]u8 = undefined;
    @memset(&flat, 0xFF);
    @memcpy(flat[0..seg0.len], elf_buf[0x100..][0..seg0.len]);
    const seg1_off = mem.alignForward(usize, 0x100 + seg0.len, 4);
    @memcpy(flat[0x490..0x498], elf_buf[seg1_off..][0..seg1.len]);

    try testing.expectEqual(@as(u32, 0x498), mem.readInt(u32, flat[0x410..][0..4], .little));
    try testing.expectEqual(res.crc_word, mem.readInt(u32, flat[0x414..][0..4], .little));
    try testing.expectEqual(@as(u32, 0), std.hash.Crc32.hash(&flat));
}

test "patchElfInPlace patches trailer metadata after .data LMA" {
    var seg0: [0x100]u8 = undefined;
    for (&seg0, 0..) |*b, i| b.* = @truncate(i +% 7);

    // Trailer segment at flash LMA 0x100 containing __fw_length (0x100) and __fw_crc32 (0x104).
    var trailer = [_]u8{0xFF} ** 8;
    const elf_buf = try buildSyntheticElf(testing.allocator, &seg0, 0x0000_0100, 0x0000_0100, &trailer, 0x100, 0x104);
    defer testing.allocator.free(elf_buf);

    const res = try patchElfInPlace(testing.allocator, elf_buf, .{});
    try testing.expectEqual(@as(u32, 0x108), res.fw_length);

    var flat: [0x108]u8 = undefined;
    @memcpy(flat[0..0x100], elf_buf[0x100..][0..0x100]);
    @memcpy(flat[0x100..0x108], elf_buf[0x200..][0..0x08]);
    try testing.expectEqual(@as(u32, 0), std.hash.Crc32.hash(&flat));
}

test "patchElfInPlace falls back to .fw_meta section header on stripped ELF" {
    var payload: [0x480]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 11 +% 5);
    @memset(payload[0x410..0x440], 0xFF);

    const shstrtab = "\x00.shstrtab\x00.fw_meta\x00";
    const seg_off: usize = 0x100;
    const shstrtab_off: usize = mem.alignForward(usize, seg_off + payload.len, 4);
    const shdr_off: usize = mem.alignForward(usize, shstrtab_off + shstrtab.len, 4);
    const total_size: usize = shdr_off + 3 * @sizeOf(elf.Elf32_Shdr);

    const buf = try testing.allocator.alloc(u8, total_size);
    defer testing.allocator.free(buf);
    @memset(buf, 0);

    var ehdr = mem.zeroes(elf.Elf32_Ehdr);
    @memcpy(ehdr.e_ident[0..4], elf.MAGIC);
    ehdr.e_ident[elf.EI.CLASS] = elf.ELFCLASS32;
    ehdr.e_ident[elf.EI.DATA] = elf.ELFDATA2LSB;
    ehdr.e_ident[elf.EI.VERSION] = 1;
    ehdr.e_type = .EXEC;
    ehdr.e_machine = .ARM;
    ehdr.e_version = 1;
    ehdr.e_phoff = @sizeOf(elf.Elf32_Ehdr);
    ehdr.e_shoff = @intCast(shdr_off);
    ehdr.e_ehsize = @sizeOf(elf.Elf32_Ehdr);
    ehdr.e_phentsize = @sizeOf(elf.Elf32_Phdr);
    ehdr.e_phnum = 1;
    ehdr.e_shentsize = @sizeOf(elf.Elf32_Shdr);
    ehdr.e_shnum = 3;
    ehdr.e_shstrndx = 1;
    @memcpy(buf[0..@sizeOf(elf.Elf32_Ehdr)], mem.asBytes(&ehdr));

    const ph0: elf.Elf32_Phdr = .{
        .p_type = elf.PT_LOAD,
        .p_offset = @intCast(seg_off),
        .p_vaddr = 0x0000_0000,
        .p_paddr = 0x0000_0000,
        .p_filesz = @intCast(payload.len),
        .p_memsz = @intCast(payload.len),
        .p_flags = elf.PF_R | elf.PF_X,
        .p_align = 4,
    };
    @memcpy(buf[ehdr.e_phoff..][0..@sizeOf(elf.Elf32_Phdr)], mem.asBytes(&ph0));
    @memcpy(buf[seg_off..][0..payload.len], &payload);
    @memcpy(buf[shstrtab_off..][0..shstrtab.len], shstrtab);

    const shdrs = [3]elf.Elf32_Shdr{
        mem.zeroes(elf.Elf32_Shdr),
        .{
            .sh_name = 1, // ".shstrtab"
            .sh_type = elf.SHT_STRTAB,
            .sh_flags = 0,
            .sh_addr = 0,
            .sh_offset = @intCast(shstrtab_off),
            .sh_size = shstrtab.len,
            .sh_link = 0,
            .sh_info = 0,
            .sh_addralign = 1,
            .sh_entsize = 0,
        },
        .{
            .sh_name = 11, // ".fw_meta"
            .sh_type = elf.SHT_PROGBITS,
            .sh_flags = elf.SHF_ALLOC,
            .sh_addr = 0x0000_0410,
            .sh_offset = @intCast(seg_off + 0x410),
            .sh_size = 0x30,
            .sh_link = 0,
            .sh_info = 0,
            .sh_addralign = 4,
            .sh_entsize = 0,
        },
    };
    @memcpy(buf[shdr_off..][0..@sizeOf(@TypeOf(shdrs))], mem.sliceAsBytes(&shdrs));

    const res = try patchElfInPlace(testing.allocator, buf, .{});
    try testing.expectEqual(@as(u32, payload.len), res.fw_length);
    try testing.expectEqual(@as(u64, 0x410), res.length_lma);
    try testing.expectEqual(@as(u64, 0x414), res.crc_lma);
    try testing.expectEqual(@as(u32, 0), std.hash.Crc32.hash(buf[seg_off..][0..payload.len]));
}
