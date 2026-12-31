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

//! MCXE247 Internal Flash (FTFC) Driver — Per-Section Architecture.
//!
//! Splits the FTFC peripheral into one shared hardware controller (`Ftfc`) plus
//! four strongly-typed, comptime-bound section sub-drivers:
//! - `PFlash`: Program Flash (`0x0000_0000`, 1.5 MB = 3 x 512 KB blocks)
//! - `DFlash`: FlexNVM Data Flash (`0x1000_0000`, 512 KB or 448 KB when EEPROM-partitioned)
//! - `FlexRam`: FlexRAM in Traditional RAM mode (`0x1400_0000`, 4 KB volatile SRAM)
//! - `Eeprom`: FlexRAM in Emulated EEPROM mode (`0x1400_0000`, 4 KB backed by 64 KB FlexNVM)
//!
//! All four sections share a single physical FTFC command state machine (`FSTAT`/
//! `FCCOBx`), so every sub-driver serializes access through the shared `Ftfc`
//! priority-inheriting RTOS mutex while exposing section-specific semantics,
//! bounds checks, and hardware constraints.
//!
//! Both `PFlash` and `DFlash` satisfy `partition.zig`'s `FlashBackend` contract
//! independently, preventing a DFlash partition table from touching PFlash (or
//! vice versa).
//!
//! Hardware constraints on MCXE247 FTFC:
//! - Erase granularity: 4096 bytes (`sector_size`).
//! - Phrase program granularity: 8 bytes (`write_unit_size`), ECC-protected.
//!   An already-programmed phrase must NOT be programmed again without first
//!   erasing its containing 4 KB sector.
//! - Section command granularity (`VerifyErase`, `ProgramSection`): 16 bytes
//!   (`section_align_size`).
//! - Program check granularity (`VerifyProgram`): 4 bytes (`verify_program_align_size`).
//! - Erased byte value: `0xFF`.
//! - Flash command launch executes from RAM (`FTFx_DRIVER_IS_FLASH_RESIDENT=1`);
//!   interrupts are masked via `PRIMASK` inside `board/flash_shim.c` for the
//!   duration of each FTFC command.

const c = @import("c.zig").c;
const rtx = @import("cmsis_rtx");

pub const FlashError = error{
    not_initialized,
    not_available,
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
    partition_status_failure,
    set_flexram_as_eeprom_error,
    recover_flexram_as_ram_error,
    set_flexram_as_ram_error,
    recover_flexram_as_eeprom_error,
    wrong_flexram_mode,
    command_not_supported,
    busy,
    mutex_error,
    flash_error,
};

pub const RegionBounds = struct {
    base: u32,
    size: u32,

    pub fn end(self: RegionBounds) u32 {
        return self.base +% self.size;
    }

    pub fn contains(self: RegionBounds, addr: u32, len: usize) bool {
        if (self.size == 0) return false;
        if (addr < self.base) return false;
        const offset: u64 = @as(u64, addr - self.base);
        const end_off: u64 = offset + @as(u64, len);
        return end_off <= @as(u64, self.size);
    }
};

pub const FlexRamMode = enum {
    unknown,
    ram,
    eeprom,
};

pub const VerifyMismatch = struct {
    address: u32,
    data: u32,
};

pub const EepromBrownoutStatus = enum(u8) {
    no_issue = 0x00,
    before_qw_maintenance = 0x01,
    before_qw = 0x02,
    during_normal_write = 0x04,
    _,
};

pub const EepromQuickWriteStatus = struct {
    brownout_status: EepromBrownoutStatus,
    records_require_maintenance: u16,
    sector_erase_count: u16,
};

pub const PFlashOptions = struct {
    /// Physical address below which PFlash erase/program commands are rejected
    /// with `FlashError.protection_violation` to prevent accidentally erasing
    /// the vector table (`0x0000_0000`), Flash Configuration Field (`0x0400`),
    /// and `.fw_meta` (`0x0410`). Set to `0` to disable this software guard.
    protected_prefix_end: u32 = 0x0000_1000,
};

