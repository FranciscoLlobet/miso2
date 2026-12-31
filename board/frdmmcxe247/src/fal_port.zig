// Copyright (c) 2023-2026 Francisco Llobet-Blandino and the "Miso Project".
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
// WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
// CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

//! MCXE247 FAL (Flash Abstraction Layer) Port for FlashDB.
//!
//! Exports the 6 `fal_*` C hooks required by FlashDB (`FDB_USING_FAL_MODE`)
//! backed directly by `board.dflash` (FlexNVM Data Flash at `0x1000_0000`).
//!
//! Memory layout note:
//! - MCXE247 FlexNVM has 512 KB total (`0x1000_0000..0x1007_FFFF`), or 448 KB
//!   (`0x1000_0000..0x1006_FFFF`) once partitioned for CSEc / Emulated EEPROM
//!   (`DEPART = 0x04`, reserving the top 64 KB as EEPROM backup).
//! - All FAL DFlash partitions are capped within the lower 448 KB CSEc-safe
//!   window so enabling CSEc later never moves or invalidates stored data.

const std = @import("std");
const flashdb = @import("flashdb");
const board = @import("board.zig");

const FlashDev = flashdb.FalFlashDev;
const RawPartition = flashdb.fal.RawPartition;

pub const dflash_dev_name = "dflash0";
pub const settings_part_name = "settings";

/// Upper DFlash limit preserving the top 64 KB (`0x1007_0000..0x1007_FFFF`)
/// for MCXE247 CSEc / Emulated EEPROM backup (`DEPART = 0x04`).
pub const csec_safe_dflash_size: usize = 448 * 1024;

/// `"settings"` KVDB partition: 32 KB (8 x 4 KB sectors) at `0x1000_0000..0x1000_7FFF`.
pub const settings_part_offset: usize = 0;
pub const settings_part_size: usize = 32 * 1024;

comptime {
    if (settings_part_offset % @TypeOf(board.dflash).sector_size != 0)
        @compileError("settings partition offset must be sector-aligned");
    if (settings_part_size % @TypeOf(board.dflash).sector_size != 0)
        @compileError("settings partition size must be a multiple of sector_size");
    if (settings_part_size < 2 * @TypeOf(board.dflash).sector_size)
        @compileError("FlashDB requires at least 2 sectors per partition");
    if (settings_part_offset + settings_part_size > csec_safe_dflash_size)
        @compileError("settings partition must fit within the 448 KB CSEc-safe DFlash window");
}

fn makeFlashDev(name: []const u8, addr: u32, len: usize) FlashDev {
    var dev: FlashDev = std.mem.zeroes(FlashDev);
    @memcpy(dev.name[0..name.len], name);
    dev.addr = addr;
    dev.len = len;
    dev.blk_size = @TypeOf(board.dflash).sector_size;
    dev.write_gran = @TypeOf(board.dflash).write_unit_size * 8;
    return dev;
}

fn makePartition(name: []const u8, flash_name: []const u8, offset: usize, len: usize) RawPartition {
    var part: RawPartition = std.mem.zeroes(RawPartition);
    part.magic_word = 0x4550_3130; // FAL_PART_MAGIC_WORD
    @memcpy(part.name[0..name.len], name);
    @memcpy(part.flash_name[0..flash_name.len], flash_name);
    part.offset = @intCast(offset);
    part.len = len;
    return part;
}

var dflash_dev: FlashDev = makeFlashDev(
    dflash_dev_name,
    @TypeOf(board.ftfc).dflash_default_base,
    csec_safe_dflash_size,
);

const partition_table = [_]RawPartition{
    makePartition(
        settings_part_name,
        dflash_dev_name,
        settings_part_offset,
        settings_part_size,
    ),
};

var fal_initialized: bool = false;

