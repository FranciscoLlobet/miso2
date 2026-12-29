//! Board Orientation & Free-Fall Sensor Service.
//!
//! Uses FXLS8974CF hardware acceleration across both interrupt lines:
//! - **INT1 (FIFO Watermark):** FXLS8974CF samples autonomously at 25 Hz (`Fsr.g2`)
//!   into its 32-sample hardware FIFO with `BUF_WMRK = 25`, raising `INT1` once
//!   every 1.00 s. The worker thread burst-reads all buffered triplets in one I2C
//!   transaction, boxcar-averages them, and classifies the filtered 1 Hz vector
//!   into six cardinal board orientations.
//! - **INT2 (Shared: Free-Fall + HW Orientation):**
//!   - `SDCD_WT`: Absolute mode (`REF_UPDM = 0b11`) with logical AND across X, Y, Z
//!     within `±300 mg` for 3 samples (120 ms @ 25 Hz).
//!   - `ORIENT`: Built-in orientation engine (`ORIENT_DBCOUNT = 12`, 480 ms @ 25 Hz)
//!     for immediate debounced orientation-change wakeups between 1 s FIFO ticks.
//!   Both sources are demultiplexed via `INT_STATUS` until `INT2` deasserts.
const std = @import("std");
const builtin = @import("builtin");
const board = @import("board");
const rtx = @import("cmsis_rtx");

/// Six cardinal board orientations derived from gravity in milli-g:
/// - `up`:     (x ≈ 0,       y ≈ 0,       z ≈ +1000 mg)
/// - `down`:   (x ≈ 0,       y ≈ 0,       z ≈ -1000 mg)
/// - `front`:  (x ≈ +1000mg, y ≈ 0,       z ≈ 0)
/// - `behind`: (x ≈ -1000mg, y ≈ 0,       z ≈ 0)
/// - `left`:   (x ≈ 0,       y ≈ +1000mg, z ≈ 0)
/// - `right`:  (x ≈ 0,       y ≈ -1000mg, z ≈ 0)
pub const Orientation = enum(u8) {
    unknown = 0,
    up,
    down,
    left,
    right,
    front,
    behind,

    pub fn name(self: Orientation) [*:0]const u8 {
        return switch (self) {
            .unknown => "Unknown",
            .up => "Up",
            .down => "Down",
            .left => "Left",
            .right => "Right",
            .front => "Front",
            .behind => "Behind",
        };
    }
};

/// 3-axis acceleration vector in milli-g.
pub const Vec3Mg = struct {
    x: i32,
    y: i32,
    z: i32,
};

/// Source that triggered an orientation reading update.
pub const UpdateSource = enum(u8) {
    fifo_1s,
    hw_orient,

    pub fn name(self: UpdateSource) [*:0]const u8 {
        return switch (self) {
            .fifo_1s => "fifo_1s",
            .hw_orient => "hw_orient",
        };
    }
};

/// Filtered orientation sample delivered to application listeners.
pub const OrientationReading = struct {
    orientation: Orientation,
    mg: Vec3Mg,
    changed: bool,
    source: UpdateSource,
};

/// Hardware free-fall event flags reported from SDCD_INT_SRC2 on INT2.
pub const FreefallEvent = struct {
    x: bool,
    y: bool,
    z: bool,
};

/// Events emitted by `OrientationService`.
pub const SensorEvent = union(enum) {
    orientation: OrientationReading,
    freefall: FreefallEvent,
};

pub const SensorCallbackFn = *const fn (
    ctx: ?*anyopaque,
    event: SensorEvent,
) void;

