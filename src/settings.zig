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

//! Persistent Application Settings Service backed by FlashDB KVDB.
//!
//! Stores runtime configuration (SNTP/NTP URI, MQTT broker URI, MQTT client ID,
//! boot counter, etc.) on the board's `"settings"` FAL partition without any
//! dynamic memory allocation.
//!
//! Initialization guarantees:
//! - On a blank (`0xFF`) or newly provisioned flash partition, `init()`
//!   automatically lets FlashDB format the KVDB sectors and seed every default
//!   setting.
//! - On an existing partition from an older firmware version missing newer
//!   keys, `ensureDefaults()` fills in only the missing keys without erasing
//!   existing user settings.
//! - If a partition is corrupted or fails integrity check, `init()` can recover
//!   automatically via `formatAndSeedDefaults()` (or callers can inspect the
//!   mount state explicitly via `InitStatus`).

const std = @import("std");
const builtin = @import("builtin");
const flashdb = @import("flashdb");

pub const partition_name: [*:0]const u8 = "settings";
pub const db_name: [*:0]const u8 = "settings";

/// Maximum supported URI string length in bytes (excluding optional terminator).
pub const max_uri_len: usize = 128;

/// Maximum supported MQTT client ID length in bytes.
pub const max_client_id_len: usize = 64;

/// Schema version stored in KVDB to detect uninitialized partitions cleanly.
pub const schema_version: u32 = 1;

/// Well-known setting keys stored in the KVDB.
pub const Keys = struct {
    pub const schema_ver: [*:0]const u8 = "schema_ver";
    pub const boot_count: [*:0]const u8 = "boot_count";
    pub const sntp_uri: [*:0]const u8 = "sntp_uri";
    pub const mqtt_uri: [*:0]const u8 = "mqtt_uri";
    pub const mqtt_client_id: [*:0]const u8 = "mqtt_client_id";
    /// Raw 32-byte NIST P-256 device private scalar managed by `device_key.zig`.
    pub const ec_priv_key: [*:0]const u8 = "ec_priv_key";
    /// Raw 65-byte uncompressed SEC1 NIST P-256 device public point (`0x04 || X || Y`).
    pub const ec_pub_key: [*:0]const u8 = "ec_pub_key";
    /// Optional runtime 91-byte P-256 SPKI DER firmware verification public key managed by `fw_key.zig`
    /// (overrides or supplements the compile-time embedded bootstrap public key).
    pub const fw_pub_key: [*:0]const u8 = "fw_pub_key";
};

/// Factory default values used when initializing a fresh/blank partition or
/// backfilling newly added keys.
pub const Defaults = struct {
    pub const sntp_uri = "ntp://pool.ntp.org:123";
    pub const mqtt_uri = "mqtt://broker.emqx.io:1883";
    pub const mqtt_client_id = "miso2";
    pub const boot_count: u32 = 0;
};

pub const SettingsError = flashdb.fdbError || error{
    invalid_uri,
    lock_init_failed,
};

/// Outcome reported by `SettingsStore.init()`.
pub const InitStatus = enum {
    /// Mounted an already-initialized settings partition (all keys present).
    mounted_existing,
    /// Mounted an existing partition and backfilled one or more missing default keys.
    migrated_defaults,
    /// Partition was blank/uninitialized (or corrupt and recovered); formatted and seeded defaults.
    initialized_fresh,
};

/// Target RTX mutex adapter for freestanding Cortex-M builds.
pub fn RtxLockAdapter(comptime name: [*:0]const u8) type {
    const rtx = @import("cmsis_rtx");

    return struct {
        extern fn osKernelGetState() callconv(.c) i32;

        mutex: rtx.StaticMutex(name) = undefined,
        ready: bool = false,

        pub fn init(self: *@This()) SettingsError!void {
            if (self.ready) return;
            self.mutex.new(rtx.mutex.osMutexPrioInherit) catch return SettingsError.lock_init_failed;
            self.ready = true;
        }

        pub fn acquire(self: *@This()) void {
            if (!self.ready) return;
            if (osKernelGetState() != @intFromEnum(rtx.kernel.osKernelState.osKernelRunning)) return;
            self.mutex.acquire(rtx.osWaitForever) catch {};
        }

        pub fn release(self: *@This()) void {
            if (!self.ready) return;
            if (osKernelGetState() != @intFromEnum(rtx.kernel.osKernelState.osKernelRunning)) return;
            self.mutex.release() catch {};
        }
    };
}

