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

//! First-level Zig facade over FlashDB's Flash Abstraction Layer (FAL).
//!
//! Like `fatfs.zig`, this module wraps the FAL API and types without tying the
//! package to any board-specific flash implementation.

const std = @import("std");
const core = @import("core.zig");
const c = core.c;

/// Error set for FAL operations (FAL C API returns `< 0` on failure).
pub const falError = error{
    init_failed,
    device_not_found,
    partition_not_found,
    read_failed,
    write_failed,
    erase_failed,
};
pub const Error = falError;

/// Maximum FAL device / partition name length (`FAL_DEV_NAME_MAX`).
pub const dev_name_max: usize = c.FAL_DEV_NAME_MAX;

/// Raw FAL flash device descriptor (`struct fal_flash_dev`).
pub const FlashDev = c.struct_fal_flash_dev;

/// Raw FAL partition descriptor (`struct fal_partition`).
pub const RawPartition = c.struct_fal_partition;

/// Initialize FAL flash devices and partition table.
/// Returns the total number of registered partitions on success.
pub inline fn init() falError!usize {
    const ret = c.fal_init();
    if (ret < 0) return falError.init_failed;
    return @intCast(ret);
}

/// Find a registered FAL flash device by name.
pub inline fn findFlashDevice(name: [*:0]const u8) ?*const FlashDev {
    return c.fal_flash_device_find(name);
}

/// Find a registered FAL partition by name.
pub inline fn findPartition(name: [*:0]const u8) ?Partition {
    const raw = c.fal_partition_find(name) orelse return null;
    return .{ .ptr = raw };
}

/// Return the currently active FAL partition table slice.
pub fn getPartitionTable() []const RawPartition {
    var len: usize = 0;
    const ptr = c.fal_get_partition_table(&len);
    if (ptr == null or len == 0) return &.{};
    return ptr[0..len];
}

/// Temporarily install a custom FAL partition table in RAM.
pub inline fn setPartitionTableTemp(table: []RawPartition) void {
    c.fal_set_partition_table_temp(table.ptr, table.len);
}

/// Print the registered FAL partition table via `FAL_PRINTF`.
pub inline fn showPartTable() void {
    c.fal_show_part_table();
}

/// Structured handle over a `const struct fal_partition *`.
pub const Partition = struct {
    ptr: *const RawPartition,

    /// Partition name slice.
    pub fn name(self: Partition) []const u8 {
        return std.mem.sliceTo(&self.ptr.name, 0);
    }

    /// Backing flash device name slice.
    pub fn flashName(self: Partition) []const u8 {
        return std.mem.sliceTo(&self.ptr.flash_name, 0);
    }

    /// Partition byte offset within its backing flash device.
    pub inline fn offset(self: Partition) usize {
        return @intCast(self.ptr.offset);
    }

    /// Partition total length in bytes.
    pub inline fn length(self: Partition) usize {
        return self.ptr.len;
    }

    /// Read `buf.len` bytes at partition-relative `addr`.
    pub fn read(self: Partition, addr: u32, buf: []u8) falError![]u8 {
        if (buf.len == 0) return buf[0..0];
        const ret = c.fal_partition_read(self.ptr, addr, buf.ptr, buf.len);
        if (ret < 0) return falError.read_failed;
        return buf[0..@intCast(ret)];
    }

    /// Write `data` at partition-relative `addr`.
    pub fn write(self: Partition, addr: u32, data: []const u8) falError!usize {
        if (data.len == 0) return 0;
        const ret = c.fal_partition_write(self.ptr, addr, data.ptr, data.len);
        if (ret < 0) return falError.write_failed;
        return @intCast(ret);
    }

    /// Erase `size` bytes starting at partition-relative `addr`.
    pub fn erase(self: Partition, addr: u32, size: usize) falError!usize {
        if (size == 0) return 0;
        const ret = c.fal_partition_erase(self.ptr, addr, size);
        if (ret < 0) return falError.erase_failed;
        return @intCast(ret);
    }

    /// Erase the entire partition.
    pub fn eraseAll(self: Partition) falError!usize {
        const ret = c.fal_partition_erase_all(self.ptr);
        if (ret < 0) return falError.erase_failed;
        return @intCast(ret);
    }
};
