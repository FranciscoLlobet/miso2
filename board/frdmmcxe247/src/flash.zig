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

//! MCXE247 Internal Flash (FTFC) Driver.
//!
//! Wraps the NXP MCUXpresso FTFx flash driver and LMEM code-bus cache
//! maintenance (via `board/flash_shim.c`) for both Program Flash (PFlash,
//! 1.5 MB at `0x0000_0000`) and FlexNVM Data Flash (DFlash, up to 512 KB at
//! `0x1000_0000`).
//!
//! Hardware constraints on MCXE247 FTFC:
//! - Erase granularity: 4096 bytes (`sector_size`).
//! - Program granularity: 8-byte phrase (`write_unit_size`), ECC-protected.
//!   An already-programmed phrase must NOT be programmed again without first
//!   erasing its containing 4 KB sector.
//! - Erased byte value: `0xFF`.
//! - Flash command launch executes from RAM (`FTFx_DRIVER_IS_FLASH_RESIDENT=1`);
//!   interrupts are masked via `PRIMASK` inside `flash_shim.c` for the duration
//!   of each erase/program command to prevent vector/ISR RWW collisions.

const c = @import("c.zig").c;
const rtx = @import("cmsis_rtx");

pub const FlashError = error{
    not_initialized,
    invalid_argument,
    size_error,
    alignment_error,
    address_error,
    access_error,
    protection_violation,
    command_failure,
    erase_key_error,
    execute_only,
    ram_func_not_ready,
    command_not_supported,
    busy,
    mutex_error,
    flash_error,
};

pub const Region = enum {
    pflash,
    dflash,
};

pub const RegionBounds = struct {
    base: u32,
    size: u32,

    pub fn contains(self: RegionBounds, addr: u32, len: usize) bool {
        if (self.size == 0) return false;
        if (addr < self.base) return false;
        const offset: u64 = @as(u64, addr - self.base);
        const end: u64 = offset + @as(u64, len);
        return end <= @as(u64, self.size);
    }
};

// Mirrors NXP FTFx status codes from fsl_ftfx_controller.h (kStatusGroup_FLASH = 100).
const kStatusGroup_FLASH: i32 = @intCast(c.kStatusGroup_FLASH);

inline fn makeFtfxStatus(code: i32) i32 {
    return kStatusGroup_FLASH * 100 + code;
}

fn mapStatus(ret: i32) FlashError!void {
    if (ret == @as(i32, @intCast(c.kStatus_Success))) return;
    if (ret == @as(i32, @intCast(c.kStatus_InvalidArgument))) return FlashError.invalid_argument;
    if (ret == makeFtfxStatus(0)) return FlashError.size_error;
    if (ret == makeFtfxStatus(1)) return FlashError.alignment_error;
    if (ret == makeFtfxStatus(2)) return FlashError.address_error;
    if (ret == makeFtfxStatus(3)) return FlashError.access_error;
    if (ret == makeFtfxStatus(4)) return FlashError.protection_violation;
    if (ret == makeFtfxStatus(5)) return FlashError.command_failure;
    if (ret == makeFtfxStatus(7)) return FlashError.erase_key_error;
    if (ret == makeFtfxStatus(8)) return FlashError.execute_only;
    if (ret == makeFtfxStatus(9)) return FlashError.ram_func_not_ready;
    if (ret == makeFtfxStatus(15)) return FlashError.command_not_supported;
    if (ret == makeFtfxStatus(21)) return FlashError.busy;
    return FlashError.flash_error;
}