/// No-op lock adapter for single-threaded host unit tests.
pub const NoopLockAdapter = struct {
    pub fn init(_: *@This()) SettingsError!void {}
    pub fn acquire(_: *@This()) void {}
    pub fn release(_: *@This()) void {}
};

/// Generic FlashDB KVDB settings store parameterized over a lock adapter.
pub fn SettingsStore(comptime LockAdapter: type) type {
    return struct {
        const Self = @This();

        db: flashdb.Kvdb = flashdb.Kvdb.default(),
        lock_ctx: LockAdapter = .{},
        initialized: bool = false,

        var default_schema_ver: u32 = schema_version;
        var default_boot_count: u32 = Defaults.boot_count;

        fn makeDefaultNodes() [5]flashdb.DefaultKvNode {
            return .{
                flashdb.DefaultKvNode.fromSlice(Keys.schema_ver, std.mem.asBytes(&default_schema_ver)),
                flashdb.DefaultKvNode.fromSlice(Keys.boot_count, std.mem.asBytes(&default_boot_count)),
                flashdb.DefaultKvNode.fromSlice(Keys.sntp_uri, Defaults.sntp_uri),
                flashdb.DefaultKvNode.fromSlice(Keys.mqtt_uri, Defaults.mqtt_uri),
                flashdb.DefaultKvNode.fromSlice(Keys.mqtt_client_id, Defaults.mqtt_client_id),
            };
        }

        fn lockCb(raw_db: flashdb.core.fdb_db_t) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(raw_db.*.user_data.?));
            self.lock_ctx.acquire();
        }

        fn unlockCb(raw_db: flashdb.core.fdb_db_t) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(raw_db.*.user_data.?));
            self.lock_ctx.release();
        }

        pub fn default() Self {
            return .{};
        }

        pub inline fn isInitialized(self: *const Self) bool {
            return self.initialized and self.db.isInitialized();
        }

        /// Check whether the underlying `"settings"` partition already contains a
        /// valid, initialized KVDB without formatting it.
        pub fn isPartitionInitialized(self: *Self, part_name: [*:0]const u8) bool {
            if (self.isInitialized()) return true;

            self.lock_ctx.init() catch return false;

            var probe = flashdb.Kvdb.default();
            probe.setLocks(lockCb, unlockCb);
            probe.setNotFormatable(true);
            probe.init(db_name, part_name, null, self) catch return false;
            defer probe.deinit() catch {};

            probe.check() catch return false;
            return probe.getObj(Keys.schema_ver) != null;
        }

        /// Initialize and mount the settings KVDB on `part_name`.
        ///
        /// Behavior:
        /// 1. Attempts a non-destructive mount (`not_formatable = true`) + integrity check.
        /// 2. If the partition is unformatted, blank (`0xFF`), or corrupt, automatically
        ///    mounts in format-enabled mode, formats sectors if needed, and seeds defaults.
        /// 3. If the partition was already valid but missing any default keys (e.g. after
        ///    a firmware upgrade adding a new key), backfills only the missing keys without
        ///    overwriting existing settings.
        pub fn initOnPartition(self: *Self, part_name: [*:0]const u8) SettingsError!InitStatus {
            if (self.isInitialized()) return .mounted_existing;

            try self.lock_ctx.init();

            var default_nodes = makeDefaultNodes();
            var default_kv = flashdb.DefaultKv.fromNodes(&default_nodes);

            // Step 1: Try non-destructive mount first so we know whether the
            // partition was already formatted and intact.
            self.db = flashdb.Kvdb.default();
            self.db.setLocks(lockCb, unlockCb);
            self.db.setNotFormatable(true);

            const existing_ok = blk: {
                self.db.init(db_name, part_name, &default_kv, self) catch break :blk false;
                self.db.check() catch {
                    _ = self.db.deinit() catch {};
                    break :blk false;
                };
                break :blk true;
            };

            if (existing_ok) {
                self.initialized = true;
                const had_schema = self.db.getObj(Keys.schema_ver) != null;
                const added_any = try self.ensureDefaults();
                if (!had_schema) return .initialized_fresh;
                return if (added_any) .migrated_defaults else .mounted_existing;
            }

            // Step 2: Partition is uninitialized (blank 0xFF) or failed integrity check.
            // Re-open with formatting enabled and seed defaults.
            self.db = flashdb.Kvdb.default();
            self.db.setLocks(lockCb, unlockCb);
            try self.db.init(db_name, part_name, &default_kv, self);
            self.initialized = true;

            // Ensure every default key is present even if FlashDB recovered
            // partially formatted sectors without re-seeding default_kv.
            if (self.db.getObj(Keys.schema_ver) == null) {
                try self.db.setDefault();
            } else {
                _ = try self.ensureDefaults();
            }

            return .initialized_fresh;
        }

        /// Initialize and mount the default `"settings"` partition.
        pub fn init(self: *Self) SettingsError!InitStatus {
            return self.initOnPartition(partition_name);
        }

        /// Deinitialize the KVDB handle.
        pub fn deinit(self: *Self) SettingsError!void {
            if (!self.initialized) return;
            try self.db.deinit();
            self.initialized = false;
        }

        /// Backfill any missing default setting keys without touching existing ones.
        /// Returns `true` if one or more keys were written.
        pub fn ensureDefaults(self: *Self) SettingsError!bool {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            var modified = false;

            if (self.db.getObj(Keys.schema_ver) == null) {
                const ver: u32 = schema_version;
                try self.db.setValue(u32, Keys.schema_ver, &ver);
                modified = true;
            }
            if (self.db.getObj(Keys.boot_count) == null) {
                const bc: u32 = Defaults.boot_count;
                try self.db.setValue(u32, Keys.boot_count, &bc);
                modified = true;
            }
            if (self.db.getObj(Keys.sntp_uri) == null) {
                try self.db.setBlob(Keys.sntp_uri, Defaults.sntp_uri);
                modified = true;
            }
            if (self.db.getObj(Keys.mqtt_uri) == null) {
                try self.db.setBlob(Keys.mqtt_uri, Defaults.mqtt_uri);
                modified = true;
            }
            if (self.db.getObj(Keys.mqtt_client_id) == null) {
                try self.db.setBlob(Keys.mqtt_client_id, Defaults.mqtt_client_id);
                modified = true;
            }

            return modified;
        }

        /// Format the settings partition and restore all factory defaults.
        pub fn resetDefaults(self: *Self) SettingsError!void {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            try self.db.setDefault();
            _ = try self.ensureDefaults();
        }

        /// Run FlashDB sector + CRC integrity check.
        pub fn check(self: *Self) SettingsError!void {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            try self.db.check();
        }

        // --------------------------------------------------------------------
        // SNTP / NTP URI
        // --------------------------------------------------------------------

        /// Read the persisted SNTP/NTP URI string into `buf`.
        pub fn getSntpUriSlice(self: *Self, buf: []u8) SettingsError![]u8 {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            return (try self.db.getBlob(Keys.sntp_uri, buf)) orelse SettingsError.not_found;
        }

        /// Read and parse the persisted SNTP/NTP `std.Uri`.
        /// The returned `std.Uri` borrows slices inside `buf`, which must outlive the URI.
        pub fn getSntpUri(self: *Self, buf: []u8) SettingsError!std.Uri {
            const raw = try self.getSntpUriSlice(buf);
            return std.Uri.parse(raw) catch SettingsError.invalid_uri;
        }

        /// Validate and persist a new SNTP/NTP URI (e.g. `"ntp://pool.ntp.org:123"`).
        pub fn setSntpUri(self: *Self, uri_str: []const u8) SettingsError!void {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            if (uri_str.len == 0 or uri_str.len > max_uri_len) return SettingsError.invalid_uri;
            _ = std.Uri.parse(uri_str) catch return SettingsError.invalid_uri;
            try self.db.setBlob(Keys.sntp_uri, uri_str);
        }

        // --------------------------------------------------------------------
        // MQTT URI & Client ID
        // --------------------------------------------------------------------

        /// Read the persisted MQTT broker URI string into `buf`.
        pub fn getMqttUriSlice(self: *Self, buf: []u8) SettingsError![]u8 {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            return (try self.db.getBlob(Keys.mqtt_uri, buf)) orelse SettingsError.not_found;
        }

        /// Read and parse the persisted MQTT broker `std.Uri`.
        /// The returned `std.Uri` borrows slices inside `buf`, which must outlive the URI.
        pub fn getMqttUri(self: *Self, buf: []u8) SettingsError!std.Uri {
            const raw = try self.getMqttUriSlice(buf);
            return std.Uri.parse(raw) catch SettingsError.invalid_uri;
        }

        /// Validate and persist a new MQTT broker URI (e.g. `"mqtt://broker.emqx.io:1883"`).
        pub fn setMqttUri(self: *Self, uri_str: []const u8) SettingsError!void {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            if (uri_str.len == 0 or uri_str.len > max_uri_len) return SettingsError.invalid_uri;
            _ = std.Uri.parse(uri_str) catch return SettingsError.invalid_uri;
            try self.db.setBlob(Keys.mqtt_uri, uri_str);
        }

        /// Read the persisted MQTT client ID string into `buf`.
        pub fn getMqttClientId(self: *Self, buf: []u8) SettingsError![]u8 {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            return (try self.db.getBlob(Keys.mqtt_client_id, buf)) orelse SettingsError.not_found;
        }

        /// Persist a new MQTT client ID.
        pub fn setMqttClientId(self: *Self, client_id: []const u8) SettingsError!void {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            if (client_id.len == 0 or client_id.len > max_client_id_len) return SettingsError.invalid_argument;
            try self.db.setBlob(Keys.mqtt_client_id, client_id);
        }

        // --------------------------------------------------------------------
        // Boot Counter & Generic KV Access
        // --------------------------------------------------------------------

        pub fn getBootCount(self: *Self) SettingsError!u32 {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            return (try self.db.getValue(u32, Keys.boot_count)) orelse 0;
        }

        pub fn incrementBootCount(self: *Self) SettingsError!u32 {
            const next = (try self.getBootCount()) +% 1;
            try self.db.setValue(u32, Keys.boot_count, &next);
            return next;
        }

        pub fn getBlob(self: *Self, key: [*:0]const u8, buf: []u8) SettingsError!?[]u8 {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            return try self.db.getBlob(key, buf);
        }

        pub fn setBlob(self: *Self, key: [*:0]const u8, value: []const u8) SettingsError!void {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            try self.db.setBlob(key, value);
        }

        pub fn getValue(self: *Self, comptime T: type, key: [*:0]const u8) SettingsError!?T {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            return try self.db.getValue(T, key);
        }

        pub fn setValue(self: *Self, comptime T: type, key: [*:0]const u8, value: *const T) SettingsError!void {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            try self.db.setValue(T, key, value);
        }

        pub fn del(self: *Self, key: [*:0]const u8) SettingsError!void {
            if (!self.isInitialized()) return SettingsError.not_initialized;
            try self.db.del(key);
        }
    };
}

