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

//! First-level Zig wrapper over FlashDB's Time-Series Database (TSDB) API.

const std = @import("std");
const core = @import("core.zig");
const c = core.c;

pub const Error = core.Error;
pub const fdbError = core.fdbError;
pub const Blob = core.Blob;
pub const LockFn = core.LockFn;
pub const UnlockFn = core.UnlockFn;
pub const Time = core.fdb_time_t;
pub const GetTimeFn = *const fn () callconv(.c) Time;
pub const TslCallback = *const fn (c.fdb_tsl_t, ?*anyopaque) callconv(.c) bool;

const fdbErrorMap = core.fdbErrorMap;

/// Time-series log entry status (`fdb_tsl_status_t`).
pub const TslStatus = enum(c_uint) {
    unused = c.FDB_TSL_UNUSED,
    pre_write = c.FDB_TSL_PRE_WRITE,
    write = c.FDB_TSL_WRITE,
    user_status1 = c.FDB_TSL_USER_STATUS1,
    deleted = c.FDB_TSL_DELETED,
    user_status2 = c.FDB_TSL_USER_STATUS2,
};

/// Metadata descriptor for a stored time-series log entry (`struct fdb_tsl`).
pub const Tsl = struct {
    raw: c.struct_fdb_tsl = std.mem.zeroes(c.struct_fdb_tsl),

    pub inline fn status(self: *const Tsl) TslStatus {
        return @enumFromInt(self.raw.status);
    }

    pub inline fn timestamp(self: *const Tsl) Time {
        return self.raw.time;
    }

    pub inline fn logLen(self: *const Tsl) usize {
        return @intCast(self.raw.log_len);
    }

    pub inline fn indexAddr(self: *const Tsl) u32 {
        return self.raw.addr.index;
    }

    pub inline fn logAddr(self: *const Tsl) u32 {
        return self.raw.addr.log;
    }

    /// Bind this TSL's flash location to a destination buffer `Blob`.
    pub inline fn toBlob(self: *Tsl, buf: []u8) Blob {
        var blob = Blob.fromMutSlice(buf);
        _ = c.fdb_tsl_to_blob(&self.raw, &blob.raw);
        return blob;
    }
};

