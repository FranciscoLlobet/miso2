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

//! FatFs-compatible Flash Partition Abstraction.
//!
//! Provides a file-like stream interface (`open`, `close`, `sync`, `tell`,
//! `write`, `read`, `readEof`, `lseek`, `rewind`, `size`, `eof`, `truncate`)
//! over raw internal flash partitions so OTA downloaders such as `http.zig`
//! can stream firmware images directly into flash without a filesystem.
//!
//! Internally maintains a static per-handle 1-sector write-back cache (4 KB on
//! MCXE247) so:
//! - Arbitrary unaligned `write()` sizes are supported transparently.
//! - Frequent `sync()` calls (e.g. after every HTTP 206 range block) program
//!   newly written 8-byte phrases incrementally without re-erasing the sector.
//! - Backward `lseek()` / `rewind()` overwrites automatically erase and
//!   re-program only the affected sector, preserving MCXE247 FTFC phrase ECC.
//! - Partition handles stay tiny on the stack (safe for Cortex-M4 RTOS tasks).

const std = @import("std");

/// File open mode flags compatible with FatFs (`ff.h` / `fatfs.zig`).
pub const fMode = enum(u8) {
    read = 0x01,
    write = 0x02,
    open_existing = 0x00,
    create_new = 0x04,
    create_always = 0x08,
    open_always = 0x10,
    open_append = 0x30,
};

const OpenMode = fMode;

/// Errors returned by flash partition operations.
pub const PartitionError = error{
    /// No partition table has been mounted via `mount()`.
    NotMounted,
    /// Requested partition name was not found in the mounted table.
    NoPartition,
    /// Partition name is empty or invalid.
    InvalidName,
    /// Partition descriptor has invalid bounds (`start >= end`).
    InvalidPartition,
    /// Partition `start` or `end` is not aligned to the flash sector size.
    UnalignedPartition,
    /// Two descriptors in a partition table share the same name.
    DuplicateName,
    /// Two descriptors in a partition table overlap in flash memory.
    OverlappingPartitions,
    /// Invalid open mode or argument.
    InvalidParameter,
    /// Operation attempted on a closed partition handle.
    NotOpen,
    /// Operation not permitted by the handle's open mode (e.g. write on read-only open).
    Denied,
    /// Write or erase attempted on a read-only partition descriptor.
    WriteProtected,
    /// `create_new` open attempted on a non-erased partition.
    AlreadyExists,
    /// Offset or partition address range exceeds flash or partition bounds.
    OutOfBounds,
    /// Partition is already open or table cannot be unmounted while handles are open.
    Locked,
    /// All static sector cache slots (`options.max_open`) are currently in use.
    TooManyOpen,
    /// Underlying flash driver erase, program, or read failure.
    FlashError,
};

/// Configurable descriptor for a single flash partition.
pub const PartitionDesc = struct {
    /// Human-readable partition name used by `open(name, mode)`.
    name: []const u8,
    /// Inclusive physical flash start address (must be sector-aligned).
    start: u32,
    /// Exclusive physical flash end address (must be sector-aligned and `> start`).
    end: u32,
    /// If true, any open requesting write/create/append is rejected with `WriteProtected`.
    read_only: bool = false,

    /// Total byte capacity of the partition.
    pub inline fn length(self: PartitionDesc) usize {
        return @intCast(self.end - self.start);
    }
};

/// Compile-time tuning parameters for `Partition`.
pub const PartitionOptions = struct {
    /// Maximum number of concurrently open partition handles.
    /// Each slot reserves one `FlashBackend.sector_size` buffer in static `.bss`.
    max_open: usize = 1,
    /// Maximum number of sectors per partition tracked in the fresh-create bitset
    /// (512 sectors x 4 KB = 2 MB, covering the full MCXE247 PFlash + FlexNVM).
    max_sectors: usize = 512,
};

fn validateFlashBackend(comptime FlashBackend: type) void {
    if (!@hasDecl(FlashBackend, "sector_size"))
        @compileError("FlashBackend must declare pub const sector_size: usize");
    if (!@hasDecl(FlashBackend, "write_unit_size"))
        @compileError("FlashBackend must declare pub const write_unit_size: usize");
    if (!@hasDecl(FlashBackend, "erased_byte"))
        @compileError("FlashBackend must declare pub const erased_byte: u8");
    if (!@hasDecl(FlashBackend, "eraseSector"))
        @compileError("FlashBackend must declare eraseSector(*FlashBackend, u32)");
    if (!@hasDecl(FlashBackend, "program"))
        @compileError("FlashBackend must declare program(*FlashBackend, u32, []const u8)");
    if (!@hasDecl(FlashBackend, "read"))
        @compileError("FlashBackend must declare read(*FlashBackend, u32, []u8)");
    if (!@hasDecl(FlashBackend, "isRangeValid"))
        @compileError("FlashBackend must declare isRangeValid(*const FlashBackend, u32, usize) bool");

    if (FlashBackend.sector_size == 0 or !std.math.isPowerOfTwo(FlashBackend.sector_size))
        @compileError("FlashBackend.sector_size must be a non-zero power of two");
    if (FlashBackend.write_unit_size == 0 or !std.math.isPowerOfTwo(FlashBackend.write_unit_size))
        @compileError("FlashBackend.write_unit_size must be a non-zero power of two");
    if (FlashBackend.sector_size % FlashBackend.write_unit_size != 0)
        @compileError("FlashBackend.sector_size must be a multiple of write_unit_size");
}