/// Default application settings singleton type (RTX-locked on freestanding targets).
pub const DefaultStore = if (builtin.os.tag == .freestanding)
    SettingsStore(RtxLockAdapter("SETTINGS_MTX"))
else
    SettingsStore(NoopLockAdapter);

/// Global application settings store.
pub var store: DefaultStore = DefaultStore.default();

// Module-level convenience forwarding helpers for the global `store`.
pub fn init() SettingsError!InitStatus {
    return store.init();
}

pub fn isPartitionInitialized() bool {
    return store.isPartitionInitialized(partition_name);
}

pub fn getSntpUri(buf: []u8) SettingsError!std.Uri {
    return store.getSntpUri(buf);
}

pub fn setSntpUri(uri_str: []const u8) SettingsError!void {
    return store.setSntpUri(uri_str);
}

pub fn getMqttUri(buf: []u8) SettingsError!std.Uri {
    return store.getMqttUri(buf);
}

pub fn setMqttUri(uri_str: []const u8) SettingsError!void {
    return store.setMqttUri(uri_str);
}

pub fn getMqttClientId(buf: []u8) SettingsError![]u8 {
    return store.getMqttClientId(buf);
}

pub fn setMqttClientId(client_id: []const u8) SettingsError!void {
    return store.setMqttClientId(client_id);
}