/// Fixed-point 6-face orientation classifier with 1g magnitude gating
/// and squared-cosine angular hysteresis (enter <= 35 deg, hold <= 55 deg).
pub const OrientationClassifier = struct {
    /// Gravity magnitude gate: [0.75g, 1.25g] in mg^2.
    pub const mag_sq_min: u64 = 750 * 750;
    pub const mag_sq_max: u64 = 1250 * 1250;

    /// Enter cone: cos^2(35 deg) = 0.671 ~= 172 / 256.
    pub const enter_cos_sq_num: u64 = 172;
    /// Hold cone: cos^2(55 deg) = 0.329 ~= 84 / 256.
    pub const hold_cos_sq_num: u64 = 84;
    pub const cos_sq_den: u64 = 256;

    current: Orientation = .unknown,

    pub fn default() OrientationClassifier {
        return .{ .current = .unknown };
    }

    /// Average raw 12-bit count triplets (any struct with `x, y, z: i16`) and convert
    /// to milli-g for `shift` (`10` for 2g, `9` for 4g, `8` for 8g, `7` for 16g).
    pub fn averageCounts(comptime SampleType: type, samples: []const SampleType, shift: u5) Vec3Mg {
        if (samples.len == 0) {
            return .{ .x = 0, .y = 0, .z = 0 };
        }

        var sum_x: i64 = 0;
        var sum_y: i64 = 0;
        var sum_z: i64 = 0;
        for (samples) |s| {
            sum_x += s.x;
            sum_y += s.y;
            sum_z += s.z;
        }

        const count: i64 = @intCast(samples.len);
        const avg_x: i64 = @divTrunc(sum_x, count);
        const avg_y: i64 = @divTrunc(sum_y, count);
        const avg_z: i64 = @divTrunc(sum_z, count);

        return .{
            .x = @intCast((avg_x * 1000) >> shift),
            .y = @intCast((avg_y * 1000) >> shift),
            .z = @intCast((avg_z * 1000) >> shift),
        };
    }

    fn sq(v: i32) u64 {
        const w: i64 = v;
        return @intCast(w * w);
    }

    fn axisProjection(mg: Vec3Mg, orient: Orientation) i32 {
        return switch (orient) {
            .unknown => 0,
            .up => mg.z,
            .down => -mg.z,
            .front => mg.x,
            .behind => -mg.x,
            .left => mg.y,
            .right => -mg.y,
        };
    }

    /// Update state from a filtered milli-g sample and return the resulting orientation.
    pub fn update(self: *OrientationClassifier, mg: Vec3Mg) Orientation {
        const x2 = sq(mg.x);
        const y2 = sq(mg.y);
        const z2 = sq(mg.z);
        const mag_sq = x2 + y2 + z2;

        // Reject dynamic shocks / free-fall outside [0.75g, 1.25g].
        if (mag_sq < mag_sq_min or mag_sq > mag_sq_max) {
            return self.current;
        }

        const enter_rhs = enter_cos_sq_num * mag_sq;

        // Because cos^2(35 deg) > 0.5, at most one axis can satisfy the enter cone.
        if (cos_sq_den * z2 > enter_rhs) {
            self.current = if (mg.z >= 0) .up else .down;
            return self.current;
        }
        if (cos_sq_den * x2 > enter_rhs) {
            self.current = if (mg.x >= 0) .front else .behind;
            return self.current;
        }
        if (cos_sq_den * y2 > enter_rhs) {
            self.current = if (mg.y >= 0) .left else .right;
            return self.current;
        }

        // Inside the 35..55 deg hysteresis dead-band: hold the current orientation
        // if its projection remains positive and within the hold cone.
        if (self.current != .unknown) {
            const proj = axisProjection(mg, self.current);
            if (proj > 0 and cos_sq_den * sq(proj) >= hold_cos_sq_num * mag_sq) {
                return self.current;
            }
        }

        // Oblique angle with no clear dominant face: preserve last valid state.
        return self.current;
    }
};