/// Create a FatFs-compatible flash partition handle type bound to `flash_device`.
///
/// Typical usage:
/// ```zig
/// const Part = partition.Partition(@TypeOf(board.internal_flash), &board.internal_flash, .{});
/// try Part.mount(&my_partitions);
/// var f = try Part.open("ota", @intFromEnum(Part.fMode.create_always) | @intFromEnum(Part.fMode.write));
/// defer f.close() catch {};
/// _ = try f.write(chunk);
/// try f.sync();
/// ```
pub fn Partition(
    comptime FlashBackend: type,
    comptime flash_device: *FlashBackend,
    comptime options: PartitionOptions,
) type {
    comptime {
        validateFlashBackend(FlashBackend);
        if (options.max_open == 0)
            @compileError("PartitionOptions.max_open must be >= 1");
        if (options.max_sectors == 0)
            @compileError("PartitionOptions.max_sectors must be >= 1");
    }

    const sector_size: usize = FlashBackend.sector_size;
    const write_unit_size: usize = FlashBackend.write_unit_size;
    const erased_byte: u8 = FlashBackend.erased_byte;
    const touched_bytes: usize = (options.max_sectors + 7) / 8;

    // Small stack-resident chunk buffer for flash comparisons (never puts a full
    // 4 KB sector on an RTOS task stack).
    const scan_chunk_size: usize = @min(sector_size, write_unit_size * 8);

    const SectorCache = struct {
        in_use: bool = false,
        partition_start: u32 = 0,
        partition_end: u32 = 0,
        sector_addr: ?u32 = null,
        dirty: bool = false,
        touched_sectors: [touched_bytes]u8 = [_]u8{0} ** touched_bytes,
        buf: [sector_size]u8 align(write_unit_size) = [_]u8{erased_byte} ** sector_size,

        fn reset(self: *@This(), start: u32, end: u32) void {
            self.partition_start = start;
            self.partition_end = end;
            self.sector_addr = null;
            self.dirty = false;
            @memset(&self.touched_sectors, 0);
        }

        fn isSectorTouched(self: *const @This(), sector_idx: usize) bool {
            if (sector_idx >= options.max_sectors) return true;
            return (self.touched_sectors[sector_idx >> 3] & (@as(u8, 1) << @intCast(sector_idx & 7))) != 0;
        }

        fn markSectorTouched(self: *@This(), sector_idx: usize) void {
            if (sector_idx < options.max_sectors) {
                self.touched_sectors[sector_idx >> 3] |= @as(u8, 1) << @intCast(sector_idx & 7);
            }
        }
    };

    return struct {
        const Self = @This();

        /// Re-exported so `File.fMode.create_always` matches `fatfs.zig`'s `file.fMode`.
        pub const fMode = OpenMode;

        pub const sector_bytes: usize = sector_size;
        pub const write_unit_bytes: usize = write_unit_size;
        pub const erased_value: u8 = erased_byte;

        // Static `.bss` state (zero heap usage, minimal handle stack footprint).
        var mounted_table: ?[]const PartitionDesc = null;
        var slot_lock: bool = false;
        var caches: [options.max_open]SectorCache = [_]SectorCache{.{}} ** options.max_open;

        /// Partition name from its descriptor.
        name: []const u8,
        /// Inclusive physical flash start address.
        start: u32,
        /// Exclusive physical flash end address.
        end: u32,
        /// Current byte offset relative to `start` (`0 <= position <= capacity()`).
        position: usize,
        /// Logical content size / high-water mark in bytes.
        written_end: usize,
        /// Active open mode bitmask (`fMode`).
        mode: u8,
        /// Whether the underlying partition descriptor is write-protected.
        read_only: bool,
        /// True when opened with `create_always` or `create_new` (untouched sectors read as erased).
        fresh_create: bool,
        /// True while the handle holds an active cache slot.
        is_open: bool,
        /// Index into `caches`.
        slot: usize,

        fn acquireSlotLock() void {
            while (@cmpxchgWeak(bool, &slot_lock, false, true, .acquire, .monotonic) != null) {}
        }

        fn releaseSlotLock() void {
            @atomicStore(bool, &slot_lock, false, .release);
        }

        fn validateDesc(desc: PartitionDesc) PartitionError!void {
            if (desc.name.len == 0) return PartitionError.InvalidName;
            if (desc.start >= desc.end) return PartitionError.InvalidPartition;
            if ((desc.start % sector_size) != 0 or (desc.end % sector_size) != 0) {
                return PartitionError.UnalignedPartition;
            }
            if (!flash_device.isRangeValid(desc.start, desc.length())) {
                return PartitionError.OutOfBounds;
            }
        }

        /// Register a configurable partition table so partitions can be opened by name.
        /// Validates alignment, flash bounds, duplicate names, and non-overlapping ranges.
        pub fn mount(table: []const PartitionDesc) PartitionError!void {
            for (table, 0..) |desc, i| {
                try validateDesc(desc);
                for (table[0..i]) |prev| {
                    if (std.mem.eql(u8, prev.name, desc.name)) {
                        return PartitionError.DuplicateName;
                    }
                    if (prev.start < desc.end and desc.start < prev.end) {
                        return PartitionError.OverlappingPartitions;
                    }
                }
            }

            acquireSlotLock();
            defer releaseSlotLock();

            for (&caches) |*cache| {
                if (cache.in_use) return PartitionError.Locked;
            }

            mounted_table = table;
        }

        /// Unregister the currently mounted partition table.
        /// Fails with `Locked` if any partition handle is still open.
        pub fn unmount() PartitionError!void {
            acquireSlotLock();
            defer releaseSlotLock();

            for (&caches) |*cache| {
                if (cache.in_use) return PartitionError.Locked;
            }

            mounted_table = null;
        }

        /// Look up a partition descriptor by name in the mounted table.
        pub fn find(name: []const u8) ?PartitionDesc {
            const table = mounted_table orelse return null;
            for (table) |desc| {
                if (std.mem.eql(u8, desc.name, name)) return desc;
            }
            return null;
        }

        /// Return the currently mounted partition table slice (or empty if unmounted).
        pub fn partitions() []const PartitionDesc {
            return mounted_table orelse &.{};
        }

        /// Open a named partition from the mounted table using FatFs-compatible mode flags.
        /// Signature matches `fatfs.zig`'s `file.open(path: [*:0]const u8, mode: u8) !file`.
        pub fn open(path: [*:0]const u8, mode: u8) PartitionError!Self {
            const name_slice = std.mem.span(path);
            if (name_slice.len == 0) return PartitionError.InvalidName;

            const table = mounted_table orelse return PartitionError.NotMounted;
            for (table) |desc| {
                if (std.mem.eql(u8, desc.name, name_slice)) {
                    return openDesc(desc, mode);
                }
            }
            return PartitionError.NoPartition;
        }

        /// Open a partition directly from a `PartitionDesc` without requiring a mounted table.
        pub fn openDesc(desc: PartitionDesc, mode: u8) PartitionError!Self {
            try validateDesc(desc);

            const can_read = (mode & @intFromEnum(OpenMode.read)) != 0;
            const can_write = (mode & @intFromEnum(OpenMode.write)) != 0;
            const is_create_new = (mode & @intFromEnum(OpenMode.create_new)) != 0;
            const is_create_always = (mode & @intFromEnum(OpenMode.create_always)) != 0;
            const is_open_append = (mode & @intFromEnum(OpenMode.open_append)) == @intFromEnum(OpenMode.open_append);

            if (!can_read and !can_write) {
                return PartitionError.InvalidParameter;
            }
            if (is_create_new and is_create_always) {
                return PartitionError.InvalidParameter;
            }
            if (can_write and desc.read_only) {
                return PartitionError.WriteProtected;
            }
            if ((is_create_new or is_create_always or is_open_append) and !can_write) {
                return PartitionError.Denied;
            }

            const slot = try claimSlot(desc.start, desc.end);
            errdefer releaseSlot(slot);

            const part_cap = desc.length();
            var initial_pos: usize = 0;
            var initial_end: usize = part_cap;
            var fresh_create: bool = false;

            if (is_create_new) {
                if (!try isRangeErased(desc.start, part_cap)) {
                    return PartitionError.AlreadyExists;
                }
                initial_pos = 0;
                initial_end = 0;
                fresh_create = true;
            } else if (is_create_always) {
                initial_pos = 0;
                initial_end = 0;
                fresh_create = true;
            } else if (is_open_append) {
                const used = try findUsedLength(desc.start, part_cap);
                initial_pos = used;
                initial_end = used;
            }

            return Self{
                .name = desc.name,
                .start = desc.start,
                .end = desc.end,
                .position = initial_pos,
                .written_end = initial_end,
                .mode = mode,
                .read_only = desc.read_only,
                .fresh_create = fresh_create,
                .is_open = true,
                .slot = slot,
            };
        }

        /// Flush any pending buffered writes and release the partition handle.
        pub fn close(self: *Self) PartitionError!void {
            if (!self.is_open) return PartitionError.NotOpen;

            defer {
                self.is_open = false;
                releaseSlot(self.slot);
            }

            if (self.canWrite()) {
                try self.flushCache();
            }
        }

        /// Flush any dirty cached sector data to internal flash.
        pub fn sync(self: *Self) PartitionError!void {
            if (!self.is_open) return PartitionError.NotOpen;
            if (!self.canWrite()) return;
            try self.flushCache();
        }

        /// Return the current byte offset within the partition.
        pub inline fn tell(self: *const Self) usize {
            return self.position;
        }

        /// Return the logical content size of the partition in bytes.
        pub inline fn size(self: *const Self) usize {
            return self.written_end;
        }

        /// Return the total physical byte capacity of the partition (`end - start`).
        pub inline fn capacity(self: *const Self) usize {
            return @intCast(self.end - self.start);
        }

        /// Return true if the current position is at or past `size()`.
        pub inline fn eof(self: *const Self) bool {
            return self.position >= self.written_end;
        }

        /// Return the physical flash address corresponding to the current position.
        pub inline fn physicalAddress(self: *const Self) u32 {
            return self.start + @as(u32, @intCast(self.position));
        }

        /// Move the current position to `offset` bytes from the start of the partition.
        pub fn lseek(self: *Self, offset: usize) PartitionError!void {
            if (!self.is_open) return PartitionError.NotOpen;
            if (offset > self.capacity()) return PartitionError.OutOfBounds;
            self.position = offset;
        }

        /// Rewind the current position back to offset 0 (equivalent to `lseek(0)`).
        pub inline fn rewind(self: *Self) PartitionError!void {
            try self.lseek(0);
        }

        /// Truncate the logical content size to the current position.
        /// Any buffered bytes in the current sector past `position` are reset to `erased_byte`.
        pub fn truncate(self: *Self) PartitionError!void {
            if (!self.is_open) return PartitionError.NotOpen;
            if (!self.canWrite()) return PartitionError.Denied;

            self.written_end = self.position;

            const cache = &caches[self.slot];
            if (cache.sector_addr) |s_addr| {
                const s_off: usize = @intCast(s_addr - self.start);
                if (self.position <= s_off) {
                    @memset(&cache.buf, erased_byte);
                    cache.dirty = true;
                } else if (self.position < s_off + sector_size) {
                    const tail_start = self.position - s_off;
                    @memset(cache.buf[tail_start..], erased_byte);
                    cache.dirty = true;
                }
            }
        }

        /// Erase every flash sector in this partition and reset `position` and `size` to 0.
        pub fn erase(self: *Self) PartitionError!void {
            if (!self.is_open) return PartitionError.NotOpen;
            if (!self.canWrite()) return PartitionError.Denied;

            const cache = &caches[self.slot];
            cache.sector_addr = null;
            cache.dirty = false;
            @memset(&cache.touched_sectors, 0);

            var addr = self.start;
            while (addr < self.end) : (addr += sector_size) {
                flash_device.eraseSector(addr) catch return PartitionError.FlashError;
            }

            self.position = 0;
            self.written_end = 0;
            self.fresh_create = true;
        }

        /// Write `buf` at the current position, advancing `position`.
        /// Returns the number of bytes written (may be less than `buf.len` if the
        /// partition reaches its end, matching FatFs `f_write` behavior).
        pub fn write(self: *Self, buf: []const u8) PartitionError!usize {
            if (!self.is_open) return PartitionError.NotOpen;
            if (!self.canWrite()) return PartitionError.Denied;
            if (buf.len == 0) return 0;

            const cap = self.capacity();
            if (self.position >= cap) return 0;

            const to_write = @min(buf.len, cap - self.position);
            var written: usize = 0;

            while (written < to_write) {
                const pos = self.position;
                const sector_idx = pos / sector_size;
                const sector_off = pos % sector_size;
                const sector_addr = self.start + @as(u32, @intCast(sector_idx * sector_size));
                const chunk_len = @min(to_write - written, sector_size - sector_off);

                try self.loadSectorForWrite(sector_addr, sector_idx);

                const cache = &caches[self.slot];
                @memcpy(
                    cache.buf[sector_off .. sector_off + chunk_len],
                    buf[written .. written + chunk_len],
                );
                cache.dirty = true;
                cache.markSectorTouched(sector_idx);

                self.position += chunk_len;
                if (self.position > self.written_end) {
                    self.written_end = self.position;
                }
                written += chunk_len;
            }

            return written;
        }

        /// Read up to `buf.len` bytes from the current position, advancing `position`.
        /// Sees uncommitted buffered writes transparently.
        /// Signature matches `fatfs.zig`'s `file.read(self: *file, buf: []u8) ![]u8`.
        pub fn read(self: *Self, buf: []u8) PartitionError![]u8 {
            if (!self.is_open) return PartitionError.NotOpen;
            if (!self.canRead()) return PartitionError.Denied;
            if (buf.len == 0 or self.position >= self.written_end) return buf[0..0];

            const to_read = @min(buf.len, self.written_end - self.position);
            const cache = &caches[self.slot];
            var bytes_read: usize = 0;

            while (bytes_read < to_read) {
                const pos = self.position;
                const sector_idx = pos / sector_size;
                const sector_off = pos % sector_size;
                const sector_addr = self.start + @as(u32, @intCast(sector_idx * sector_size));
                const chunk_len = @min(to_read - bytes_read, sector_size - sector_off);
                const dst = buf[bytes_read .. bytes_read + chunk_len];

                if (cache.sector_addr != null and cache.sector_addr.? == sector_addr) {
                    @memcpy(dst, cache.buf[sector_off .. sector_off + chunk_len]);
                } else if (self.fresh_create and !cache.isSectorTouched(sector_idx)) {
                    @memset(dst, erased_byte);
                } else {
                    _ = flash_device.read(sector_addr + @as(u32, @intCast(sector_off)), dst) catch {
                        return PartitionError.FlashError;
                    };
                }

                self.position += chunk_len;
                bytes_read += chunk_len;
            }

            return buf[0..bytes_read];
        }

        /// Read a slice of bytes, returning `null` at EOF (matches `fatfs.zig`'s `readEof`).
        pub fn readEof(self: *Self, buf: []u8) PartitionError!?[]u8 {
            if (self.eof()) return null;
            const ret = try self.read(buf);
            return if (ret.len == 0) null else ret;
        }

        inline fn canRead(self: *const Self) bool {
            return (self.mode & @intFromEnum(OpenMode.read)) != 0;
        }

        inline fn canWrite(self: *const Self) bool {
            return (self.mode & @intFromEnum(OpenMode.write)) != 0 and !self.read_only;
        }

        fn claimSlot(start: u32, end: u32) PartitionError!usize {
            acquireSlotLock();
            defer releaseSlotLock();

            var free_idx: ?usize = null;
            for (&caches, 0..) |*cache, i| {
                if (cache.in_use) {
                    if (cache.partition_start < end and start < cache.partition_end) {
                        return PartitionError.Locked;
                    }
                } else if (free_idx == null) {
                    free_idx = i;
                }
            }

            const idx = free_idx orelse return PartitionError.TooManyOpen;
            caches[idx].in_use = true;
            caches[idx].reset(start, end);
            return idx;
        }

        fn releaseSlot(slot: usize) void {
            acquireSlotLock();
            defer releaseSlotLock();

            caches[slot].sector_addr = null;
            caches[slot].dirty = false;
            caches[slot].in_use = false;
        }

        fn loadSectorForWrite(self: *Self, sector_addr: u32, sector_idx: usize) PartitionError!void {
            const cache = &caches[self.slot];
            if (cache.sector_addr != null and cache.sector_addr.? == sector_addr) {
                return;
            }

            if (cache.dirty) {
                try self.flushCache();
            }

            if (self.fresh_create and !cache.isSectorTouched(sector_idx)) {
                @memset(&cache.buf, erased_byte);
            } else {
                _ = flash_device.read(sector_addr, &cache.buf) catch {
                    cache.sector_addr = null;
                    return PartitionError.FlashError;
                };
            }

            cache.sector_addr = sector_addr;
            cache.dirty = false;
        }

        fn isAllErased(slice: []const u8) bool {
            for (slice) |b| {
                if (b != erased_byte) return false;
            }
            return true;
        }

        /// ECC-safe, wear-minimal write-back of the currently cached sector:
        /// 1. Compare cached phrases against flash in small stack chunks.
        /// 2. If identical -> no-op.
        /// 3. If every differing phrase in flash is already erased (`0xFF`),
        ///    program only the differing phrase runs with ZERO sector erases.
        /// 4. Otherwise erase the sector once and program all non-erased phrase runs.
        fn flushCache(self: *Self) PartitionError!void {
            const cache = &caches[self.slot];
            if (!cache.dirty) return;

            const addr = cache.sector_addr orelse {
                cache.dirty = false;
                return;
            };

            var flash_chunk: [scan_chunk_size]u8 = undefined;
            var any_diff = false;
            var needs_erase = false;

            var chunk_off: usize = 0;
            while (chunk_off < sector_size and !needs_erase) : (chunk_off += scan_chunk_size) {
                _ = flash_device.read(addr + @as(u32, @intCast(chunk_off)), &flash_chunk) catch {
                    return PartitionError.FlashError;
                };

                var p_off: usize = 0;
                while (p_off < scan_chunk_size) : (p_off += write_unit_size) {
                    const cache_phrase = cache.buf[chunk_off + p_off .. chunk_off + p_off + write_unit_size];
                    const flash_phrase = flash_chunk[p_off .. p_off + write_unit_size];
                    if (!std.mem.eql(u8, cache_phrase, flash_phrase)) {
                        any_diff = true;
                        if (!isAllErased(flash_phrase)) {
                            needs_erase = true;
                            break;
                        }
                    }
                }
            }

            if (!any_diff) {
                cache.dirty = false;
                return;
            }

            if (needs_erase) {
                flash_device.eraseSector(addr) catch return PartitionError.FlashError;

                // Program all contiguous runs of non-erased phrases.
                var run_start: ?usize = null;
                var off: usize = 0;
                while (off < sector_size) : (off += write_unit_size) {
                    const phrase = cache.buf[off .. off + write_unit_size];
                    if (!isAllErased(phrase)) {
                        if (run_start == null) run_start = off;
                    } else if (run_start) |rs| {
                        flash_device.program(
                            addr + @as(u32, @intCast(rs)),
                            cache.buf[rs..off],
                        ) catch return PartitionError.FlashError;
                        run_start = null;
                    }
                }
                if (run_start) |rs| {
                    flash_device.program(
                        addr + @as(u32, @intCast(rs)),
                        cache.buf[rs..sector_size],
                    ) catch return PartitionError.FlashError;
                }
            } else {
                // Incremental programming: every differing phrase is erased in flash,
                // so coalesce contiguous differing phrases into minimal program() calls.
                var run_start: ?usize = null;
                var c_off: usize = 0;
                while (c_off < sector_size) : (c_off += scan_chunk_size) {
                    _ = flash_device.read(addr + @as(u32, @intCast(c_off)), &flash_chunk) catch {
                        return PartitionError.FlashError;
                    };

                    var p_off: usize = 0;
                    while (p_off < scan_chunk_size) : (p_off += write_unit_size) {
                        const off = c_off + p_off;
                        const cache_phrase = cache.buf[off .. off + write_unit_size];
                        const flash_phrase = flash_chunk[p_off .. p_off + write_unit_size];
                        if (!std.mem.eql(u8, cache_phrase, flash_phrase)) {
                            if (run_start == null) run_start = off;
                        } else if (run_start) |rs| {
                            flash_device.program(
                                addr + @as(u32, @intCast(rs)),
                                cache.buf[rs..off],
                            ) catch return PartitionError.FlashError;
                            run_start = null;
                        }
                    }
                }
                if (run_start) |rs| {
                    flash_device.program(
                        addr + @as(u32, @intCast(rs)),
                        cache.buf[rs..sector_size],
                    ) catch return PartitionError.FlashError;
                }
            }

            cache.dirty = false;
        }

        fn isRangeErased(start: u32, len: usize) PartitionError!bool {
            var chunk: [scan_chunk_size]u8 = undefined;
            var off: usize = 0;
            while (off < len) {
                const n = @min(scan_chunk_size, len - off);
                _ = flash_device.read(start + @as(u32, @intCast(off)), chunk[0..n]) catch {
                    return PartitionError.FlashError;
                };
                if (!isAllErased(chunk[0..n])) return false;
                off += n;
            }
            return true;
        }

        fn findUsedLength(start: u32, len: usize) PartitionError!usize {
            var chunk: [scan_chunk_size]u8 = undefined;
            var remaining = len;
            while (remaining > 0) {
                const n = @min(scan_chunk_size, remaining);
                const off = remaining - n;
                _ = flash_device.read(start + @as(u32, @intCast(off)), chunk[0..n]) catch {
                    return PartitionError.FlashError;
                };
                var i = n;
                while (i > 0) {
                    i -= 1;
                    if (chunk[i] != erased_byte) {
                        return off + i + 1;
                    }
                }
                remaining = off;
            }
            return 0;
        }
    };
}