/// MCXE247 FlexNVM partitioning codes (`SIM->FCFG1[DEPART]` and `[EEERAMSIZE]`).
pub const FlexNvmPartition = struct {
    /// 512 KB DFlash, 0 KB EEPROM backup (unpartitioned default).
    pub const depart_dflash_512k_eeprom_0k: u8 = 0x00;
    /// 448 KB DFlash, 64 KB EEPROM backup.
    pub const depart_dflash_448k_eeprom_64k: u8 = 0x04;
    /// 0 KB EEPROM in FlexRAM.
    pub const eeesize_0k: u8 = 0x00;
    /// 4 KB EEPROM in FlexRAM (full FlexRAM backed by 64 KB FlexNVM).
    pub const eeesize_4k: u8 = 0x02;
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
    if (ret == makeFtfxStatus(10)) return FlashError.partition_status_failure;
    if (ret == makeFtfxStatus(11)) return FlashError.set_flexram_as_eeprom_error;
    if (ret == makeFtfxStatus(12)) return FlashError.recover_flexram_as_ram_error;
    if (ret == makeFtfxStatus(13)) return FlashError.set_flexram_as_ram_error;
    if (ret == makeFtfxStatus(14)) return FlashError.recover_flexram_as_eeprom_error;
    if (ret == makeFtfxStatus(15)) return FlashError.command_not_supported;
    if (ret == makeFtfxStatus(21)) return FlashError.busy;
    return FlashError.flash_error;
}

inline fn readVolatileBytes(addr: u32, buf: []u8) []u8 {
    // Use a C pointer so physical address 0x0000_0000 (start of PFlash)
    // does not trigger Zig's non-null pointer safety check.
    const src: [*c]const volatile u8 = @ptrFromInt(addr);
    for (buf, 0..) |*dst_byte, i| {
        dst_byte.* = src[i];
    }
    return buf;
}

// ============================================================================
// Shared FTFC Hardware Controller
// ============================================================================

