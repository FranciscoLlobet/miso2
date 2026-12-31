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

//! First-level Zig wrapper over FlashDB's Key-Value Database (KVDB) API.

const std = @import("std");
const core = @import("core.zig");
const c = core.c;

pub const Error = core.Error;
pub const fdbError = core.fdbError;
pub const Blob = core.Blob;
pub const LockFn = core.LockFn;
pub const UnlockFn = core.UnlockFn;

const fdbErrorMap = core.fdbErrorMap;

/// KV node lifecycle status (`fdb_kv_status_t`).
pub const KvStatus = enum(c_uint) {
    unused = c.FDB_KV_UNUSED,
    pre_write = c.FDB_KV_PRE_WRITE,
    write = c.FDB_KV_WRITE,
    pre_delete = c.FDB_KV_PRE_DELETE,
    deleted = c.FDB_KV_DELETED,
    err_hdr = c.FDB_KV_ERR_HDR,
};

/// Single default KV entry compatible with `struct fdb_default_kv_node`.
pub const DefaultKvNode = struct {
    raw: c.struct_fdb_default_kv_node,

    /// Construct a default KV node from a key and raw byte slice.
    pub fn fromSlice(key: [*:0]const u8, value: []const u8) DefaultKvNode {
        return .{
            .raw = .{
                .key = @constCast(key),
                .value = @constCast(@ptrCast(value.ptr)),
                .value_len = value.len,
            },
        };
    }

    /// Construct a default KV node from a key and null-terminated C string.
    pub fn fromString(key: [*:0]const u8, value: [*:0]const u8) DefaultKvNode {
        return fromSlice(key, std.mem.span(value));
    }
};

/// Default KV table descriptor (`struct fdb_default_kv`).
pub const DefaultKv = struct {
    raw: c.struct_fdb_default_kv,

    pub fn fromNodes(nodes: []DefaultKvNode) DefaultKv {
        return .{
            .raw = .{
                .kvs = if (nodes.len > 0) @ptrCast(nodes.ptr) else null,
                .num = nodes.len,
            },
        };
    }
};

/// Metadata descriptor for a stored KV entry (`struct fdb_kv`).
pub const Kv = struct {
    raw: c.struct_fdb_kv = std.mem.zeroes(c.struct_fdb_kv),

    pub inline fn status(self: *const Kv) KvStatus {
        return @enumFromInt(self.raw.status);
    }

    pub inline fn crcOk(self: *const Kv) bool {
        return self.raw.crc_is_ok;
    }

    pub inline fn name(self: *const Kv) []const u8 {
        const len: usize = @min(@as(usize, self.raw.name_len), core.kv_name_max);
        return self.raw.name[0..len];
    }

    pub inline fn valueLen(self: *const Kv) usize {
        return @intCast(self.raw.value_len);
    }

    pub inline fn totalLen(self: *const Kv) usize {
        return @intCast(self.raw.len);
    }

    pub inline fn startAddr(self: *const Kv) u32 {
        return self.raw.addr.start;
    }

    pub inline fn valueAddr(self: *const Kv) u32 {
        return self.raw.addr.value;
    }

    /// Bind this KV's flash location to a destination buffer `Blob`.
    pub inline fn toBlob(self: *Kv, buf: []u8) Blob {
        var blob = Blob.fromMutSlice(buf);
        _ = c.fdb_kv_to_blob(&self.raw, &blob.raw);
        return blob;
    }
};

/// Iterator walking every live KV pair in a `Kvdb`.
pub const KvIterator = struct {
    db: *Kvdb,
    raw: c.struct_fdb_kv_iterator = std.mem.zeroes(c.struct_fdb_kv_iterator),

    /// Advance to the next valid KV entry, or return `null` when complete.
    pub fn next(self: *KvIterator) ?Kv {
        if (!c.fdb_kv_iterate(&self.db.handle, &self.raw)) {
            return null;
        }
        return .{ .raw = self.raw.curr_kv };
    }

    pub inline fn count(self: *const KvIterator) u32 {
        return self.raw.iterated_cnt;
    }

    pub inline fn objectBytes(self: *const KvIterator) usize {
        return self.raw.iterated_obj_bytes;
    }

    pub inline fn valueBytes(self: *const KvIterator) usize {
        return self.raw.iterated_value_bytes;
    }
};