/// RTOS orientation (INT1 FIFO) and free-fall (INT2 SDCD_WT) sensor service over FXLS8974CF.
pub const OrientationService = struct {
    const Self = @This();

    /// 25 Hz sampling with 25-sample FIFO watermark => exact 1.00 s filtered ODR on INT1.
    pub const sample_fsr: board.accel.Fsr = .g2;
    pub const sample_odr: board.accel.Odr = .hz_25;
    pub const fifo_watermark: u6 = 25;

    /// Hardware free-fall window: all 3 axes within +/-300 mg for 3 samples (120 ms @ 25 Hz).
    pub const freefall_threshold_mg: i32 = 300;
    pub const freefall_debounce_samples: u8 = 3;

    /// Hardware orientation debounce on INT2: 12 samples @ 25 Hz = 480 ms.
    pub const hw_orient_debounce_samples: u8 = 12;

    /// Safety poll fallback if an edge is missed while an interrupt line stays latched.
    pub const wait_fallback_ms: u32 = 1500;

    const EventFlags = enum(u32) {
        int1_fifo = 1 << 0,
        int2_event = 1 << 1,
        stop = 1 << 2,
    };

    const all_event_flags: u32 =
        @intFromEnum(EventFlags.int1_fifo) |
        @intFromEnum(EventFlags.int2_event) |
        @intFromEnum(EventFlags.stop);

    thread: rtx.StaticThread(
        Self,
        4096,
        "orient",
        runner,
    ),
    fifo_buf: [32]board.accel.AccelData,
    classifier: OrientationClassifier,
    current_orientation: Orientation,
    latest_mg: Vec3Mg,
    running: bool,
    on_event: ?SensorCallbackFn,
    on_event_ctx: ?*anyopaque,

    pub fn default() Self {
        return .{
            .thread = rtx.StaticThread(Self, 4096, "orient", runner).default(),
            .fifo_buf = undefined,
            .classifier = OrientationClassifier.default(),
            .current_orientation = .unknown,
            .latest_mg = .{ .x = 0, .y = 0, .z = 0 },
            .running = false,
            .on_event = null,
            .on_event_ctx = null,
        };
    }

    pub fn setCallback(
        self: *Self,
        cb: ?SensorCallbackFn,
        ctx: ?*anyopaque,
    ) void {
        self.on_event = cb;
        self.on_event_ctx = ctx;
    }

    pub fn getOrientation(self: *const Self) Orientation {
        return @atomicLoad(Orientation, &self.current_orientation, .acquire);
    }

    fn intCallback(id: board.GpioId, val: bool) void {
        if (!val) return;

        const flag: EventFlags = switch (id) {
            .accel_int1 => .int1_fifo,
            .accel_int2 => .int2_event,
        };

        _ = orientation.thread.flagsSet(@intFromEnum(flag)) catch {};
    }

    fn averageAccelSamples(samples: []const board.accel.AccelData, fsr: board.accel.Fsr) Vec3Mg {
        const shift: u5 = switch (fsr) {
            .g2 => 10,
            .g4 => 9,
            .g8 => 8,
            .g16 => 7,
        };
        return OrientationClassifier.averageCounts(board.accel.AccelData, samples, shift);
    }

    fn configureHardware() board.accel.AccelError!void {
        try board.accelerometer.enterStandby();
        _ = try board.accelerometer.readIntStatus();

        // Hardware 32-sample FIFO in Stream mode, watermark = 25 samples (1.00 s @ 25 Hz).
        try board.accelerometer.configureBuffer(
            .{
                .buf_type = .fifo,
                .buf_mode = .stream,
            },
            .{
                .buf_wmrk = fifo_watermark,
                .buf_flush = true,
            },
        );

        // Hardware free-fall detection via SDCD Within-Thresholds (absolute mode, X&Y&Z AND).
        const uths = board.accel.milliGToCounts(freefall_threshold_mg, sample_fsr);
        const lths = board.accel.milliGToCounts(-freefall_threshold_mg, sample_fsr);
        try board.accelerometer.configureSdcd(
            .{
                .wt_ele = true,
                .x_wt_en = true,
                .y_wt_en = true,
                .z_wt_en = true,
            },
            .{
                .sdcd_en = true,
                .ref_updm = .absolute,
                .wt_dbctm = true,
                .wt_log_sel = .and_all,
                .mode = .xyz,
            },
            0,
            freefall_debounce_samples,
            lths,
            uths,
        );

        // Hardware orientation detection block on INT2 (shared with free-fall).
        try board.accelerometer.configureOrientation(
            .{
                .orient_dbcntm = true,
                .orient_enable = true,
            },
            hw_orient_debounce_samples,
            .{
                .bkfr = 0b01,
                .zlock = 0b100,
            },
            .{}, // 45 deg trip threshold, +/-14 deg hysteresis (0x84)
        );

        // Active-high push-pull interrupts:
        // - INT1: FIFO watermark (1.00 s)
        // - INT2: Free-fall (SDCD_WT) + HW orientation (ORIENT)
        try board.accelerometer.configureInterrupts(
            .{
                .int_pol = .active_high,
                .int_pp_od = .push_pull,
                .drdy_pul = false,
            },
            .{
                .buf_int2 = .int1,
                .sdcd_wt_int2 = .int2,
                .orient_int2 = .int2,
            },
            .{
                .boot_dis = true,
                .buf_en = true,
                .sdcd_wt_en = true,
                .orient_en = true,
            },
        );

        // Clear any initial latched INT2 event sources before entering Active mode.
        _ = try board.accelerometer.readSdcdIntSrc2();
        _ = try board.accelerometer.readOrientStatus();
        try board.accelerometer.enterActive(sample_fsr, sample_odr);
    }

    /// Start the sensor worker thread and arm FXLS8974CF FIFO (INT1) + Free-fall (INT2).
    pub fn start(self: *Self, priority: rtx.thread.osThreadPriority) !void {
        if (self.running) return;

        self.classifier = OrientationClassifier.default();
        @atomicStore(Orientation, &self.current_orientation, .unknown, .release);

        try self.thread.new(self, 0, priority);
        errdefer self.running = false;

        board.gpio_accel_int1.setCallback(intCallback);
        board.gpio_accel_int2.setCallback(intCallback);
        errdefer {
            board.gpio_accel_int1.setCallback(null);
            board.gpio_accel_int2.setCallback(null);
        }

        try configureHardware();
        self.running = true;
    }

    pub fn stop(self: *Self) void {
        if (!self.running) return;
        self.running = false;
        _ = self.thread.flagsSet(@intFromEnum(EventFlags.stop)) catch {};
    }

    fn emitOrientation(self: *Self, mg: Vec3Mg, source: UpdateSource) void {
        const prev = self.classifier.current;
        const next = if (comptime builtin.mode == .Debug)
            self.classifier.update(mg)
        else
            @call(.never_inline, OrientationClassifier.update, .{ &self.classifier, mg });
        const changed = (next != prev);

        self.latest_mg = mg;
        @atomicStore(Orientation, &self.current_orientation, next, .release);

        if (self.on_event) |cb| {
            cb(self.on_event_ctx, .{
                .orientation = .{
                    .orientation = next,
                    .mg = mg,
                    .changed = changed,
                    .source = source,
                },
            });
        }
    }

    fn processFifo(self: *Self) void {
        const samples = board.accelerometer.readBuffer(&self.fifo_buf) catch return;
        if (samples.len == 0) return;

        const mg = averageAccelSamples(samples, sample_fsr);
        if (comptime builtin.mode == .Debug) {
            self.emitOrientation(mg, .fifo_1s);
        } else {
            @call(.never_inline, Self.emitOrientation, .{ self, mg, UpdateSource.fifo_1s });
        }
    }

    fn processFreefall(self: *Self) void {
        // Reading SDCD_INT_SRC2 clears latched WT_EA / SRC_SDCD_WT.
        const src2 = board.accelerometer.readSdcdIntSrc2() catch return;
        if (!src2.wt_ea) return;

        if (self.on_event) |cb| {
            cb(self.on_event_ctx, .{
                .freefall = .{
                    .x = src2.x_wt_ef,
                    .y = src2.y_wt_ef,
                    .z = src2.z_wt_ef,
                },
            });
        }
    }

    fn processHwOrient(self: *Self) void {
        // Reading ORIENT_STATUS clears NEW_ORIENT / SRC_ORIENT.
        _ = board.accelerometer.readOrientStatus() catch return;

        // Drain the FIFO so pre-flip samples do not pollute the next 1 s window,
        // and average only the most recent tail (<= 6 samples / 240 ms, well inside
        // the 480 ms HW debounce window) to classify the post-flip orientation cleanly.
        const samples = board.accelerometer.readBuffer(&self.fifo_buf) catch &[_]board.accel.AccelData{};
        if (samples.len > 0) {
            const tail_len = @min(samples.len, 6);
            const tail = samples[samples.len - tail_len ..];
            const mg = averageAccelSamples(tail, sample_fsr);
            if (comptime builtin.mode == .Debug) {
                self.emitOrientation(mg, .hw_orient);
            } else {
                @call(.never_inline, Self.emitOrientation, .{ self, mg, UpdateSource.hw_orient });
            }
            return;
        }

        const single = board.accelerometer.readAccel() catch return;
        const raw_mg = single.toMilliG(sample_fsr);
        if (comptime builtin.mode == .Debug) {
            self.emitOrientation(.{ .x = raw_mg.x, .y = raw_mg.y, .z = raw_mg.z }, .hw_orient);
        } else {
            @call(.never_inline, Self.emitOrientation, .{
                self,
                Vec3Mg{ .x = raw_mg.x, .y = raw_mg.y, .z = raw_mg.z },
                UpdateSource.hw_orient,
            });
        }
    }

    /// Demultiplex shared INT2 sources (free-fall + HW orientation) in a bounded loop
    /// so back-to-back events cannot leave the edge-triggered INT2 line stuck high.
    fn processInt2(self: *Self) void {
        for (0..4) |_| {
            const int_status = board.accelerometer.readIntStatus() catch return;
            if (!int_status.src_sdcd_wt and !int_status.src_orient) {
                break;
            }
            if (int_status.src_sdcd_wt) {
                if (comptime builtin.mode == .Debug) {
                    self.processFreefall();
                } else {
                    @call(.never_inline, Self.processFreefall, .{self});
                }
            }
            if (int_status.src_orient) {
                if (comptime builtin.mode == .Debug) {
                    self.processHwOrient();
                } else {
                    @call(.never_inline, Self.processHwOrient, .{self});
                }
            }
        }
    }

    fn runner(self_opt: ?*Self) void {
        const self = self_opt orelse return;

        defer {
            board.gpio_accel_int1.setCallback(null);
            board.gpio_accel_int2.setCallback(null);
            board.accelerometer.enterStandby() catch {};
            board.accelerometer.configureOrientation(.{ .orient_enable = false }, 0, .{}, .{}) catch {};
            board.accelerometer.disableSdcd() catch {};
            board.accelerometer.disableInterrupts() catch {};
            self.running = false;
        }

        while (true) {
            const flags = self.thread.flagsWait(
                all_event_flags,
                .osFlagsWaitAny,
                wait_fallback_ms,
            ) catch null;

            if (flags) |f| {
                if ((f & @intFromEnum(EventFlags.stop)) != 0) {
                    break;
                }
                if ((f & @intFromEnum(EventFlags.int1_fifo)) != 0) {
                    if (comptime builtin.mode == .Debug) self.processFifo() else @call(.never_inline, Self.processFifo, .{self});
                }
                if ((f & @intFromEnum(EventFlags.int2_event)) != 0) {
                    if (comptime builtin.mode == .Debug) self.processInt2() else @call(.never_inline, Self.processInt2, .{self});
                }
            } else {
                // Fallback recovery: clear any latched interrupt status if an edge was missed.
                const int_status = board.accelerometer.readIntStatus() catch continue;
                if (int_status.src_buf) {
                    if (comptime builtin.mode == .Debug) self.processFifo() else @call(.never_inline, Self.processFifo, .{self});
                }
                if (int_status.src_sdcd_wt or int_status.src_orient) {
                    if (comptime builtin.mode == .Debug) self.processInt2() else @call(.never_inline, Self.processInt2, .{self});
                }
            }
        }
    }
};