/// Shared MCXE247 FTFC flash controller owning initialization, queried section
/// bounds, and the priority-inheriting RTOS mutex shared by all section views.
pub fn Ftfc(comptime name: []const u8) type {
    return struct {
        /// MCXE247 FTFC sector erase granularity (4 KB for both PFlash and FlexNVM).
        pub const sector_size: usize = 4096;
        /// MCXE247 FTFC phrase programming granularity (8 bytes, ECC-protected).
        pub const write_unit_size: usize = 8;
        /// MCXE247 FTFC section command granularity (16 bytes for `VerifyErase` / `ProgramSection`).
        pub const section_align_size: usize = 16;
        /// MCXE247 FTFC program check command granularity (4 bytes for `VerifyProgram`).
        pub const verify_program_align_size: usize = 4;
        /// Value of every byte in an erased flash sector.
        pub const erased_byte: u8 = 0xFF;

        pub const pflash_default_base: u32 = 0x0000_0000;
        pub const pflash_default_size: u32 = 0x0018_0000; // 1.5 MB (3 x 512 KB)
        pub const dflash_default_base: u32 = 0x1000_0000;
        pub const dflash_default_size: u32 = 0x0008_0000; // 512 KB (2 x 256 KB)
        pub const flexram_default_base: u32 = 0x1400_0000;
        pub const flexram_default_size: u32 = 0x0000_1000; // 4 KB

        const mutex_timeout_ticks: u32 = rtx.osWaitForever;

        pflash_bounds: RegionBounds,
        pflash_available: bool,
        dflash_bounds: RegionBounds,
        dflash_available: bool,
        flexram_bounds: RegionBounds,
        flexram_available: bool,
        eeprom_bounds: RegionBounds,
        eeprom_available: bool,
        initialized: bool,

        mutex: rtx.StaticMutex(name ++ "_mtx"),

        pub fn default() @This() {
            return .{
                .pflash_bounds = .{
                    .base = pflash_default_base,
                    .size = pflash_default_size,
                },
                .pflash_available = false,
                .dflash_bounds = .{
                    .base = dflash_default_base,
                    .size = 0,
                },
                .dflash_available = false,
                .flexram_bounds = .{
                    .base = flexram_default_base,
                    .size = 0,
                },
                .flexram_available = false,
                .eeprom_bounds = .{
                    .base = flexram_default_base,
                    .size = 0,
                },
                .eeprom_available = false,
                .initialized = false,
                .mutex = undefined,
            };
        }

        /// Initialize FTFC PFlash, FlexNVM (DFlash & EEPROM status), FlexRAM,
        /// and MSCM flash cache control structures.
        pub fn initialize(self: *@This()) !void {
            if (self.initialized) return;

            try self.mutex.new(rtx.mutex.osMutexPrioInherit);

            var info: c.board_ftfc_info_t = .{
                .pflash = .{
                    .base = pflash_default_base,
                    .total_size = pflash_default_size,
                    .sector_size = sector_size,
                    .available = false,
                },
                .dflash = .{
                    .base = dflash_default_base,
                    .total_size = 0,
                    .sector_size = sector_size,
                    .available = false,
                },
                .flexram = .{
                    .base = flexram_default_base,
                    .total_size = 0,
                    .available = false,
                },
                .eeprom = .{
                    .base = flexram_default_base,
                    .total_size = 0,
                    .available = false,
                },
            };

            try mapStatus(c.board_ftfc_init(&info));

            if (info.pflash.available) {
                self.pflash_bounds = .{
                    .base = info.pflash.base,
                    .size = info.pflash.total_size,
                };
                self.pflash_available = true;
            }
            if (info.dflash.available) {
                self.dflash_bounds = .{
                    .base = info.dflash.base,
                    .size = info.dflash.total_size,
                };
                self.dflash_available = true;
            }
            if (info.flexram.available) {
                self.flexram_bounds = .{
                    .base = info.flexram.base,
                    .size = info.flexram.total_size,
                };
                self.flexram_available = true;
            }
            if (info.eeprom.available) {
                self.eeprom_bounds = .{
                    .base = info.eeprom.base,
                    .size = info.eeprom.total_size,
                };
                self.eeprom_available = true;
            }

            self.initialized = true;
        }

        pub fn isInitialized(self: *const @This()) bool {
            return self.initialized;
        }

        pub fn pflashRange(self: *const @This()) RegionBounds {
            return self.pflash_bounds;
        }

        pub fn dflashRange(self: *const @This()) RegionBounds {
            return self.dflash_bounds;
        }

        pub fn flexramRange(self: *const @This()) RegionBounds {
            return self.flexram_bounds;
        }

        pub fn eepromRange(self: *const @This()) RegionBounds {
            return self.eeprom_bounds;
        }

        /// Query the live FlexRAM hardware mode from `FTFC->FCNFG` (`RAMRDY`/`EEERDY`).
        pub fn flexramMode(self: *const @This()) FlexRamMode {
            if (!self.initialized) return .unknown;
            return switch (c.board_flexram_get_mode()) {
                c.BOARD_FLEXRAM_MODE_RAM => .ram,
                c.BOARD_FLEXRAM_MODE_EEPROM => .eeprom,
                else => .unknown,
            };
        }

        pub fn lock(self: *@This()) FlashError!bool {
            if (c.osKernelGetState() != c.osKernelRunning) return false;
            self.mutex.acquire(mutex_timeout_ticks) catch return FlashError.mutex_error;
            return true;
        }

        pub fn unlock(self: *@This(), locked: bool) void {
            if (locked) {
                self.mutex.release() catch {};
            }
        }
    };
}

// ============================================================================
// Program Flash (PFlash) Section Driver
// ============================================================================