// =============================================================================
// Host Unit Tests (Strict MCXE247 FTFC + ECC Hardware Simulator)
// =============================================================================

const MockFlash = struct {
    pub const sector_size: usize = 4096;
    pub const write_unit_size: usize = 8;
    pub const erased_byte: u8 = 0xFF;

    pub const base_addr: u32 = 0x0001_0000;
    pub const num_sectors: usize = 8; // 32 KB simulated flash
    pub const total_size: usize = num_sectors * sector_size;
    const total_phrases: usize = total_size / write_unit_size;

    mem: [total_size]u8 = [_]u8{erased_byte} ** total_size,
    /// Tracks whether each 8-byte phrase has been programmed since its sector's
    /// last erase — enforces real MCXE247 FTFC ECC single-program-per-erase rule!
    phrase_programmed: [total_phrases]bool = [_]bool{false} ** total_phrases,

    erase_count: usize = 0,
    program_calls: usize = 0,
    program_bytes: usize = 0,
    inject_program_error: bool = false,
    inject_erase_error: bool = false,

    pub fn reset(self: *MockFlash, fill: u8) void {
        @memset(&self.mem, fill);
        @memset(&self.phrase_programmed, fill != erased_byte);
        self.erase_count = 0;
        self.program_calls = 0;
        self.program_bytes = 0;
        self.inject_program_error = false;
        self.inject_erase_error = false;
    }

    pub fn isRangeValid(_: *const MockFlash, addr: u32, len: usize) bool {
        if (len == 0 or addr < base_addr) return false;
        const off: u64 = @as(u64, addr - base_addr);
        return off + @as(u64, len) <= @as(u64, total_size);
    }

    pub fn eraseSector(self: *MockFlash, addr: u32) !void {
        if (self.inject_erase_error) return error.FlashHardwareFailure;
        if ((addr % sector_size) != 0) return error.AlignmentError;
        if (!self.isRangeValid(addr, sector_size)) return error.AddressError;

        const off: usize = @intCast(addr - base_addr);
        @memset(self.mem[off .. off + sector_size], erased_byte);
        const p_start = off / write_unit_size;
        const p_count = sector_size / write_unit_size;
        @memset(self.phrase_programmed[p_start .. p_start + p_count], false);
        self.erase_count += 1;
    }

    pub fn program(self: *MockFlash, addr: u32, data: []const u8) !void {
        if (self.inject_program_error) return error.FlashHardwareFailure;
        if (data.len == 0) return;
        if ((addr % write_unit_size) != 0 or (data.len % write_unit_size) != 0) {
            return error.AlignmentError;
        }
        if (!self.isRangeValid(addr, data.len)) return error.AddressError;

        const off: usize = @intCast(addr - base_addr);
        var i: usize = 0;
        while (i < data.len) : (i += write_unit_size) {
            const p_idx = (off + i) / write_unit_size;
            // Enforce MCXE247 FTFC ECC rule: cannot program a phrase twice without erase.
            if (self.phrase_programmed[p_idx]) {
                return error.EccDoubleProgramViolation;
            }
            @memcpy(self.mem[off + i .. off + i + write_unit_size], data[i .. i + write_unit_size]);
            self.phrase_programmed[p_idx] = true;
        }

        self.program_calls += 1;
        self.program_bytes += data.len;
    }

    pub fn read(self: *MockFlash, addr: u32, buf: []u8) ![]u8 {
        if (buf.len == 0) return buf[0..0];
        if (!self.isRangeValid(addr, buf.len)) return error.AddressError;
        const off: usize = @intCast(addr - base_addr);
        @memcpy(buf, self.mem[off .. off + buf.len]);
        return buf;
    }
};