pub var orientation = OrientationService.default();

test "OrientationClassifier maps all six cardinal orientations accurately" {
    var c = OrientationClassifier.default();
    try std.testing.expectEqual(Orientation.unknown, c.current);

    // Up: (x: small, y: small, z: +1000mg)
    try std.testing.expectEqual(Orientation.up, c.update(.{ .x = 12, .y = -18, .z = 998 }));
    // Down: (x: small, y: small, z: -1000mg)
    try std.testing.expectEqual(Orientation.down, c.update(.{ .x = -10, .y = 15, .z = -1005 }));
    // Behind: (x: -1000mg, y: small, z: small)
    try std.testing.expectEqual(Orientation.behind, c.update(.{ .x = -995, .y = 20, .z = -15 }));
    // Front: (x: +1000mg, y: small, z: small)
    try std.testing.expectEqual(Orientation.front, c.update(.{ .x = 1004, .y = -12, .z = 8 }));
    // Right: (x: small, y: -1000mg, z: small)
    try std.testing.expectEqual(Orientation.right, c.update(.{ .x = 14, .y = -992, .z = 22 }));
    // Left: (x: small, y: +1000mg, z: small)
    try std.testing.expectEqual(Orientation.left, c.update(.{ .x = -11, .y = 1001, .z = -9 }));
}