/// Strongly-typed Program Flash (PFlash, `0x0000_0000`) section driver bound to
/// a shared `Ftfc` controller. Satisfies `partition.zig`'s `FlashBackend` contract.
pub fn PFlash(
    comptime Ctrl: type,
    comptime ctrl: *Ctrl,
    comptime options: PFlashOptions,
) type {
    return struct {
        pub const sector_size: usize = Ctrl.sector_size;
        pub const write_unit_size: usize = Ctrl.write_unit_size;
        pub const section_align_size: usize = Ctrl.section_align_size;
        pub const verify_program_align_size: usize = Ctrl.verify_program_align_size;
        pub const erased_byte: u8 = Ctrl.erased_byte;
        pub const protected_prefix_end: u32 = options.protected_prefix_end;

        pub fn default() @This() {
            return .{};
        }

        pub fn bounds(_: *const @This()) RegionBounds {
            return ctrl.pflash_bounds;
        }

        pub fn isAvailable(_: *const @This()) bool {
            return ctrl.initialized and ctrl.pflash_available;
        }

        /// Return true if `[addr, addr + len)` fits completely inside PFlash.
        pub fn isRangeValid(_: *const @This(), addr: u32, len: usize) bool {
            if (!ctrl.initialized or !ctrl.pflash_available or len == 0) return false;
            return ctrl.pflash_bounds.contains(addr, len);
        }

        /// Return true if `[addr, addr + len)` is inside PFlash and outside the
        /// software-protected prefix (`[0, options.protected_prefix_end)`).
        pub fn isWritableRange(self: *const @This(), addr: u32, len: usize) bool {
            if (!self.isRangeValid(addr, len)) return false;
            return addr >= options.protected_prefix_end;
        }

        fn ensureWriteBounds(addr: u32, len: usize) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.pflash_available) return FlashError.not_available;
            if (!ctrl.pflash_bounds.contains(addr, len)) return FlashError.address_error;
            if (addr < options.protected_prefix_end) return FlashError.protection_violation;
        }

        fn ensureReadBounds(addr: u32, len: usize) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.pflash_available) return FlashError.not_available;
            if (!ctrl.pflash_bounds.contains(addr, len)) return FlashError.address_error;
        }

        /// Erase a single 4 KB PFlash sector at physical address `addr`.
        pub fn eraseSector(self: *@This(), addr: u32) FlashError!void {
            return self.eraseRange(addr, sector_size);
        }

        /// Erase `len` bytes in PFlash starting at `addr` (both 4 KB sector-aligned).
        pub fn eraseRange(_: *@This(), addr: u32, len: usize) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (len == 0) return;
            if ((addr % sector_size) != 0 or (len % sector_size) != 0) {
                return FlashError.alignment_error;
            }
            try ensureWriteBounds(addr, len);

            const len_u32: u32 = @intCast(len);
            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_pflash_erase(addr, len_u32));
        }

        /// Program `data` to PFlash at physical address `addr` (8-byte phrase aligned).
        /// Target phrases must already be erased (`0xFF`).
        pub fn program(_: *@This(), addr: u32, data: []const u8) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (data.len == 0) return;
            if ((addr % write_unit_size) != 0 or (data.len % write_unit_size) != 0) {
                return FlashError.alignment_error;
            }
            try ensureWriteBounds(addr, data.len);

            const len_u32: u32 = @intCast(data.len);
            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_pflash_program(addr, data.ptr, len_u32));
        }

        /// Program `data` to PFlash via the hardware Program Section command
        /// (16-byte aligned). Uses the first 1 KB of FlexRAM as Acceleration RAM;
        /// do not call while storing live scratch data in `FlexRam`.
        pub fn programSection(_: *@This(), addr: u32, data: []const u8) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (data.len == 0) return;
            if ((addr % section_align_size) != 0 or (data.len % section_align_size) != 0) {
                return FlashError.alignment_error;
            }
            try ensureWriteBounds(addr, data.len);

            const len_u32: u32 = @intCast(data.len);
            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_pflash_program_section(addr, data.ptr, len_u32));
        }

        /// Read `buf.len` bytes from memory-mapped PFlash starting at `addr`.
        pub fn read(_: *@This(), addr: u32, buf: []u8) FlashError![]u8 {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (buf.len == 0) return buf[0..0];
            try ensureReadBounds(addr, buf.len);

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            return readVolatileBytes(addr, buf);
        }

        /// Verify that PFlash `[addr, addr + len)` is erased at user margin level.
        /// Both `addr` and `len` must be 16-byte (`section_align_size`) aligned.
        pub fn verifyErase(_: *@This(), addr: u32, len: usize) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (len == 0) return;
            if ((addr % section_align_size) != 0 or (len % section_align_size) != 0) {
                return FlashError.alignment_error;
            }
            try ensureReadBounds(addr, len);

            const len_u32: u32 = @intCast(len);
            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_pflash_verify_erase(addr, len_u32));
        }

        /// Verify that PFlash `[addr, addr + expected.len)` matches `expected`
        /// at user margin level (4-byte aligned). Populates `mismatch` on failure.
        pub fn verifyProgram(
            _: *@This(),
            addr: u32,
            expected: []const u8,
            mismatch: ?*VerifyMismatch,
        ) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (expected.len == 0) return;
            if ((addr % verify_program_align_size) != 0 or (expected.len % verify_program_align_size) != 0) {
                return FlashError.alignment_error;
            }
            try ensureReadBounds(addr, expected.len);

            const len_u32: u32 = @intCast(expected.len);
            var fail_addr: u32 = 0;
            var fail_data: u32 = 0;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            const ret = c.board_pflash_verify_program(
                addr,
                expected.ptr,
                len_u32,
                &fail_addr,
                &fail_data,
            );
            if (ret != @as(i32, @intCast(c.kStatus_Success))) {
                if (mismatch) |out| {
                    out.* = .{ .address = fail_addr, .data = fail_data };
                }
                return mapStatus(ret);
            }
        }

        /// Read PFlash protection mask (`FPROT0..3`, 32 regions: 0 = protected, 1 = unprotected).
        pub fn getProtection(_: *@This()) FlashError!u32 {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.pflash_available) return FlashError.not_available;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            var mask: u32 = 0;
            try mapStatus(c.board_pflash_get_protection(&mask));
            return mask;
        }

        /// Increase PFlash protection (`FPROT0..3` bits can only transition 1 -> 0 until reset).
        pub fn setProtection(_: *@This(), prot_mask: u32) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.pflash_available) return FlashError.not_available;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_pflash_set_protection(prot_mask));
        }
    };
}