/// Structured first-level wrapper over `struct fdb_kvdb`.
pub const Kvdb = struct {
    const Self = @This();

    handle: c.struct_fdb_kvdb = std.mem.zeroes(c.struct_fdb_kvdb),

    /// Return a properly zero-initialized `Kvdb` ready for `control` / `init`.
    pub fn default() Self {
        return .{};
    }

    /// Raw parent `fdb_db_t` pointer (useful for `Blob.read` or lock callbacks).
    pub inline fn dbPtr(self: *Self) core.fdb_db_t {
        return &self.handle.parent;
    }

    pub inline fn isInitialized(self: *const Self) bool {
        return self.handle.parent.init_ok;
    }

    pub inline fn userData(self: *const Self) ?*anyopaque {
        return self.handle.parent.user_data;
    }

    // ------------------------------------------------------------------------
    // Control API (`fdb_kvdb_control`)
    // ------------------------------------------------------------------------

    /// Set logical sector size in bytes (must be called before `init`).
    pub inline fn setSectorSize(self: *Self, sec_size: u32) void {
        var val = sec_size;
        c.fdb_kvdb_control(&self.handle, c.FDB_KVDB_CTRL_SET_SEC_SIZE, &val);
    }

    /// Query the active sector size in bytes.
    pub inline fn getSectorSize(self: *Self) u32 {
        var val: u32 = 0;
        c.fdb_kvdb_control(&self.handle, c.FDB_KVDB_CTRL_GET_SEC_SIZE, &val);
        return val;
    }

    /// Register the database lock callback (must be called before `init`).
    pub inline fn setLock(self: *Self, lock_fn: LockFn) void {
        c.fdb_kvdb_control(&self.handle, c.FDB_KVDB_CTRL_SET_LOCK, @constCast(@ptrCast(lock_fn)));
    }

    /// Register the database unlock callback (must be called before `init`).
    pub inline fn setUnlock(self: *Self, unlock_fn: UnlockFn) void {
        c.fdb_kvdb_control(&self.handle, c.FDB_KVDB_CTRL_SET_UNLOCK, @constCast(@ptrCast(unlock_fn)));
    }

    /// Register both lock and unlock callbacks together.
    pub inline fn setLocks(self: *Self, lock_fn: LockFn, unlock_fn: UnlockFn) void {
        self.setLock(lock_fn);
        self.setUnlock(unlock_fn);
    }

    /// Prevent `init` from formatting an uninitialized/corrupt partition (must be called before `init`).
    pub inline fn setNotFormatable(self: *Self, not_formatable: bool) void {
        var val = not_formatable;
        c.fdb_kvdb_control(&self.handle, c.FDB_KVDB_CTRL_SET_NOT_FORMAT, &val);
    }

    // ------------------------------------------------------------------------
    // Lifecycle API
    // ------------------------------------------------------------------------

    /// Initialize and mount the KVDB on FAL partition `path`.
    pub fn init(
        self: *Self,
        name: [*:0]const u8,
        path: [*:0]const u8,
        default_kv: ?*DefaultKv,
        user_data: ?*anyopaque,
    ) fdbError!void {
        const def_ptr: ?*c.struct_fdb_default_kv = if (default_kv) |d| &d.raw else null;
        try fdbErrorMap(c.fdb_kvdb_init(&self.handle, name, path, def_ptr, user_data));
    }

    /// Deinitialize the KVDB handle.
    pub inline fn deinit(self: *Self) fdbError!void {
        try fdbErrorMap(c.fdb_kvdb_deinit(&self.handle));
    }

    /// Verify integrity of all sectors and KV CRCs in the database.
    pub inline fn check(self: *Self) fdbError!void {
        try fdbErrorMap(c.fdb_kvdb_check(&self.handle));
    }

    // ------------------------------------------------------------------------
    // Key-Value Operations
    // ------------------------------------------------------------------------

    /// Set a null-terminated string value (`null` deletes the key, matching `fdb_kv_set`).
    pub inline fn set(self: *Self, key: [*:0]const u8, value: ?[*:0]const u8) fdbError!void {
        if (!self.isInitialized()) return fdbError.not_initialized;
        try fdbErrorMap(c.fdb_kv_set(&self.handle, key, value));
    }

    /// Store raw byte slice `value` under `key`.
    pub fn setBlob(self: *Self, key: [*:0]const u8, value: []const u8) fdbError!void {
        if (!self.isInitialized()) return fdbError.not_initialized;
        var blob = Blob.fromSlice(value);
        try fdbErrorMap(c.fdb_kv_set_blob(&self.handle, key, &blob.raw));
    }

    /// Store a typed POD value `value` under `key`.
    pub inline fn setValue(self: *Self, comptime T: type, key: [*:0]const u8, value: *const T) fdbError!void {
        try self.setBlob(key, std.mem.asBytes(value));
    }

    /// Read the binary value stored under `key` into `buf`.
    /// Returns `null` if the key does not exist, or `Error.buffer_too_small` if
    /// the stored value exceeds `buf.len`.
    pub fn getBlob(self: *Self, key: [*:0]const u8, buf: []u8) fdbError!?[]u8 {
        if (!self.isInitialized()) return fdbError.not_initialized;
        var blob = Blob.fromMutSlice(buf);
        const read_len = c.fdb_kv_get_blob(&self.handle, key, &blob.raw);
        if (blob.savedLen() > buf.len) {
            return fdbError.buffer_too_small;
        }
        if (read_len == 0 and blob.savedLen() == 0) {
            // Distinguish missing key from an existing 0-byte KV value.
            if (self.getObj(key) == null) return null;
            return buf[0..0];
        }
        return buf[0..read_len];
    }

    /// Read a typed POD value of type `T` stored under `key`.
    /// Returns `null` if missing, or `Error.buffer_too_small` if stored length != `@sizeOf(T)`.
    pub fn getValue(self: *Self, comptime T: type, key: [*:0]const u8) fdbError!?T {
        var out: T = undefined;
        const slice = (try self.getBlob(key, std.mem.asBytes(&out))) orelse return null;
        if (slice.len != @sizeOf(T)) return fdbError.buffer_too_small;
        return out;
    }

    /// Look up KV metadata without copying its payload.
    pub fn getObj(self: *Self, key: [*:0]const u8) ?Kv {
        if (!self.isInitialized()) return null;
        var kv: Kv = .{};
        if (c.fdb_kv_get_obj(&self.handle, key, &kv.raw) == null) {
            return null;
        }
        return kv;
    }

    /// Read the value of a previously fetched `Kv` object into `buf`.
    pub fn readKv(self: *Self, kv: *Kv, buf: []u8) fdbError![]u8 {
        if (!self.isInitialized()) return fdbError.not_initialized;
        if (kv.valueLen() > buf.len) return fdbError.buffer_too_small;
        var blob = kv.toBlob(buf);
        const n = blob.read(self.dbPtr());
        return buf[0..n];
    }

    /// Delete `key` from the database.
    pub inline fn del(self: *Self, key: [*:0]const u8) fdbError!void {
        if (!self.isInitialized()) return fdbError.not_initialized;
        try fdbErrorMap(c.fdb_kv_del(&self.handle, key));
    }

    /// Reformat the KVDB partition and restore all configured default KV entries.
    pub inline fn setDefault(self: *Self) fdbError!void {
        if (!self.isInitialized()) return fdbError.not_initialized;
        try fdbErrorMap(c.fdb_kv_set_default(&self.handle));
    }

    /// Print all stored KV entries via `FDB_PRINT`.
    pub inline fn print(self: *Self) void {
        c.fdb_kv_print(&self.handle);
    }

    /// Create an iterator over all live KV entries in this database.
    pub fn iterator(self: *Self) KvIterator {
        var it: KvIterator = .{ .db = self };
        _ = c.fdb_kv_iterator_init(&self.handle, &it.raw);
        return it;
    }
};
