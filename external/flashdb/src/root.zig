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

//! First-level Zig facade over Armink's FlashDB (`external/flashdb/FlashDB`).
//!
//! Structured after `external/cmsis-rtx`, `external/paho.mqtt.embedded-c`, and
//! `fatfs.zig`: RTOS-agnostic, allocation-free, error-mapped wrappers over the
//! FlashDB KVDB, TSDB, Blob, and FAL C APIs.

const std = @import("std");
const builtin = @import("builtin");

pub const core = @import("core.zig");
pub const c = core.c;
pub const kvdb = @import("kvdb.zig");
pub const tsdb = @import("tsdb.zig");
pub const fal = @import("fal.zig");

// Core re-exports
pub const fdbError = core.fdbError;
pub const Error = core.Error;
pub const fdbErrorMap = core.fdbErrorMap;
pub const mapErr = core.mapErr;
pub const Blob = core.Blob;
pub const DbType = core.DbType;
pub const SectorStoreStatus = core.SectorStoreStatus;
pub const SectorDirtyStatus = core.SectorDirtyStatus;
pub const LockFn = core.LockFn;
pub const UnlockFn = core.UnlockFn;
pub const calcCrc32 = core.calcCrc32;
pub const sw_version = core.sw_version;
pub const sw_version_num = core.sw_version_num;
pub const write_gran_bits = core.write_gran_bits;
pub const kv_name_max = core.kv_name_max;

// KVDB re-exports
pub const Kvdb = kvdb.Kvdb;
pub const Kv = kvdb.Kv;
pub const KvIterator = kvdb.KvIterator;
pub const KvStatus = kvdb.KvStatus;
pub const DefaultKvNode = kvdb.DefaultKvNode;
pub const DefaultKv = kvdb.DefaultKv;

// TSDB re-exports
pub const Tsdb = tsdb.Tsdb;
pub const Tsl = tsdb.Tsl;
pub const TslStatus = tsdb.TslStatus;
pub const TslCallback = tsdb.TslCallback;
pub const Time = tsdb.Time;
pub const GetTimeFn = tsdb.GetTimeFn;

// FAL re-exports
pub const falError = fal.falError;
pub const FalFlashDev = fal.FlashDev;
pub const FalPartition = fal.Partition;

// ============================================================================
// Host Unit Tests (in-memory FAL mock exercising KVDB & TSDB wrappers)
// ============================================================================

const MockFal = if (builtin.is_test) struct {
    const sector_size: usize = 4096;
    const part_sectors: usize = 4;
    const part_size: usize = sector_size * part_sectors;
    const total_size: usize = part_size * 2; // kvdb0 + tsdb0
    const write_gran_bytes: usize = @max(1, c.FDB_WRITE_GRAN / 8);

    var mem: [total_size]u8 = [_]u8{0xFF} ** total_size;

    const mock_dev: c.struct_fal_flash_dev = blk: {
        var d: c.struct_fal_flash_dev = std.mem.zeroes(c.struct_fal_flash_dev);
        const name = "mock_flash";
        @memcpy(d.name[0..name.len], name);
        d.addr = 0;
        d.len = total_size;
        d.blk_size = sector_size;
        d.write_gran = c.FDB_WRITE_GRAN;
        break :blk d;
    };

    const mock_kv_part: c.struct_fal_partition = blk: {
        var p: c.struct_fal_partition = std.mem.zeroes(c.struct_fal_partition);
        const pname = "kvdb0";
        const fname = "mock_flash";
        @memcpy(p.name[0..pname.len], pname);
        @memcpy(p.flash_name[0..fname.len], fname);
        p.offset = 0;
        p.len = part_size;
        break :blk p;
    };

    const mock_ts_part: c.struct_fal_partition = blk: {
        var p: c.struct_fal_partition = std.mem.zeroes(c.struct_fal_partition);
        const pname = "tsdb0";
        const fname = "mock_flash";
        @memcpy(p.name[0..pname.len], pname);
        @memcpy(p.flash_name[0..fname.len], fname);
        p.offset = part_size;
        p.len = part_size;
        break :blk p;
    };

    fn reset() void {
        @memset(&mem, 0xFF);
    }

    export fn fal_init() callconv(.c) c_int {
        return 2;
    }

    export fn fal_flash_device_find(name: [*c]const u8) callconv(.c) ?*const c.struct_fal_flash_dev {
        if (name == null) return null;
        if (std.mem.eql(u8, std.mem.span(name), "mock_flash")) return &mock_dev;
        return null;
    }

    export fn fal_partition_find(name: [*c]const u8) callconv(.c) ?*const c.struct_fal_partition {
        if (name == null) return null;
        const s = std.mem.span(name);
        if (std.mem.eql(u8, s, "kvdb0")) return &mock_kv_part;
        if (std.mem.eql(u8, s, "tsdb0")) return &mock_ts_part;
        return null;
    }

    export fn fal_partition_read(
        part: ?*const c.struct_fal_partition,
        addr: u32,
        buf: [*c]u8,
        size: usize,
    ) callconv(.c) c_int {
        const p = part orelse return -1;
        if (buf == null) return -1;
        if (addr + size > p.len) return -1;
        const base: usize = @intCast(p.offset);
        @memcpy(buf[0..size], mem[base + addr .. base + addr + size]);
        return @intCast(size);
    }

    export fn fal_partition_write(
        part: ?*const c.struct_fal_partition,
        addr: u32,
        buf: [*c]const u8,
        size: usize,
    ) callconv(.c) c_int {
        const p = part orelse return -1;
        if (buf == null) return -1;
        if (addr + size > p.len) return -1;
        if ((addr % write_gran_bytes) != 0 or (size % write_gran_bytes) != 0) return -1;
        const base: usize = @intCast(p.offset);
        // Enforce NOR-flash 1 -> 0 bit transition semantics.
        for (0..size) |i| {
            mem[base + addr + i] &= buf[i];
        }
        return @intCast(size);
    }

    export fn fal_partition_erase(
        part: ?*const c.struct_fal_partition,
        addr: u32,
        size: usize,
    ) callconv(.c) c_int {
        const p = part orelse return -1;
        if (addr + size > p.len) return -1;
        const base: usize = @intCast(p.offset);
        const start = (addr / sector_size) * sector_size;
        const end = ((addr + size + sector_size - 1) / sector_size) * sector_size;
        @memset(mem[base + start .. base + @min(end, p.len)], 0xFF);
        return @intCast(size);
    }
} else struct {};