pub fn Flash(comptime name: []const u8) type {
    return struct {
        /// MCXE247 FTFC sector erase granularity (4 KB for both PFlash and FlexNVM).
        pub const sector_size: usize = 4096;
        /// MCXE247 FTFC phrase programming granularity (8 bytes, ECC-protected).
        pub const write_unit_size: usize = 8;
        /// Value of every byte in an erased flash sector.
        pub const erased_byte: u8 = 0xFF;

        pub const pflash_default_base: u32 = 0x0000_0000;
        pub const pflash_default_size: u32 = 0x0018_0000; // 1.5 MB (3 x 512 KB)
        pub const dflash_default_base: u32 = 0x1000_0000;
        pub const dflash_default_size: u32 = 0x0008_0000; // 512 KB (2 x 256 KB)

        const mutex_timeout_ticks: u32 = rtx.osWaitForever;

        pflash_bounds: RegionBounds,
        dflash_bounds: RegionBounds,
        dflash_available: bool,
        initialized: bool,

        mutex: rtx.StaticMutex(name ++ "_mtx"),

        pub fn default() @This() {
            return .{
                .pflash_bounds = .{
                    .base = pflash_default_base,
                    .size = pflash_default_size,
                },
                .dflash_bounds = .{
                    .base = dflash_default_base,
                    .size = 0,
                },
                .dflash_available = false,
                .initialized = false,
                .mutex = undefined,
            };
        }

        /// Initialize FTFx PFlash, FlexNVM (DFlash), and cache control structures.
        pub fn initialize(self: *@This()) !void {
            if (self.initialized) return;

            try self.mutex.new(rtx.mutex.osMutexPrioInherit);

            var pinfo: c.board_flash_region_info_t = .{
                .base = pflash_default_base,
                .total_size = pflash_default_size,
                .sector_size = sector_size,
                .available = false,
            };
            var dinfo: c.board_flash_region_info_t = .{
                .base = dflash_default_base,
                .total_size = 0,
                .sector_size = sector_size,
                .available = false,
            };

            try mapStatus(c.board_flash_init(&pinfo, &dinfo));

            if (pinfo.available) {
                self.pflash_bounds = .{
                    .base = pinfo.base,
                    .size = pinfo.total_size,
                };
            }
            if (dinfo.available) {
                self.dflash_bounds = .{
                    .base = dinfo.base,
                    .size = dinfo.total_size,
                };
                self.dflash_available = true;
            }

            self.initialized = true;
        }

        pub fn pflashRange(self: *const @This()) RegionBounds {
            return self.pflash_bounds;
        }

        pub fn dflashRange(self: *const @This()) RegionBounds {
            return self.dflash_bounds;
        }

        /// Classify a byte range `[addr, addr + len)` into PFlash or DFlash.
        pub fn classifyRange(self: *const @This(), addr: u32, len: usize) FlashError!Region {
            if (self.pflash_bounds.contains(addr, len)) return .pflash;
            if (self.dflash_available and self.dflash_bounds.contains(addr, len)) return .dflash;
            return FlashError.address_error;
        }

        /// Return true if `[addr, addr + len)` fits completely inside PFlash or DFlash.
        pub fn isRangeValid(self: *const @This(), addr: u32, len: usize) bool {
            if (len == 0) return false;
            return if (self.classifyRange(addr, len)) |_| true else |_| false;
        }

        fn lock(self: *@This()) FlashError!bool {
            if (c.osKernelGetState() != c.osKernelRunning) return false;
            self.mutex.acquire(mutex_timeout_ticks) catch return FlashError.mutex_error;
            return true;
        }

        fn unlock(self: *@This(), locked: bool) void {
            if (locked) {
                self.mutex.release() catch {};
            }
        }

        /// Erase a single 4 KB flash sector at `addr`.
        pub fn eraseSector(self: *@This(), addr: u32) FlashError!void {
            return self.eraseRange(addr, sector_size);
        }

        /// Erase `len` bytes starting at `addr` (both must be 4 KB sector-aligned).
        pub fn eraseRange(self: *@This(), addr: u32, len: usize) FlashError!void {
            if (!self.initialized) return FlashError.not_initialized;
            if (len == 0) return;
            if ((addr % sector_size) != 0 or (len % sector_size) != 0) {
                return FlashError.alignment_error;
            }

            const region = try self.classifyRange(addr, len);
            const len_u32: u32 = @intCast(len);

            const locked = try self.lock();
            defer self.unlock(locked);

            try mapStatus(c.board_flash_erase(region == .dflash, addr, len_u32));
        }

        /// Program `data` to flash at `addr`.
        /// Both `addr` and `data.len` must be aligned to `write_unit_size` (8 bytes).
        /// Target phrases must already be erased (`0xFF`).
        pub fn program(self: *@This(), addr: u32, data: []const u8) FlashError!void {
            if (!self.initialized) return FlashError.not_initialized;
            if (data.len == 0) return;
            if ((addr % write_unit_size) != 0 or (data.len % write_unit_size) != 0) {
                return FlashError.alignment_error;
            }

            const region = try self.classifyRange(addr, data.len);
            const len_u32: u32 = @intCast(data.len);

            const locked = try self.lock();
            defer self.unlock(locked);

            try mapStatus(c.board_flash_program(region == .dflash, addr, data.ptr, len_u32));
        }

        /// Read `buf.len` bytes from memory-mapped internal flash starting at `addr`.
        pub fn read(self: *@This(), addr: u32, buf: []u8) FlashError![]u8 {
            if (!self.initialized) return FlashError.not_initialized;
            if (buf.len == 0) return buf[0..0];

            _ = try self.classifyRange(addr, buf.len);

            // Use a C pointer so physical address 0x0000_0000 (start of PFlash)
            // does not trigger Zig's non-null pointer safety check.
            const src: [*c]const volatile u8 = @ptrFromInt(addr);
            for (buf, 0..) |*dst_byte, i| {
                dst_byte.* = src[i];
            }
            return buf;
        }

        /// Verify that `[addr, addr + len)` is erased at user margin level.
        pub fn verifyErase(self: *@This(), addr: u32, len: usize) FlashError!void {
            if (!self.initialized) return FlashError.not_initialized;
            if (len == 0) return;
            if ((addr % write_unit_size) != 0 or (len % write_unit_size) != 0) {
                return FlashError.alignment_error;
            }

            const region = try self.classifyRange(addr, len);
            const len_u32: u32 = @intCast(len);

            const locked = try self.lock();
            defer self.unlock(locked);

            try mapStatus(c.board_flash_verify_erase(region == .dflash, addr, len_u32));
        }

        /// Verify that flash at `[addr, addr + expected.len)` matches `expected` at user margin.
        pub fn verifyProgram(self: *@This(), addr: u32, expected: []const u8) FlashError!void {
            if (!self.initialized) return FlashError.not_initialized;
            if (expected.len == 0) return;
            if ((addr % 4) != 0 or (expected.len % 4) != 0) {
                return FlashError.alignment_error;
            }

            const region = try self.classifyRange(addr, expected.len);
            const len_u32: u32 = @intCast(expected.len);
            var fail_addr: u32 = 0;
            var fail_data: u32 = 0;

            const locked = try self.lock();
            defer self.unlock(locked);

            try mapStatus(c.board_flash_verify_program(
                region == .dflash,
                addr,
                expected.ptr,
                len_u32,
                &fail_addr,
                &fail_data,
            ));
        }
    };
}