test "OrientationClassifier hysteresis holds orientation across 45-degree boundary" {
    var c = OrientationClassifier.default();

    // Start firmly Up (+Z).
    try std.testing.expectEqual(Orientation.up, c.update(.{ .x = 0, .y = 0, .z = 1000 }));

    // Tilt to 45 deg between Up (+Z) and Behind (-X): ~707mg each -> must hold Up.
    try std.testing.expectEqual(Orientation.up, c.update(.{ .x = -707, .y = 0, .z = 707 }));

    // Tilt slightly past 45 deg (50 deg from Z, 40 deg from -X): still inside 35..55 deg dead-band -> hold Up.
    try std.testing.expectEqual(Orientation.up, c.update(.{ .x = -766, .y = 0, .z = 643 }));

    // Tilt to 60 deg from Z (30 deg from -X, inside <= 35 deg enter cone) -> switches to Behind.
    try std.testing.expectEqual(Orientation.behind, c.update(.{ .x = -866, .y = 0, .z = 500 }));

    // Returning to 45 deg now holds Behind (no chatter).
    try std.testing.expectEqual(Orientation.behind, c.update(.{ .x = -707, .y = 0, .z = 707 }));
}

test "OrientationClassifier rejects free-fall and shock impulses" {
    var c = OrientationClassifier.default();
    try std.testing.expectEqual(Orientation.up, c.update(.{ .x = 0, .y = 0, .z = 1000 }));

    // Free-fall (~0g) along -X must be ignored.
    try std.testing.expectEqual(Orientation.up, c.update(.{ .x = -120, .y = 10, .z = 20 }));

    // High-g shock (2g along -Y) must be ignored.
    try std.testing.expectEqual(Orientation.up, c.update(.{ .x = 0, .y = -2000, .z = 0 }));
}

test "OrientationClassifier averages 25 raw 2g samples cleanly" {
    const Sample = struct { x: i16, y: i16, z: i16 };
    var batch: [25]Sample = undefined;
    for (&batch, 0..) |*s, i| {
        const jitter: i16 = if (i % 2 == 0) 20 else -20;
        s.* = .{ .x = jitter, .y = -1024 + jitter, .z = jitter };
    }
    const mg = OrientationClassifier.averageCounts(Sample, &batch, 10);
    var c = OrientationClassifier.default();
    try std.testing.expectEqual(Orientation.right, c.update(mg));
}