var test_flash: MockFlash = .{};
const TestPart = Partition(MockFlash, &test_flash, .{ .max_open = 2 });

const test_table = [_]PartitionDesc{
    .{
        .name = "boot",
        .start = MockFlash.base_addr,
        .end = MockFlash.base_addr + 2 * MockFlash.sector_size,
        .read_only = true,
    },
    .{
        .name = "ota",
        .start = MockFlash.base_addr + 2 * MockFlash.sector_size,
        .end = MockFlash.base_addr + 6 * MockFlash.sector_size,
        .read_only = false,
    },
    .{
        .name = "cfg",
        .start = MockFlash.base_addr + 6 * MockFlash.sector_size,
        .end = MockFlash.base_addr + 8 * MockFlash.sector_size,
        .read_only = false,
    },
};

test "mount validation rejects overlapping, duplicate, unaligned, and out-of-bounds tables" {
    test_flash.reset(0xFF);

    const bad_overlap = [_]PartitionDesc{
        .{ .name = "a", .start = MockFlash.base_addr, .end = MockFlash.base_addr + 8192 },
        .{ .name = "b", .start = MockFlash.base_addr + 4096, .end = MockFlash.base_addr + 12288 },
    };
    try std.testing.expectError(PartitionError.OverlappingPartitions, TestPart.mount(&bad_overlap));

    const bad_dup = [_]PartitionDesc{
        .{ .name = "same", .start = MockFlash.base_addr, .end = MockFlash.base_addr + 4096 },
        .{ .name = "same", .start = MockFlash.base_addr + 4096, .end = MockFlash.base_addr + 8192 },
    };
    try std.testing.expectError(PartitionError.DuplicateName, TestPart.mount(&bad_dup));

    const bad_align = [_]PartitionDesc{
        .{ .name = "unaligned", .start = MockFlash.base_addr + 512, .end = MockFlash.base_addr + 4096 },
    };
    try std.testing.expectError(PartitionError.UnalignedPartition, TestPart.mount(&bad_align));

    const bad_bounds = [_]PartitionDesc{
        .{ .name = "oob", .start = MockFlash.base_addr, .end = MockFlash.base_addr + 0x20000 },
    };
    try std.testing.expectError(PartitionError.OutOfBounds, TestPart.mount(&bad_bounds));

    const bad_empty_name = [_]PartitionDesc{
        .{ .name = "", .start = MockFlash.base_addr, .end = MockFlash.base_addr + 4096 },
    };
    try std.testing.expectError(PartitionError.InvalidName, TestPart.mount(&bad_empty_name));

    try TestPart.mount(&test_table);
    defer TestPart.unmount() catch {};

    try std.testing.expect(TestPart.find("ota") != null);
    try std.testing.expect(TestPart.find("missing") == null);
    try std.testing.expectEqual(@as(usize, 3), TestPart.partitions().len);
}