/// Structured first-level wrapper over `struct fdb_tsdb`.
pub const Tsdb = struct {
    const Self = @This();

    handle: c.struct_fdb_tsdb = std.mem.zeroes(c.struct_fdb_tsdb),

    /// Return a properly zero-initialized `Tsdb` ready for `control` / `init`.
    pub fn default() Self {
        return .{};
    }

    /// Raw parent `fdb_db_t` pointer.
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
    // Control API (`fdb_tsdb_control`)
    // ------------------------------------------------------------------------

    /// Set logical sector size in bytes (must be called before `init`).
    pub inline fn setSectorSize(self: *Self, sec_size: u32) void {
        var val = sec_size;
        c.fdb_tsdb_control(&self.handle, c.FDB_TSDB_CTRL_SET_SEC_SIZE, &val);
    }

    /// Query the active sector size in bytes.
    pub inline fn getSectorSize(self: *Self) u32 {
        var val: u32 = 0;
        c.fdb_tsdb_control(&self.handle, c.FDB_TSDB_CTRL_GET_SEC_SIZE, &val);
        return val;
    }

    /// Register the database lock callback (must be called before `init`).
    pub inline fn setLock(self: *Self, lock_fn: LockFn) void {
        c.fdb_tsdb_control(&self.handle, c.FDB_TSDB_CTRL_SET_LOCK, @constCast(@ptrCast(lock_fn)));
    }

    /// Register the database unlock callback (must be called before `init`).
    pub inline fn setUnlock(self: *Self, unlock_fn: UnlockFn) void {
        c.fdb_tsdb_control(&self.handle, c.FDB_TSDB_CTRL_SET_UNLOCK, @constCast(@ptrCast(unlock_fn)));
    }

    /// Register both lock and unlock callbacks together.
    pub inline fn setLocks(self: *Self, lock_fn: LockFn, unlock_fn: UnlockFn) void {
        self.setLock(lock_fn);
        self.setUnlock(unlock_fn);
    }

    /// Prevent `init` from formatting an uninitialized/corrupt partition (must be called before `init`).
    pub inline fn setNotFormatable(self: *Self, not_formatable: bool) void {
        var val = not_formatable;
        c.fdb_tsdb_control(&self.handle, c.FDB_TSDB_CTRL_SET_NOT_FORMAT, &val);
    }

    /// Enable or disable ring-buffer rollover when full (must be called after `init`).
    pub inline fn setRollover(self: *Self, rollover: bool) void {
        var val = rollover;
        c.fdb_tsdb_control(&self.handle, c.FDB_TSDB_CTRL_SET_ROLLOVER, &val);
    }

    /// Query current rollover setting.
    pub inline fn getRollover(self: *Self) bool {
        var val: bool = false;
        c.fdb_tsdb_control(&self.handle, c.FDB_TSDB_CTRL_GET_ROLLOVER, &val);
        return val;
    }

    /// Query the timestamp of the most recently appended log entry.
    pub inline fn getLastTime(self: *Self) Time {
        var val: Time = 0;
        c.fdb_tsdb_control(&self.handle, c.FDB_TSDB_CTRL_GET_LAST_TIME, &val);
        return val;
    }

    // ------------------------------------------------------------------------
    // Lifecycle API
    // ------------------------------------------------------------------------

    /// Initialize and mount the TSDB on FAL partition `path`.
    pub fn init(
        self: *Self,
        name: [*:0]const u8,
        path: [*:0]const u8,
        get_time: GetTimeFn,
        max_len: usize,
        user_data: ?*anyopaque,
    ) fdbError!void {
        try fdbErrorMap(c.fdb_tsdb_init(&self.handle, name, path, get_time, max_len, user_data));
    }

    /// Deinitialize the TSDB handle.
    pub inline fn deinit(self: *Self) fdbError!void {
        try fdbErrorMap(c.fdb_tsdb_deinit(&self.handle));
    }

    // ------------------------------------------------------------------------
    // Time-Series Log Operations
    // ------------------------------------------------------------------------

    /// Append a binary log payload using the configured `get_time` callback.
    pub fn append(self: *Self, data: []const u8) fdbError!void {
        if (!self.isInitialized()) return fdbError.not_initialized;
        var blob = Blob.fromSlice(data);
        try fdbErrorMap(c.fdb_tsl_append(&self.handle, &blob.raw));
    }

    /// Append a binary log payload with an explicit monotonic timestamp.
    pub fn appendWithTs(self: *Self, data: []const u8, ts: Time) fdbError!void {
        if (!self.isInitialized()) return fdbError.not_initialized;
        var blob = Blob.fromSlice(data);
        try fdbErrorMap(c.fdb_tsl_append_with_ts(&self.handle, &blob.raw, ts));
    }

    /// Append a typed POD record using `get_time`.
    pub inline fn appendValue(self: *Self, comptime T: type, value: *const T) fdbError!void {
        try self.append(std.mem.asBytes(value));
    }

    /// Append a typed POD record with an explicit monotonic timestamp.
    pub inline fn appendValueWithTs(self: *Self, comptime T: type, value: *const T, ts: Time) fdbError!void {
        try self.appendWithTs(std.mem.asBytes(value), ts);
    }

    /// Read a TSL entry's stored payload into `buf`.
    pub fn readTsl(self: *Self, tsl: *Tsl, buf: []u8) fdbError![]u8 {
        if (!self.isInitialized()) return fdbError.not_initialized;
        if (tsl.logLen() > buf.len) return fdbError.buffer_too_small;
        var blob = tsl.toBlob(buf);
        const n = blob.read(self.dbPtr());
        return buf[0..n];
    }

    /// Advance a TSL entry's status bits (e.g. `.user_status1` or `.deleted`).
    pub inline fn setStatus(self: *Self, tsl: *Tsl, status: TslStatus) fdbError!void {
        if (!self.isInitialized()) return fdbError.not_initialized;
        try fdbErrorMap(c.fdb_tsl_set_status(&self.handle, &tsl.raw, @intFromEnum(status)));
    }

    /// Count TSL entries in `[from, to]` matching `status`.
    pub inline fn queryCount(self: *Self, from: Time, to: Time, status: TslStatus) usize {
        return c.fdb_tsl_query_count(&self.handle, from, to, @intFromEnum(status));
    }

    /// Erase and reset all TSDB sectors.
    pub inline fn clean(self: *Self) void {
        c.fdb_tsl_clean(&self.handle);
    }

    // ------------------------------------------------------------------------
    // Iteration API (raw C callback & typed Zig trampoline)
    // ------------------------------------------------------------------------

    pub inline fn iter(self: *Self, cb: TslCallback, cb_arg: ?*anyopaque) void {
        c.fdb_tsl_iter(&self.handle, cb, cb_arg);
    }

    pub inline fn iterReverse(self: *Self, cb: TslCallback, cb_arg: ?*anyopaque) void {
        c.fdb_tsl_iter_reverse(&self.handle, cb, cb_arg);
    }

    pub inline fn iterByTime(self: *Self, from: Time, to: Time, cb: TslCallback, cb_arg: ?*anyopaque) void {
        c.fdb_tsl_iter_by_time(&self.handle, from, to, cb, cb_arg);
    }

    fn makeTrampoline(comptime Context: type, comptime callback: fn (*Context, *Tsl) bool) TslCallback {
        return struct {
            fn call(raw_tsl: c.fdb_tsl_t, arg: ?*anyopaque) callconv(.c) bool {
                const ctx: *Context = @ptrCast(@alignCast(arg.?));
                var tsl: Tsl = .{ .raw = raw_tsl.* };
                return callback(ctx, &tsl);
            }
        }.call;
    }

    /// Iterate forward through all TSL records with a type-safe Zig callback.
    /// Return `true` from `callback` to stop iteration early.
    pub fn iterWith(
        self: *Self,
        comptime Context: type,
        ctx: *Context,
        comptime callback: fn (*Context, *Tsl) bool,
    ) void {
        self.iter(makeTrampoline(Context, callback), @ptrCast(ctx));
    }

    /// Iterate in reverse order through all TSL records with a type-safe Zig callback.
    pub fn iterReverseWith(
        self: *Self,
        comptime Context: type,
        ctx: *Context,
        comptime callback: fn (*Context, *Tsl) bool,
    ) void {
        self.iterReverse(makeTrampoline(Context, callback), @ptrCast(ctx));
    }

    /// Iterate through TSL records with timestamps in `[from, to]`.
    pub fn iterByTimeWith(
        self: *Self,
        from: Time,
        to: Time,
        comptime Context: type,
        ctx: *Context,
        comptime callback: fn (*Context, *Tsl) bool,
    ) void {
        self.iterByTime(from, to, makeTrampoline(Context, callback), @ptrCast(ctx));
    }
};