pub fn incrementBootCount() SettingsError!u32 {
    return store.incrementBootCount();
}

pub fn resetDefaults() SettingsError!void {
    return store.resetDefaults();
}

// ============================================================================
// Host Unit Tests (in-memory NOR-flash FAL mock simulating MCXE247 DFlash)
// ============================================================================

const MockSettingsFal = if (builtin.is_test) struct {
    const sector_size: usize = 4096;
    const part_sectors: usize = 8; // 32 KB matching MCXE247 settings partition
    const total_size: usize = sector_size * part_sectors;
    const write_gran_bytes: usize = @max(1, flashdb.write_gran_bits / 8);

    var mem: [total_size]u8 = [_]u8{0xFF} ** total_size;

    const mock_dev: flashdb.FalFlashDev = blk: {
        var d: flashdb.FalFlashDev = std.mem.zeroes(flashdb.FalFlashDev);
        const name = "dflash0";
        @memcpy(d.name[0..name.len], name);
        d.addr = 0x1000_0000;
        d.len = total_size;
        d.blk_size = sector_size;
        d.write_gran = flashdb.write_gran_bits;
        break :blk d;
    };

    const mock_part: flashdb.fal.RawPartition = blk: {
        var p: flashdb.fal.RawPartition = std.mem.zeroes(flashdb.fal.RawPartition);
        const pname = "settings";
        const fname = "dflash0";
        @memcpy(p.name[0..pname.len], pname);
        @memcpy(p.flash_name[0..fname.len], fname);
        p.offset = 0;
        p.len = total_size;
        break :blk p;
    };

    fn resetBlank() void {
        @memset(&mem, 0xFF);
    }

    fn corruptAll() void {
        @memset(&mem, 0x5A);
    }

    export fn fal_init() callconv(.c) c_int {
        return 1;
    }

    export fn fal_flash_device_find(name: [*c]const u8) callconv(.c) ?*const flashdb.FalFlashDev {
        if (name == null) return null;
        if (std.mem.eql(u8, std.mem.span(name), "dflash0")) return &mock_dev;
        return null;
    }

    export fn fal_partition_find(name: [*c]const u8) callconv(.c) ?*const flashdb.fal.RawPartition {
        if (name == null) return null;
        if (std.mem.eql(u8, std.mem.span(name), "settings")) return &mock_part;
        return null;
    }

    export fn fal_partition_read(
        part: ?*const flashdb.fal.RawPartition,
        addr: u32,
        buf: [*c]u8,
        size: usize,
    ) callconv(.c) c_int {
        const p = part orelse return -1;
        if (buf == null) return -1;
        if (addr + size > p.len) return -1;
        @memcpy(buf[0..size], mem[addr .. addr + size]);
        return @intCast(size);
    }

    export fn fal_partition_write(
        part: ?*const flashdb.fal.RawPartition,
        addr: u32,
        buf: [*c]const u8,
        size: usize,
    ) callconv(.c) c_int {
        const p = part orelse return -1;
        if (buf == null) return -1;
        if (addr + size > p.len) return -1;
        if ((addr % write_gran_bytes) != 0 or (size % write_gran_bytes) != 0) return -1;
        for (0..size) |i| {
            mem[addr + i] &= buf[i];
        }
        return @intCast(size);
    }

    export fn fal_partition_erase(
        part: ?*const flashdb.fal.RawPartition,
        addr: u32,
        size: usize,
    ) callconv(.c) c_int {
        const p = part orelse return -1;
        if (addr + size > p.len) return -1;
        const start = (addr / sector_size) * sector_size;
        const end = ((addr + size + sector_size - 1) / sector_size) * sector_size;
        @memset(mem[start..@min(end, p.len)], 0xFF);
        return @intCast(size);
    }
} else struct {};