fn physicalAddr(part: *const RawPartition, rel_addr: u32, len: usize) ?u32 {
    if (part.offset < 0) return null;
    const part_off: u64 = @intCast(part.offset);
    const rel: u64 = rel_addr;
    const end_rel: u64 = rel + @as(u64, len);
    if (end_rel > part.len) return null;

    const phys: u64 = @as(u64, dflash_dev.addr) + part_off + rel;
    if (phys + @as(u64, len) > @as(u64, dflash_dev.addr) + @as(u64, dflash_dev.len)) {
        return null;
    }
    return @intCast(phys);
}

export fn fal_init() callconv(.c) c_int {
    if (!board.ftfc.isInitialized()) {
        board.ftfc.initialize() catch return -1;
    }
    if (!board.dflash.isAvailable()) {
        return -1;
    }

    const bounds = board.dflash.bounds();
    dflash_dev.addr = bounds.base;
    dflash_dev.len = @min(@as(usize, bounds.size), csec_safe_dflash_size);

    for (&partition_table) |*part| {
        const part_off: usize = @intCast(part.offset);
        if (part_off + part.len > dflash_dev.len) {
            return -1;
        }
    }

    fal_initialized = true;
    return @intCast(partition_table.len);
}

export fn fal_flash_device_find(name: [*c]const u8) callconv(.c) ?*const FlashDev {
    if (name == null) return null;
    if (std.mem.eql(u8, std.mem.span(name), dflash_dev_name)) {
        return &dflash_dev;
    }
    return null;
}

export fn fal_partition_find(name: [*c]const u8) callconv(.c) ?*const RawPartition {
    if (name == null) return null;
    const target = std.mem.span(name);
    for (&partition_table) |*part| {
        if (std.mem.eql(u8, std.mem.sliceTo(&part.name, 0), target)) {
            return part;
        }
    }
    return null;
}

export fn fal_partition_read(
    part: ?*const RawPartition,
    addr: u32,
    buf: [*c]u8,
    size: usize,
) callconv(.c) c_int {
    const p = part orelse return -1;
    if (size == 0) return 0;
    if (buf == null) return -1;
    if (!fal_initialized and fal_init() < 0) return -1;

    const phys = physicalAddr(p, addr, size) orelse return -1;
    _ = board.dflash.read(phys, buf[0..size]) catch return -1;
    return @intCast(size);
}

export fn fal_partition_write(
    part: ?*const RawPartition,
    addr: u32,
    buf: [*c]const u8,
    size: usize,
) callconv(.c) c_int {
    const p = part orelse return -1;
    if (size == 0) return 0;
    if (buf == null) return -1;
    if (!fal_initialized and fal_init() < 0) return -1;

    const phys = physicalAddr(p, addr, size) orelse return -1;
    board.dflash.program(phys, buf[0..size]) catch return -1;
    return @intCast(size);
}

export fn fal_partition_erase(
    part: ?*const RawPartition,
    addr: u32,
    size: usize,
) callconv(.c) c_int {
    const p = part orelse return -1;
    if (size == 0) return 0;
    if (!fal_initialized and fal_init() < 0) return -1;

    const sector_size = @TypeOf(board.dflash).sector_size;
    const aligned_start = (addr / @as(u32, @intCast(sector_size))) * @as(u32, @intCast(sector_size));
    const end_off = @as(usize, addr) + size;
    const aligned_end = ((end_off + sector_size - 1) / sector_size) * sector_size;
    const erase_len = aligned_end - @as(usize, aligned_start);

    const phys = physicalAddr(p, aligned_start, erase_len) orelse return -1;
    board.dflash.eraseRange(phys, erase_len) catch return -1;
    return @intCast(size);
}

/// Force-reference exported FAL symbols so the linker resolves `libflashdb.a`.
pub fn link() void {
    comptime {
        _ = &fal_init;
        _ = &fal_flash_device_find;
        _ = &fal_partition_find;
        _ = &fal_partition_read;
        _ = &fal_partition_write;
        _ = &fal_partition_erase;
    }
}