test "HTTP 206 OTA streaming workflow with sync every 1KB performs at most 1 erase per sector" {
    // Pre-fill flash with old firmware garbage (0xA5) to simulate overwriting an old OTA slot.
    test_flash.reset(0xA5);
    try TestPart.mount(&test_table);
    defer TestPart.unmount() catch {};

    // Open exactly like http.zig L267: create_always | write
    var f = try TestPart.open("ota", @intFromEnum(TestPart.fMode.create_always) | @intFromEnum(TestPart.fMode.write));
    defer f.close() catch {};

    try std.testing.expectEqual(MockFlash.base_addr + 2 * 4096, f.start);
    try std.testing.expectEqual(MockFlash.base_addr + 6 * 4096, f.end);
    try std.testing.expectEqual(@as(usize, 4 * 4096), f.capacity());
    try std.testing.expectEqual(@as(usize, 0), f.tell());

    // http.zig L272: sync immediately after open
    try f.sync();
    try std.testing.expectEqual(@as(usize, 0), test_flash.erase_count);

    // Stream 10 KB (2.5 sectors) in 1024-byte HTTP range blocks with sync() after every block.
    const total_image_size: usize = 10 * 1024;
    var expected: [total_image_size]u8 = undefined;
    for (&expected, 0..) |*b, i| {
        b.* = @truncate((i * 37) ^ (i >> 8) ^ 0x5A);
    }

    var offset: usize = 0;
    while (f.tell() < total_image_size) {
        const chunk_len = @min(1024, total_image_size - f.tell());
        const n = try f.write(expected[offset .. offset + chunk_len]);
        try std.testing.expectEqual(chunk_len, n);
        try f.sync();
        offset += n;
    }

    try std.testing.expectEqual(total_image_size, f.tell());
    try std.testing.expectEqual(total_image_size, f.size());

    // 10 KB touches 3 sectors (0, 1, 2). Even with 10 sync() calls, each sector
    // must have been erased EXACTLY ONCE (no wear amplification!).
    try std.testing.expectEqual(@as(usize, 3), test_flash.erase_count);

    try f.close();

    // Re-open read-only and verify every single byte persisted to flash.
    var r = try TestPart.open("ota", @intFromEnum(TestPart.fMode.read));
    defer r.close() catch {};

    var readback: [total_image_size]u8 = undefined;
    var got: usize = 0;
    var chunk_buf: [513]u8 = undefined; // intentionally unaligned read size
    while (try r.readEof(&chunk_buf)) |slice| {
        const take = @min(slice.len, total_image_size - got);
        @memcpy(readback[got .. got + take], slice[0..take]);
        got += take;
        if (got >= total_image_size) break;
    }
    try std.testing.expectEqual(total_image_size, got);
    try std.testing.expectEqualSlices(u8, &expected, &readback);
}