comptime {
    if (builtin.is_test) {
        _ = &MockSettingsFal.fal_init;
        _ = &MockSettingsFal.fal_flash_device_find;
        _ = &MockSettingsFal.fal_partition_find;
        _ = &MockSettingsFal.fal_partition_read;
        _ = &MockSettingsFal.fal_partition_write;
        _ = &MockSettingsFal.fal_partition_erase;
    }
}

test "settings auto-initializes blank partition, persists URIs across remount, and migrates missing keys" {
    MockSettingsFal.resetBlank();

    const CountingLock = struct {
        inited: bool = false,
        acquires: u32 = 0,
        releases: u32 = 0,

        pub fn init(self: *@This()) SettingsError!void {
            self.inited = true;
        }
        pub fn acquire(self: *@This()) void {
            self.acquires += 1;
        }
        pub fn release(self: *@This()) void {
            self.releases += 1;
        }
    };

    var s = SettingsStore(CountingLock).default();
    try std.testing.expect(!s.isPartitionInitialized(partition_name));

    // First boot on blank 0xFF flash formats and seeds defaults.
    const status1 = try s.init();
    try std.testing.expectEqual(InitStatus.initialized_fresh, status1);
    try std.testing.expect(s.lock_ctx.inited);
    try std.testing.expect(s.lock_ctx.acquires > 0);
    try std.testing.expectEqual(s.lock_ctx.acquires, s.lock_ctx.releases);

    var sntp_buf: [max_uri_len]u8 = undefined;
    var mqtt_buf: [max_uri_len]u8 = undefined;
    var cid_buf: [max_client_id_len]u8 = undefined;

    const sntp_uri = try s.getSntpUri(&sntp_buf);
    try std.testing.expectEqualStrings("ntp", sntp_uri.scheme);
    try std.testing.expectEqual(@as(?u16, 123), sntp_uri.port);

    const mqtt_uri = try s.getMqttUri(&mqtt_buf);
    try std.testing.expectEqualStrings("mqtt", mqtt_uri.scheme);
    try std.testing.expectEqual(@as(?u16, 1883), mqtt_uri.port);

    try std.testing.expectEqualStrings(Defaults.mqtt_client_id, try s.getMqttClientId(&cid_buf));
    try std.testing.expectEqual(@as(u32, 1), try s.incrementBootCount());

    // Update URIs & reject invalid URIs.
    try std.testing.expectError(SettingsError.invalid_uri, s.setMqttUri(""));
    try std.testing.expectError(SettingsError.invalid_uri, s.setSntpUri("not a uri"));
    try s.setMqttUri("mqtt://192.168.1.50:1884");
    try s.setSntpUri("sntp://time.cloudflare.com:123");
    try s.setMqttClientId("miso2-lab-01");
    try s.deinit();

    // Second boot mounts existing partition without wiping custom settings.
    var s2 = SettingsStore(CountingLock).default();
    try std.testing.expect(s2.isPartitionInitialized(partition_name));
    const status2 = try s2.init();
    try std.testing.expectEqual(InitStatus.mounted_existing, status2);

    const mqtt_uri2 = try s2.getMqttUri(&mqtt_buf);
    try std.testing.expectEqual(@as(?u16, 1884), mqtt_uri2.port);
    try std.testing.expectEqualStrings("192.168.1.50", mqtt_uri2.host.?.percent_encoded);

    const sntp_uri2 = try s2.getSntpUri(&sntp_buf);
    try std.testing.expectEqualStrings("sntp", sntp_uri2.scheme);
    try std.testing.expectEqualStrings("time.cloudflare.com", sntp_uri2.host.?.percent_encoded);
    try std.testing.expectEqualStrings("miso2-lab-01", try s2.getMqttClientId(&cid_buf));
    try std.testing.expectEqual(@as(u32, 1), try s2.getBootCount());

    // Simulate an older partition missing one key -> ensureDefaults backfills only that key.
    try s2.del(Keys.sntp_uri);
    try s2.deinit();

    var s3 = SettingsStore(CountingLock).default();
    const status3 = try s3.init();
    try std.testing.expectEqual(InitStatus.migrated_defaults, status3);
    // Backfilled sntp_uri to default while preserving custom mqtt_uri!
    try std.testing.expectEqualStrings(Defaults.sntp_uri, try s3.getSntpUriSlice(&sntp_buf));
    try std.testing.expectEqualStrings("mqtt://192.168.1.50:1884", try s3.getMqttUriSlice(&mqtt_buf));
    try s3.deinit();
}

test "settings recovers automatically from a corrupted partition" {
    MockSettingsFal.corruptAll();

    var s = SettingsStore(NoopLockAdapter).default();
    try std.testing.expect(!s.isPartitionInitialized(partition_name));

    const status = try s.init();
    try std.testing.expectEqual(InitStatus.initialized_fresh, status);

    var buf: [max_uri_len]u8 = undefined;
    try std.testing.expectEqualStrings(Defaults.mqtt_uri, try s.getMqttUriSlice(&buf));
    try std.testing.expectEqualStrings(Defaults.sntp_uri, try s.getSntpUriSlice(&buf));
    try s.check();
    try s.deinit();
}