// ============================================================================
// Data Flash (FlexNVM DFlash) Section Driver
// ============================================================================

/// Strongly-typed FlexNVM Data Flash (DFlash, `0x1000_0000`) section driver bound
/// to a shared `Ftfc` controller. Satisfies `partition.zig`'s `FlashBackend` contract.
pub fn DFlash(
    comptime Ctrl: type,
    comptime ctrl: *Ctrl,
) type {
    return struct {
        pub const sector_size: usize = Ctrl.sector_size;
        pub const write_unit_size: usize = Ctrl.write_unit_size;
        pub const section_align_size: usize = Ctrl.section_align_size;
        pub const verify_program_align_size: usize = Ctrl.verify_program_align_size;
        pub const erased_byte: u8 = Ctrl.erased_byte;

        pub fn default() @This() {
            return .{};
        }

        pub fn bounds(_: *const @This()) RegionBounds {
            return ctrl.dflash_bounds;
        }

        pub fn isAvailable(_: *const @This()) bool {
            return ctrl.initialized and ctrl.dflash_available;
        }

        /// Return true if `[addr, addr + len)` fits completely inside DFlash.
        pub fn isRangeValid(_: *const @This(), addr: u32, len: usize) bool {
            if (!ctrl.initialized or !ctrl.dflash_available or len == 0) return false;
            return ctrl.dflash_bounds.contains(addr, len);
        }

        fn ensureBounds(addr: u32, len: usize) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.dflash_available) return FlashError.not_available;
            if (!ctrl.dflash_bounds.contains(addr, len)) return FlashError.address_error;
        }

        /// Erase a single 4 KB DFlash sector at physical address `addr`.
        pub fn eraseSector(self: *@This(), addr: u32) FlashError!void {
            return self.eraseRange(addr, sector_size);
        }

        /// Erase `len` bytes in DFlash starting at `addr` (both 4 KB sector-aligned).
        pub fn eraseRange(_: *@This(), addr: u32, len: usize) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (len == 0) return;
            if ((addr % sector_size) != 0 or (len % sector_size) != 0) {
                return FlashError.alignment_error;
            }
            try ensureBounds(addr, len);

            const len_u32: u32 = @intCast(len);
            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_dflash_erase(addr, len_u32));
        }

        /// Program `data` to DFlash at physical address `addr` (8-byte phrase aligned).
        /// Target phrases must already be erased (`0xFF`).
        pub fn program(_: *@This(), addr: u32, data: []const u8) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (data.len == 0) return;
            if ((addr % write_unit_size) != 0 or (data.len % write_unit_size) != 0) {
                return FlashError.alignment_error;
            }
            try ensureBounds(addr, data.len);

            const len_u32: u32 = @intCast(data.len);
            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_dflash_program(addr, data.ptr, len_u32));
        }

        /// Program `data` to DFlash via the hardware Program Section command
        /// (16-byte aligned). Uses the first 1 KB of FlexRAM as Acceleration RAM;
        /// do not call while storing live scratch data in `FlexRam`.
        pub fn programSection(_: *@This(), addr: u32, data: []const u8) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (data.len == 0) return;
            if ((addr % section_align_size) != 0 or (data.len % section_align_size) != 0) {
                return FlashError.alignment_error;
            }
            try ensureBounds(addr, data.len);

            const len_u32: u32 = @intCast(data.len);
            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_dflash_program_section(addr, data.ptr, len_u32));
        }

        /// Read `buf.len` bytes from memory-mapped DFlash starting at `addr`.
        pub fn read(_: *@This(), addr: u32, buf: []u8) FlashError![]u8 {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (buf.len == 0) return buf[0..0];
            try ensureBounds(addr, buf.len);

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            return readVolatileBytes(addr, buf);
        }

        /// Verify that DFlash `[addr, addr + len)` is erased at user margin level.
        /// Both `addr` and `len` must be 16-byte (`section_align_size`) aligned.
        pub fn verifyErase(_: *@This(), addr: u32, len: usize) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (len == 0) return;
            if ((addr % section_align_size) != 0 or (len % section_align_size) != 0) {
                return FlashError.alignment_error;
            }
            try ensureBounds(addr, len);

            const len_u32: u32 = @intCast(len);
            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_dflash_verify_erase(addr, len_u32));
        }

        /// Verify that DFlash `[addr, addr + expected.len)` matches `expected`
        /// at user margin level (4-byte aligned). Populates `mismatch` on failure.
        pub fn verifyProgram(
            _: *@This(),
            addr: u32,
            expected: []const u8,
            mismatch: ?*VerifyMismatch,
        ) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (expected.len == 0) return;
            if ((addr % verify_program_align_size) != 0 or (expected.len % verify_program_align_size) != 0) {
                return FlashError.alignment_error;
            }
            try ensureBounds(addr, expected.len);

            const len_u32: u32 = @intCast(expected.len);
            var fail_addr: u32 = 0;
            var fail_data: u32 = 0;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            const ret = c.board_dflash_verify_program(
                addr,
                expected.ptr,
                len_u32,
                &fail_addr,
                &fail_data,
            );
            if (ret != @as(i32, @intCast(c.kStatus_Success))) {
                if (mismatch) |out| {
                    out.* = .{ .address = fail_addr, .data = fail_data };
                }
                return mapStatus(ret);
            }
        }

        /// Read DFlash protection mask (`FDPROT`, 8 regions: 0 = protected, 1 = unprotected).
        pub fn getProtection(_: *@This()) FlashError!u8 {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.dflash_available) return FlashError.not_available;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            var mask: u8 = 0;
            try mapStatus(c.board_dflash_get_protection(&mask));
            return mask;
        }

        /// Increase DFlash protection (`FDPROT` bits can only transition 1 -> 0 until reset).
        pub fn setProtection(_: *@This(), prot_mask: u8) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.dflash_available) return FlashError.not_available;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_dflash_set_protection(prot_mask));
        }
    };
}