comptime {
    if (builtin.is_test) {
        _ = &MockFal.fal_init;
        _ = &MockFal.fal_flash_device_find;
        _ = &MockFal.fal_partition_find;
        _ = &MockFal.fal_partition_read;
        _ = &MockFal.fal_partition_write;
        _ = &MockFal.fal_partition_erase;
    }
}

test "calcCrc32 matches IEEE 802.3 known-answer vector" {
    try std.testing.expectEqual(@as(u32, 0xCBF4_3926), calcCrc32(0, "123456789"));
}

test "Kvdb wrapper supports defaults, typed values, blobs, iteration, checks, and lock hooks" {
    MockFal.reset();

    const LockCounters = struct {
        locks: u32 = 0,
        unlocks: u32 = 0,

        fn lock(db: core.fdb_db_t) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(db.*.user_data.?));
            self.locks += 1;
        }

        fn unlock(db: core.fdb_db_t) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(db.*.user_data.?));
            self.unlocks += 1;
        }
    };

    var counters: LockCounters = .{};
    var default_boot: u32 = 1;
    var default_nodes = [_]DefaultKvNode{
        DefaultKvNode.fromString("device", "miso2"),
        DefaultKvNode.fromSlice("boot_count", std.mem.asBytes(&default_boot)),
    };
    var defaults = DefaultKv.fromNodes(&default_nodes);

    var db = Kvdb.default();
    db.setLocks(LockCounters.lock, LockCounters.unlock);
    try db.init("env", "kvdb0", &defaults, &counters);
    defer db.deinit() catch {};

    try std.testing.expect(db.isInitialized());
    try std.testing.expectEqual(@as(u32, 4096), db.getSectorSize());
    try std.testing.expect(counters.locks > 0);
    try std.testing.expectEqual(counters.locks, counters.unlocks);

    // Verify seeded defaults.
    var buf: [32]u8 = undefined;
    const dev_name = (try db.getBlob("device", &buf)).?;
    try std.testing.expectEqualStrings("miso2", dev_name);
    try std.testing.expectEqual(@as(?u32, 1), try db.getValue(u32, "boot_count"));

    // Detect buffer_too_small instead of silently returning truncated bytes.
    var tiny: [2]u8 = undefined;
    try std.testing.expectError(fdbError.buffer_too_small, db.getBlob("device", &tiny));

    // Missing key returns null.
    try std.testing.expect((try db.getBlob("does_not_exist", &buf)) == null);

    // Update typed value and string key.
    const next_boot: u32 = 42;
    try db.setValue(u32, "boot_count", &next_boot);
    try db.set("broker", "broker.emqx.io");
    try std.testing.expectEqual(@as(?u32, 42), try db.getValue(u32, "boot_count"));

    // Inspect metadata via getObj + readKv.
    var obj = db.getObj("broker").?;
    try std.testing.expect(obj.crcOk());
    try std.testing.expectEqual(KvStatus.write, obj.status());
    try std.testing.expectEqualStrings("broker", obj.name());
    const broker_val = try db.readKv(&obj, &buf);
    try std.testing.expectEqualStrings("broker.emqx.io", broker_val);

    // Iterate over all live KV entries.
    var it = db.iterator();
    var seen: usize = 0;
    while (it.next()) |kv| {
        try std.testing.expect(kv.crcOk());
        seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), seen);
    try std.testing.expectEqual(@as(u32, 3), it.count());

    // Integrity check, delete, and reset to defaults.
    try db.check();
    try db.del("broker");
    try std.testing.expect(db.getObj("broker") == null);

    try db.setDefault();
    try std.testing.expectEqual(@as(?u32, 1), try db.getValue(u32, "boot_count"));
    try std.testing.expectEqual(counters.locks, counters.unlocks);
}