test "unaligned writes, lseek rollback, and rewind match http.zig recovery paths" {
    test_flash.reset(0xFF);
    try TestPart.mount(&test_table);
    defer TestPart.unmount() catch {};

    var f = try TestPart.open(
        "ota",
        @intFromEnum(TestPart.fMode.create_always) | @intFromEnum(TestPart.fMode.write) | @intFromEnum(TestPart.fMode.read),
    );
    defer f.close() catch {};

    // Unaligned write (13 bytes), sync, then append 19 bytes (splits an 8-byte phrase!).
    try std.testing.expectEqual(@as(usize, 13), try f.write("Hello, MCXE24"));
    try f.sync();
    try std.testing.expectEqual(@as(usize, 19), try f.write("7 Internal Flash!!!"));
    try f.sync();
    try std.testing.expectEqual(@as(usize, 32), f.tell());

    // Simulate http.zig L287: server returned earlier Content-Range.start -> lseek back and overwrite.
    try f.lseek(7);
    try std.testing.expectEqual(@as(usize, 7), f.tell());
    try std.testing.expectEqual(@as(usize, 11), try f.write("MCXE247-OTA"));
    try f.sync();

    // Verify patched content via read()
    try f.rewind();
    try std.testing.expectEqual(@as(usize, 0), f.tell());
    var verify_buf: [32]u8 = undefined;
    const got = try f.read(&verify_buf);
    try std.testing.expectEqualStrings("Hello, MCXE247-OTAernal Flash!!!", got);

    // Simulate http.zig L291-L292: range.start > tell() -> rewind + sync + restart from 0
    try f.rewind();
    try f.sync();
    try std.testing.expectEqual(@as(usize, 0), f.tell());

    const fresh_payload = "Fresh OTA image payload after rewind!";
    try std.testing.expectEqual(fresh_payload.len, try f.write(fresh_payload));
    try f.truncate();
    try f.sync();

    try f.rewind();
    var buf2: [64]u8 = undefined;
    const got2 = try f.read(&buf2);
    try std.testing.expectEqualStrings(fresh_payload, got2);
    try std.testing.expect(f.eof());
}