// ============================================================================
// FlexRAM (Traditional RAM Mode) Section Driver
// ============================================================================

/// Strongly-typed FlexRAM (`0x1400_0000`, 4 KB volatile SRAM) section driver.
/// Mutually exclusive with `Eeprom` mode; call `enable()` to place FlexRAM in
/// Traditional RAM mode (`FTFC->FCNFG[RAMRDY] == 1`) before reading or writing.
pub fn FlexRam(
    comptime Ctrl: type,
    comptime ctrl: *Ctrl,
) type {
    return struct {
        pub const default_base: u32 = Ctrl.flexram_default_base;
        pub const default_size: usize = Ctrl.flexram_default_size;

        pub fn default() @This() {
            return .{};
        }

        pub fn bounds(_: *const @This()) RegionBounds {
            return ctrl.flexram_bounds;
        }

        pub fn isAvailable(_: *const @This()) bool {
            return ctrl.initialized and ctrl.flexram_available;
        }

        pub fn isActive(_: *const @This()) bool {
            return ctrl.initialized and ctrl.flexram_available and ctrl.flexramMode() == .ram;
        }

        pub fn isRangeValid(_: *const @This(), addr: u32, len: usize) bool {
            if (!ctrl.initialized or !ctrl.flexram_available or len == 0) return false;
            return ctrl.flexram_bounds.contains(addr, len);
        }

        /// Switch FlexRAM into Traditional RAM mode (`RAMRDY = 1`).
        pub fn enable(_: *@This()) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.flexram_available) return FlashError.not_available;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_flexram_set_ram_mode());
        }

        /// Write arbitrary-length `data` into FlexRAM at physical address `addr`.
        /// Requires FlexRAM to already be in Traditional RAM mode (`enable()`).
        pub fn write(_: *@This(), addr: u32, data: []const u8) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.flexram_available) return FlashError.not_available;
            if (data.len == 0) return;
            if (!ctrl.flexram_bounds.contains(addr, data.len)) return FlashError.address_error;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            if (ctrl.flexramMode() != .ram) return FlashError.wrong_flexram_mode;

            const len_u32: u32 = @intCast(data.len);
            try mapStatus(c.board_flexram_write(addr, data.ptr, len_u32));
        }

        /// Read `buf.len` bytes from FlexRAM starting at physical address `addr`.
        /// Requires FlexRAM to be in Traditional RAM mode.
        pub fn read(_: *@This(), addr: u32, buf: []u8) FlashError![]u8 {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.flexram_available) return FlashError.not_available;
            if (buf.len == 0) return buf[0..0];
            if (!ctrl.flexram_bounds.contains(addr, buf.len)) return FlashError.address_error;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            if (ctrl.flexramMode() != .ram) return FlashError.wrong_flexram_mode;

            return readVolatileBytes(addr, buf);
        }
    };
}

