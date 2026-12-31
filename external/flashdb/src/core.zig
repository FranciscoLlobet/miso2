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

//! Shared FlashDB types, error mapping, blob facade, and utilities.

const std = @import("std");

pub const c = @import("c.zig").c;

/// Error set mapped from FlashDB `fdb_err_t` plus Zig wrapper safety checks.
pub const fdbError = error{
    erase_err,
    read_err,
    write_err,
    part_not_found,
    kv_name_err,
    kv_name_exist,
    saved_full,
    init_failed,
    not_initialized,
    not_found,
    buffer_too_small,
    invalid_argument,
    unknown_error,
};
pub const Error = fdbError;

/// Raw C handle aliases shared across KVDB and TSDB modules.
pub const fdb_err_t = c.fdb_err_t;
pub const fdb_db_t = c.fdb_db_t;
pub const fdb_blob_t = c.fdb_blob_t;
pub const fdb_time_t = c.fdb_time_t;
pub const fdb_get_time = c.fdb_get_time;

/// Database mutex lock/unlock callback signatures passed to `fdb_*_control`.
pub const LockFn = *const fn (fdb_db_t) callconv(.c) void;
pub const UnlockFn = *const fn (fdb_db_t) callconv(.c) void;

/// FlashDB database kind.
pub const DbType = enum(c_uint) {
    kv = c.FDB_DB_TYPE_KV,
    ts = c.FDB_DB_TYPE_TS,
};

/// Flash sector store lifecycle state.
pub const SectorStoreStatus = enum(c_uint) {
    unused = c.FDB_SECTOR_STORE_UNUSED,
    empty = c.FDB_SECTOR_STORE_EMPTY,
    using = c.FDB_SECTOR_STORE_USING,
    full = c.FDB_SECTOR_STORE_FULL,
};

/// Flash sector dirty state.
pub const SectorDirtyStatus = enum(c_uint) {
    unused = c.FDB_SECTOR_DIRTY_UNUSED,
    clean = c.FDB_SECTOR_DIRTY_FALSE,
    dirty = c.FDB_SECTOR_DIRTY_TRUE,
    gc = c.FDB_SECTOR_DIRTY_GC,
};

/// FlashDB software version string (e.g. `"2.2.0"`).
pub const sw_version: []const u8 = c.FDB_SW_VERSION;

/// FlashDB numeric software version (e.g. `0x20200`).
pub const sw_version_num: u32 = c.FDB_SW_VERSION_NUM;

/// Configured flash write granularity in bits (`FDB_WRITE_GRAN`).
pub const write_gran_bits: u32 = c.FDB_WRITE_GRAN;

/// Maximum KV key name length in bytes (`FDB_KV_NAME_MAX`).
pub const kv_name_max: usize = c.FDB_KV_NAME_MAX;

/// Map a FlashDB `fdb_err_t` status code into a Zig error union.
pub inline fn fdbErrorMap(status: fdb_err_t) fdbError!void {
    return switch (status) {
        c.FDB_NO_ERR => {},
        c.FDB_ERASE_ERR => fdbError.erase_err,
        c.FDB_READ_ERR => fdbError.read_err,
        c.FDB_WRITE_ERR => fdbError.write_err,
        c.FDB_PART_NOT_FOUND => fdbError.part_not_found,
        c.FDB_KV_NAME_ERR => fdbError.kv_name_err,
        c.FDB_KV_NAME_EXIST => fdbError.kv_name_exist,
        c.FDB_SAVED_FULL => fdbError.saved_full,
        c.FDB_INIT_FAILED => fdbError.init_failed,
        else => fdbError.unknown_error,
    };
}
pub const mapErr = fdbErrorMap;

/// Compute FlashDB's IEEE 802.3 CRC-32 over `data` starting from `seed`.
pub inline fn calcCrc32(seed: u32, data: []const u8) u32 {
    return c.fdb_calc_crc32(seed, data.ptr, data.len);
}

/// First-level wrapper over `struct fdb_blob`.
pub const Blob = struct {
    raw: c.struct_fdb_blob = std.mem.zeroes(c.struct_fdb_blob),

    /// Create a read-only blob pointing to `data` (for KVDB/TSDB writes).
    pub inline fn fromSlice(data: []const u8) Blob {
        var blob: Blob = .{};
        _ = c.fdb_blob_make(&blob.raw, data.ptr, data.len);
        return blob;
    }

    /// Create a writable blob pointing to `buf` (for KVDB/TSDB reads).
    pub inline fn fromMutSlice(buf: []u8) Blob {
        var blob: Blob = .{};
        _ = c.fdb_blob_make(&blob.raw, buf.ptr, buf.len);
        return blob;
    }

    /// Create a blob pointing to a typed value's raw byte representation.
    pub inline fn fromValue(comptime T: type, value: *const T) Blob {
        return fromSlice(std.mem.asBytes(value));
    }

    /// Create a writable blob pointing to a typed destination's raw bytes.
    pub inline fn fromMutValue(comptime T: type, out: *T) Blob {
        return fromMutSlice(std.mem.asBytes(out));
    }

    /// Full byte length stored in flash as populated by FlashDB after a lookup/read.
    pub inline fn savedLen(self: *const Blob) usize {
        return self.raw.saved.len;
    }

    /// Saved flash data address populated by `fdb_kv_to_blob` / `fdb_tsl_to_blob`.
    pub inline fn savedAddr(self: *const Blob) u32 {
        return self.raw.saved.addr;
    }

    /// Saved flash metadata/index address.
    pub inline fn savedMetaAddr(self: *const Blob) u32 {
        return self.raw.saved.meta_addr;
    }

    /// Read the blob payload referenced by `self.raw.saved` from `db` into `self.raw.buf`.
    pub inline fn read(self: *Blob, db: fdb_db_t) usize {
        return c.fdb_blob_read(db, &self.raw);
    }
};