test "reads see uncommitted dirty writes before sync and respect bounds" {
    test_flash.reset(0xFF);
    try TestPart.mount(&test_table);
    defer TestPart.unmount() catch {};

    var f = try TestPart.open(
        "cfg",
        @intFromEnum(TestPart.fMode.create_always) | @intFromEnum(TestPart.fMode.read) | @intFromEnum(TestPart.fMode.write),
    );
    defer f.close() catch {};

    // Write across sector boundary (cfg is 2 sectors = 8192 bytes) without calling sync.
    var payload: [5000]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i +% 1);

    try std.testing.expectEqual(@as(usize, 5000), try f.write(&payload));
    // Sector 0 was auto-flushed when crossing to Sector 1; Sector 1 is still dirty in RAM.
    try std.testing.expectEqual(@as(usize, 5000), f.tell());

    try f.rewind();
    var readback: [5000]u8 = undefined;
    const got = try f.read(&readback);
    try std.testing.expectEqual(@as(usize, 5000), got.len);
    try std.testing.expectEqualSlices(u8, &payload, got);

    // Seeking past partition capacity must fail with OutOfBounds.
    try std.testing.expectError(PartitionError.OutOfBounds, f.lseek(f.capacity() + 1));

    // Seeking to near end and writing more than remaining capacity produces a short write.
    try f.lseek(f.capacity() - 10);
    const short_n = try f.write("0123456789ABCDEF");
    try std.testing.expectEqual(@as(usize, 10), short_n);
    try std.testing.expectEqual(f.capacity(), f.tell());
    try std.testing.expectEqual(@as(usize, 0), try f.write("more"));
}

test "write protection, locking, mode permissions, create_new, open_append, and erase" {
    test_flash.reset(0xFF);
    try TestPart.mount(&test_table);
    defer TestPart.unmount() catch {};

    // Read-only partition rejects write open.
    try std.testing.expectError(
        PartitionError.WriteProtected,
        TestPart.open("boot", @intFromEnum(TestPart.fMode.write)),
    );

    // Read-only open works on read-only partition, but write() returns Denied.
    var boot = try TestPart.open("boot", @intFromEnum(TestPart.fMode.read));
    try std.testing.expectError(PartitionError.Denied, boot.write("abc"));

    // Exclusive lock: cannot open "boot" twice or unmount while open.
    try std.testing.expectError(
        PartitionError.Locked,
        TestPart.open("boot", @intFromEnum(TestPart.fMode.read)),
    );
    try std.testing.expectError(PartitionError.Locked, TestPart.unmount());

    // Second distinct partition can be opened (max_open = 2), third hits TooManyOpen.
    var cfg = try TestPart.open("cfg", @intFromEnum(TestPart.fMode.create_new) | @intFromEnum(TestPart.fMode.write));
    try std.testing.expectError(
        PartitionError.TooManyOpen,
        TestPart.open("ota", @intFromEnum(TestPart.fMode.read)),
    );

    try std.testing.expectEqual(@as(usize, 6), try cfg.write("HEADER"));
    try cfg.close();
    try boot.close();

    // Closed handle rejects further operations.
    try std.testing.expectError(PartitionError.NotOpen, cfg.sync());
    try std.testing.expectError(PartitionError.NotOpen, cfg.lseek(0));
    try std.testing.expectError(PartitionError.NotOpen, cfg.close());

    // create_new now fails because cfg is no longer erased.
    try std.testing.expectError(
        PartitionError.AlreadyExists,
        TestPart.open("cfg", @intFromEnum(TestPart.fMode.create_new) | @intFromEnum(TestPart.fMode.write)),
    );

    // open_append positions right after "HEADER".
    var app = try TestPart.open("cfg", @intFromEnum(TestPart.fMode.open_append) | @intFromEnum(TestPart.fMode.write) | @intFromEnum(TestPart.fMode.read));
    defer app.close() catch {};
    try std.testing.expectEqual(@as(usize, 6), app.tell());
    try std.testing.expectEqual(@as(usize, 5), try app.write("_TAIL"));
    try app.sync();

    try app.rewind();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("HEADER_TAIL", try app.read(&buf));

    // Explicit erase wipes partition and resets position/size.
    try app.erase();
    try std.testing.expectEqual(@as(usize, 0), app.tell());
    try std.testing.expectEqual(@as(usize, 0), app.size());
}