// ============================================================================
// Emulated EEPROM (FlexRAM backed by FlexNVM) Section Driver
// ============================================================================

/// Strongly-typed Emulated EEPROM (`0x1400_0000`, up to 4 KB backed by 64 KB
/// FlexNVM EEPROM backup) section driver.
///
/// Requires FlexNVM to be partitioned for EEPROM (`isProvisioned() == true`;
/// otherwise invoke `partition(...)` once and reset the MCU). Mutually
/// exclusive with `FlexRam` Traditional RAM mode; call `enable()` to ensure
/// `FTFC->FCNFG[EEERDY] == 1` before reading or writing.
pub fn Eeprom(
    comptime Ctrl: type,
    comptime ctrl: *Ctrl,
) type {
    return struct {
        pub const default_base: u32 = Ctrl.flexram_default_base;

        pub fn default() @This() {
            return .{};
        }

        pub fn bounds(_: *const @This()) RegionBounds {
            return ctrl.eeprom_bounds;
        }

        /// Return true if FlexNVM is currently partitioned with non-zero EEPROM backup.
        pub fn isProvisioned(_: *const @This()) bool {
            return ctrl.initialized and ctrl.eeprom_available;
        }

        /// Return true if EEPROM is provisioned and FlexRAM is currently in EEPROM mode.
        pub fn isActive(_: *const @This()) bool {
            return ctrl.initialized and ctrl.eeprom_available and ctrl.flexramMode() == .eeprom;
        }

        pub fn isRangeValid(_: *const @This(), addr: u32, len: usize) bool {
            if (!ctrl.initialized or !ctrl.eeprom_available or len == 0) return false;
            return ctrl.eeprom_bounds.contains(addr, len);
        }

        /// Switch FlexRAM into Emulated EEPROM mode (`EEERDY = 1`).
        pub fn enable(_: *@This()) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.eeprom_available) return FlashError.not_available;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_eeprom_set_eeprom_mode());
        }

        /// Partition FlexNVM between Data Flash and EEPROM backup (one-time
        /// non-volatile configuration until mass erase). A system reset is
        /// required before the new DFlash/EEPROM geometry takes effect.
        ///
        /// Typical MCXE247 values: `eeesize_code = FlexNvmPartition.eeesize_4k`,
        /// `depart_code = FlexNvmPartition.depart_dflash_448k_eeprom_64k`.
        pub fn partition(
            _: *@This(),
            load_on_reset: bool,
            eeesize_code: u8,
            depart_code: u8,
        ) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_eeprom_partition(load_on_reset, eeesize_code, depart_code));
            ctrl.dflash_available = false;
            ctrl.dflash_bounds.size = 0;
            ctrl.eeprom_available = false;
            ctrl.eeprom_bounds.size = 0;
        }

        /// Byte-granular write to Emulated EEPROM at physical address `addr`.
        /// Requires EEPROM to be provisioned and FlexRAM in EEPROM mode (`enable()`).
        pub fn write(_: *@This(), addr: u32, data: []const u8) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.eeprom_available) return FlashError.not_available;
            if (data.len == 0) return;
            if (!ctrl.eeprom_bounds.contains(addr, data.len)) return FlashError.address_error;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            if (ctrl.flexramMode() != .eeprom) return FlashError.wrong_flexram_mode;

            const len_u32: u32 = @intCast(data.len);
            try mapStatus(c.board_eeprom_write(addr, data.ptr, len_u32));
        }

        /// Read `buf.len` bytes from Emulated EEPROM starting at physical address `addr`.
        /// Requires EEPROM to be provisioned and FlexRAM in EEPROM mode.
        pub fn read(_: *@This(), addr: u32, buf: []u8) FlashError![]u8 {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.eeprom_available) return FlashError.not_available;
            if (buf.len == 0) return buf[0..0];
            if (!ctrl.eeprom_bounds.contains(addr, buf.len)) return FlashError.address_error;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            if (ctrl.flexramMode() != .eeprom) return FlashError.wrong_flexram_mode;

            return readVolatileBytes(addr, buf);
        }

        /// Switch Emulated EEPROM into FTFC Quick-Write mode for `qw_size_bytes`.
        pub fn quickWriteEnable(_: *@This(), qw_size_bytes: u16) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.eeprom_available) return FlashError.not_available;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_eeprom_qw_enable(qw_size_bytes));
        }

        /// Query FTFC Emulated EEPROM Quick-Write brown-out and maintenance status.
        pub fn quickWriteStatus(_: *@This()) FlashError!EepromQuickWriteStatus {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.eeprom_available) return FlashError.not_available;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            var raw: c.board_eeprom_qw_status_t = .{
                .brownout_status = 0,
                .records_require_maintenance = 0,
                .sector_erase_count = 0,
            };
            try mapStatus(c.board_eeprom_qw_status(&raw));
            return .{
                .brownout_status = @enumFromInt(raw.brownout_status),
                .records_require_maintenance = raw.records_require_maintenance,
                .sector_erase_count = raw.sector_erase_count,
            };
        }

        /// Complete interrupted FTFC EEPROM Quick-Write maintenance after a brown-out.
        pub fn quickWriteRecover(_: *@This()) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.eeprom_available) return FlashError.not_available;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_eeprom_qw_recover());
        }

        /// Read EEPROM protection mask (`FEPROT`, 8 regions: 0 = protected, 1 = unprotected).
        pub fn getProtection(_: *@This()) FlashError!u8 {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.eeprom_available) return FlashError.not_available;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            var mask: u8 = 0;
            try mapStatus(c.board_eeprom_get_protection(&mask));
            return mask;
        }

        /// Increase EEPROM protection (`FEPROT` bits can only transition 1 -> 0 until reset).
        pub fn setProtection(_: *@This(), prot_mask: u8) FlashError!void {
            if (!ctrl.initialized) return FlashError.not_initialized;
            if (!ctrl.eeprom_available) return FlashError.not_available;

            const locked = try ctrl.lock();
            defer ctrl.unlock(locked);

            try mapStatus(c.board_eeprom_set_protection(prot_mask));
        }
    };
}