test "Tsdb wrapper supports append, typed iteration, range queries, status updates, and clean" {
    MockFal.reset();

    const Clock = struct {
        var now: Time = 1000;
        fn get() callconv(.c) Time {
            now += 10;
            return now;
        }
    };
    Clock.now = 1000;

    const Sample = extern struct {
        seq: u32,
        temp_mc: i32,
    };

    var db = Tsdb.default();
    try db.init("log", "tsdb0", Clock.get, 128, null);
    defer db.deinit() catch {};

    try std.testing.expect(db.isInitialized());
    try std.testing.expect(db.getRollover());

    const s1: Sample = .{ .seq = 1, .temp_mc = 21500 };
    const s2: Sample = .{ .seq = 2, .temp_mc = 22100 };
    const s3: Sample = .{ .seq = 3, .temp_mc = 23000 };

    try db.appendValue(Sample, &s1); // ts = 1010
    try db.appendValue(Sample, &s2); // ts = 1020
    try db.appendValueWithTs(Sample, &s3, 1050);

    try std.testing.expectEqual(@as(Time, 1050), db.getLastTime());
    try std.testing.expectEqual(@as(usize, 3), db.queryCount(1000, 1100, .write));
    try std.testing.expectEqual(@as(usize, 2), db.queryCount(1000, 1025, .write));

    const CollectCtx = struct {
        db: *Tsdb,
        seqs: [4]u32 = .{ 0, 0, 0, 0 },
        count: usize = 0,
        mark_first: bool = false,

        fn onEntry(self: *@This(), tsl: *Tsl) bool {
            var raw: [@sizeOf(Sample)]u8 = undefined;
            const bytes = self.db.readTsl(tsl, &raw) catch return true;
            const sample = std.mem.bytesToValue(Sample, bytes[0..@sizeOf(Sample)]);
            self.seqs[self.count] = sample.seq;
            self.count += 1;
            if (self.mark_first and self.count == 1) {
                self.db.setStatus(tsl, .user_status1) catch {};
            }
            return false;
        }
    };

    // Forward iteration + mark first entry as user_status1.
    var fwd: CollectCtx = .{ .db = &db, .mark_first = true };
    db.iterWith(CollectCtx, &fwd, CollectCtx.onEntry);
    try std.testing.expectEqual(@as(usize, 3), fwd.count);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, fwd.seqs[0..3]);
    try std.testing.expectEqual(@as(usize, 1), db.queryCount(1000, 1100, .user_status1));

    // Reverse iteration.
    var rev: CollectCtx = .{ .db = &db };
    db.iterReverseWith(CollectCtx, &rev, CollectCtx.onEntry);
    try std.testing.expectEqual(@as(usize, 3), rev.count);
    try std.testing.expectEqualSlices(u32, &.{ 3, 2, 1 }, rev.seqs[0..3]);

    // Time-bounded query.
    var sub: CollectCtx = .{ .db = &db };
    db.iterByTimeWith(1015, 1050, CollectCtx, &sub, CollectCtx.onEntry);
    try std.testing.expectEqual(@as(usize, 2), sub.count);
    try std.testing.expectEqualSlices(u32, &.{ 2, 3 }, sub.seqs[0..2]);

    // Clean removes all entries.
    db.clean();
    try std.testing.expectEqual(@as(usize, 0), db.queryCount(0, 2000, .write));
}