test "sparse seek in create_always mode leaves untouched sectors logically erased" {
    test_flash.reset(0x77); // old non-erased contents in flash
    try TestPart.mount(&test_table);
    defer TestPart.unmount() catch {};

    var f = try TestPart.open(
        "ota",
        @intFromEnum(TestPart.fMode.create_always) | @intFromEnum(TestPart.fMode.read) | @intFromEnum(TestPart.fMode.write),
    );
    defer f.close() catch {};

    // Skip Sector 0 and write into Sector 1.
    try f.lseek(4096);
    try std.testing.expectEqual(@as(usize, 8), try f.write("SECTOR_1"));
    try f.sync();

    // Now seek back to Sector 0 and read: must see 0xFF, NOT stale 0x77!
    try f.rewind();
    var hole: [16]u8 = undefined;
    const got = try f.read(&hole);
    try std.testing.expectEqual(@as(usize, 16), got.len);
    for (got) |b| try std.testing.expectEqual(@as(u8, 0xFF), b);

    // Writing into Sector 0 now must also start from clean 0xFF, not 0x77.
    try f.rewind();
    try std.testing.expectEqual(@as(usize, 4), try f.write("HDR!"));
    try f.sync();

    try f.rewind();
    var check: [16]u8 = undefined;
    _ = try f.read(&check);
    try std.testing.expectEqualStrings("HDR!", check[0..4]);
    for (check[4..16]) |b| try std.testing.expectEqual(@as(u8, 0xFF), b);
}

test "flash write error propagates on sync and close still releases lock" {
    test_flash.reset(0xFF);
    try TestPart.mount(&test_table);
    defer TestPart.unmount() catch {};

    var f = try TestPart.open("ota", @intFromEnum(TestPart.fMode.create_always) | @intFromEnum(TestPart.fMode.write));
    _ = try f.write("12345678");

    test_flash.inject_program_error = true;
    try std.testing.expectError(PartitionError.FlashError, f.sync());
    // Close propagates the flush error, yet must still release the slot!
    try std.testing.expectError(PartitionError.FlashError, f.close());

    test_flash.inject_program_error = false;
    // Re-opening must succeed (slot was not leaked).
    var f2 = try TestPart.open("ota", @intFromEnum(TestPart.fMode.read));
    try f2.close();
}

test "cross-sector backward lseek preserves adjacent sectors and identical rewrite is a no-op" {
    test_flash.reset(0xFF);
    try TestPart.mount(&test_table);
    defer TestPart.unmount() catch {};

    var f = try TestPart.open(
        "ota",
        @intFromEnum(TestPart.fMode.create_always) | @intFromEnum(TestPart.fMode.read) | @intFromEnum(TestPart.fMode.write),
    );
    defer f.close() catch {};

    // Fill 2 full sectors (8192 bytes)
    var img: [8192]u8 = undefined;
    for (&img, 0..) |*b, i| b.* = @truncate((i * 13) +% 7);
    try std.testing.expectEqual(@as(usize, 8192), try f.write(&img));
    try f.sync();

    const erases_before = test_flash.erase_count;
    const programs_before = test_flash.program_calls;

    // Rewriting identical bytes in Sector 0 must do ZERO erases and ZERO programs.
    try f.lseek(100);
    try std.testing.expectEqual(@as(usize, 64), try f.write(img[100..164]));
    try f.sync();
    try std.testing.expectEqual(erases_before, test_flash.erase_count);
    try std.testing.expectEqual(programs_before, test_flash.program_calls);

    // Overwriting different bytes in Sector 0 must erase only Sector 0 and preserve Sector 1.
    const patch = "PATCHED_DATA_IN_SECTOR_0";
    try f.lseek(512);
    try std.testing.expectEqual(patch.len, try f.write(patch));
    try f.sync();
    try std.testing.expectEqual(erases_before + 1, test_flash.erase_count);

    @memcpy(img[512 .. 512 + patch.len], patch);
    try f.rewind();
    var full_read: [8192]u8 = undefined;
    const got = try f.read(&full_read);
    try std.testing.expectEqual(@as(usize, 8192), got.len);
    try std.testing.expectEqualSlices(u8, &img, got);
}

test "openDesc works without mounting a partition table and reports physicalAddress" {
    test_flash.reset(0xFF);
    const desc: PartitionDesc = .{
        .name = "direct",
        .start = MockFlash.base_addr + MockFlash.sector_size,
        .end = MockFlash.base_addr + 3 * MockFlash.sector_size,
    };

    var f = try TestPart.openDesc(
        desc,
        @intFromEnum(TestPart.fMode.create_always) | @intFromEnum(TestPart.fMode.read) | @intFromEnum(TestPart.fMode.write),
    );
    defer f.close() catch {};

    try std.testing.expectEqual(desc.start, f.physicalAddress());
    try std.testing.expectEqual(@as(usize, 12), try f.write("DIRECT_WRITE"));
    try std.testing.expectEqual(desc.start + 12, f.physicalAddress());
    try f.sync();

    try f.rewind();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("DIRECT_WRITE", try f.read(&buf));
}
