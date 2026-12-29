const std = @import("std");
const builtin = @import("builtin");

pub const AccelError = error{
    unexpected_who_am_i,
    unexpected_prod_rev,
    mode_switch_failed,
    read_error,
    write_error,
};

/// FXLS8974CF PROD_REV (0x12): BCD-encoded major (1..9) and minor (0..9) revision.
pub const ProdRev = packed struct(u8) {
    minor: u4 = 0,
    major: u4 = 0,

    pub fn isValid(self: ProdRev) bool {
        return self.major >= 1 and self.major <= 9 and self.minor <= 9;
    }
};

/// Full-scale range selection in SENS_CONFIG1[2:1].
pub const Fsr = enum(u8) {
    g2 = 0b00,
    g4 = 0b01,
    g8 = 0b10,
    g16 = 0b11,
};

/// Output data rate selection for SENS_CONFIG3 WAKE_ODR[7:4] / SLEEP_ODR[3:0].
pub const Odr = enum(u8) {
    hz_3200 = 0x0,
    hz_1600 = 0x1,
    hz_800 = 0x2,
    hz_400 = 0x3,
    hz_200 = 0x4,
    hz_100 = 0x5,
    hz_50 = 0x6,
    hz_25 = 0x7,
    hz_12_5 = 0x8,
    hz_6_25 = 0x9,
    hz_3_125 = 0xA,
    hz_1_563 = 0xB,
    hz_0_781 = 0xC,
};

/// 12-bit signed, sign-extended XYZ acceleration sample (little-endian default).
/// `extern struct` guarantees the exact 6-byte packed wire layout (X, Y, Z as
/// little-endian i16) so FIFO/sample reads can DMA/I2C directly into `AccelData`
/// without an intermediate byte buffer on the stack.
pub const AccelData = extern struct {
    x: i16,
    y: i16,
    z: i16,

    comptime {
        if (@sizeOf(@This()) != 6) @compileError("AccelData must be 6 bytes");
    }

    /// Convert raw 12-bit counts to milli-g for the active full-scale range.
    pub fn toMilliG(self: AccelData, fsr: Fsr) struct { x: i32, y: i32, z: i32 } {
        const shift: u5 = switch (fsr) {
            .g2 => 10, // 1024 LSB/g
            .g4 => 9, // 512 LSB/g
            .g8 => 8, // 256 LSB/g
            .g16 => 7, // 128 LSB/g
        };
        return .{
            .x = (@as(i32, self.x) * 1000) >> shift,
            .y = (@as(i32, self.y) * 1000) >> shift,
            .z = (@as(i32, self.z) * 1000) >> shift,
        };
    }
};

/// FXLS8974CF INT_STATUS (0x00) real-time event flags.
pub const IntStatus = packed struct(u8) {
    src_boot: bool = false,
    src_aslp: bool = false,
    src_orient: bool = false,
    src_sdcd_wt: bool = false,
    src_sdcd_ot: bool = false,
    src_buf: bool = false,
    src_ovf: bool = false,
    src_drdy: bool = false,
};

/// Interrupt pin polarity selection in SENS_CONFIG4.INT_POL (bit 0).
pub const IntPolarity = enum(u1) {
    active_low = 0,
    active_high = 1,
};

/// Interrupt pin driver selection in SENS_CONFIG4.INT_PP_OD (bit 1).
pub const IntDriver = enum(u1) {
    push_pull = 0,
    open_drain = 1,
};

/// FXLS8974CF SENS_CONFIG4 (0x18).
pub const SensConfig4 = packed struct(u8) {
    int_pol: IntPolarity = .active_low,
    int_pp_od: IntDriver = .push_pull,
    int2_func: bool = false,
    drdy_pul: bool = false,
    wake_orient: bool = false,
    wake_sdcd_ot: bool = false,
    wake_sdcd_wt: bool = false,
    ext_trig_m: bool = false,
};

/// FXLS8974CF INT_EN (0x20).
/// Note: `boot_dis` (bit 1) uses inverted logic per datasheet (`true` disables the boot interrupt).
pub const IntEn = packed struct(u8) {
    wake_out_en: bool = false,
    boot_dis: bool = false,
    aslp_en: bool = false,
    orient_en: bool = false,
    sdcd_wt_en: bool = false,
    sdcd_ot_en: bool = false,
    buf_en: bool = false,
    drdy_en: bool = false,
};

/// Interrupt output pin routing selection for INT_PIN_SEL (0x21).
pub const IntPin = enum(u1) {
    int1 = 0,
    int2 = 1,
};

/// FXLS8974CF INT_PIN_SEL (0x21): routes each enabled interrupt source to INT1 or INT2.
pub const IntPinSel = packed struct(u8) {
    wk_out_int2: IntPin = .int1,
    boot_int2: IntPin = .int1,
    aslp_int2: IntPin = .int1,
    orient_int2: IntPin = .int1,
    sdcd_wt_int2: IntPin = .int1,
    sdcd_ot_int2: IntPin = .int1,
    buf_int2: IntPin = .int1,
    drdy_int2: IntPin = .int1,
};

/// FXLS8974CF BUF_STATUS (0x0B): FIFO/LIFO watermark, overflow, and sample count.
pub const BufStatus = packed struct(u8) {
    /// Current number of XYZ triplets in the buffer (0..32).
    buf_cnt: u6 = 0,
    buf_ovf: bool = false,
    buf_wmrk: bool = false,
};

/// Buffer read-out order selection in BUF_CONFIG1.BUF_TYPE (bit 7).
pub const BufType = enum(u1) {
    fifo = 0,
    lifo = 1,
};

/// Buffer operating mode selection in BUF_CONFIG1.BUF_MODE[1:0] (bits [6:5]).
pub const BufMode = enum(u2) {
    disabled = 0b00,
    stream = 0b01,
    stop = 0b10,
    trigger = 0b11,
};

/// FXLS8974CF BUF_CONFIG1 (0x26).
pub const BufConfig1 = packed struct(u8) {
    trig_orient: bool = false,
    _reserved1: u1 = 0,
    trig_sdcd_ot: bool = false,
    trig_sdcd_wt: bool = false,
    buf_gate: bool = false,
    buf_mode: BufMode = .disabled,
    buf_type: BufType = .fifo,
};

/// FXLS8974CF BUF_CONFIG2 (0x27).
pub const BufConfig2 = packed struct(u8) {
    /// Watermark sample threshold (0..32).
    buf_wmrk: u6 = 0,
    wake_src_buf: bool = false,
    /// Self-clearing software flush bit.
    buf_flush: bool = false,
};

/// Landscape/Portrait status reported in ORIENT_STATUS.LAPO[1:0] (bits [2:1]).
pub const Lapo = enum(u2) {
    portrait_up = 0b00,
    portrait_down = 0b01,
    landscape_right = 0b10,
    landscape_left = 0b11,
};

/// Back/Front status reported in ORIENT_STATUS.BAFRO (bit 0).
pub const Bafro = enum(u1) {
    front = 0,
    back = 1,
};

/// FXLS8974CF ORIENT_STATUS (0x28). Reading clears NEW_ORIENT and SRC_ORIENT.
pub const OrientStatus = packed struct(u8) {
    bafro: Bafro = .front,
    lapo: Lapo = .portrait_up,
    _reserved3: u3 = 0,
    lo: bool = false,
    new_orient: bool = false,
};

/// FXLS8974CF ORIENT_CONFIG (0x29).
pub const OrientConfig = packed struct(u8) {
    _reserved0: u6 = 0,
    orient_enable: bool = false,
    /// `true`: reset debounce counter on mismatch; `false`: decrement on mismatch.
    orient_dbcntm: bool = false,
};

/// FXLS8974CF ORIENT_BF_ZCOMP (0x2B): Back/Front and Z-lockout thresholds.
pub const OrientBfZcomp = packed struct(u8) {
    zlock: u3 = 0,
    _reserved3: u3 = 0,
    bkfr: u2 = 0,
};

/// FXLS8974CF ORIENT_THS_REG (0x2C): Portrait/Landscape trip threshold and hysteresis.
pub const OrientThsReg = packed struct(u8) {
    hys: u3 = 0b100,
    orient_ths: u5 = 0b10000,
};

/// FXLS8974CF SDCD_INT_SRC1 (0x2D): Outside-of-thresholds status flags.
/// Reading clears latched OT_EA and SRC_SDCD_OT.
pub const SdcdIntSrc1 = packed struct(u8) {
    z_ot_pol: bool = false,
    z_ot_ef: bool = false,
    y_ot_pol: bool = false,
    y_ot_ef: bool = false,
    x_ot_pol: bool = false,
    x_ot_ef: bool = false,
    _reserved6: u1 = 0,
    ot_ea: bool = false,
};

/// FXLS8974CF SDCD_INT_SRC2 (0x2E): Within-thresholds status flags.
/// Reading clears latched WT_EA and SRC_SDCD_WT.
pub const SdcdIntSrc2 = packed struct(u8) {
    _reserved0: u1 = 0,
    z_wt_ef: bool = false,
    _reserved2: u1 = 0,
    y_wt_ef: bool = false,
    _reserved4: u1 = 0,
    x_wt_ef: bool = false,
    _reserved6: u1 = 0,
    wt_ea: bool = false,
};

/// FXLS8974CF SDCD_CONFIG1 (0x2F): Axis enables and event latching for OT/WT.
pub const SdcdConfig1 = packed struct(u8) {
    z_wt_en: bool = false,
    y_wt_en: bool = false,
    x_wt_en: bool = false,
    z_ot_en: bool = false,
    y_ot_en: bool = false,
    x_ot_en: bool = false,
    wt_ele: bool = false,
    ot_ele: bool = false,
};

/// Reference update mode in SDCD_CONFIG2.REF_UPDM[1:0] (bits [6:5]).
pub const SdcdRefUpdateMode = enum(u2) {
    /// First sample stored as reference; updated on OT event.
    update_on_ot = 0b00,
    /// First sample stored and held fixed.
    fixed_first = 0b01,
    /// Continuous update on every sample (slope / delta mode).
    continuous = 0b10,
    /// Reference fixed at 0x000 (absolute threshold mode, e.g. freefall).
    absolute = 0b11,
};

/// Within-thresholds multi-axis logic in SDCD_CONFIG2.WT_LOG_SEL (bit 2).
pub const SdcdWtLogic = enum(u1) {
    /// Logical AND of all enabled WT axes (required for freefall).
    and_all = 0,
    /// Logical OR of enabled WT axes.
    or_any = 1,
};

/// SDCD input data mode in SDCD_CONFIG2.MODE (bit 1).
pub const SdcdInputMode = enum(u1) {
    xyz = 0,
    vector_magnitude = 1,
};

/// FXLS8974CF SDCD_CONFIG2 (0x30).
pub const SdcdConfig2 = packed struct(u8) {
    ref_upd: bool = false,
    mode: SdcdInputMode = .xyz,
    wt_log_sel: SdcdWtLogic = .and_all,
    wt_dbctm: bool = false,
    ot_dbctm: bool = false,
    ref_updm: SdcdRefUpdateMode = .update_on_ot,
    sdcd_en: bool = false,
};

/// Encode a signed 12-bit SDCD threshold (`-2048..2047`) into `(lsb, msb)` bytes
/// for `SDCD_LTHS_LSB/MSB` or `SDCD_UTHS_LSB/MSB`.
pub fn encodeSdcdThreshold(counts: i12) struct { lsb: u8, msb: u8 } {
    const raw: u12 = @bitCast(counts);
    return .{
        .lsb = @truncate(raw),
        .msb = @truncate(raw >> 8),
    };
}

/// Convert a milli-g threshold to signed 12-bit counts for `fsr`, clamped to `i12`.
pub fn milliGToCounts(mg: i32, fsr: Fsr) i12 {
    const shift: u5 = switch (fsr) {
        .g2 => 10, // 1024 LSB/g
        .g4 => 9, // 512 LSB/g
        .g8 => 8, // 256 LSB/g
        .g16 => 7, // 128 LSB/g
    };
    const scaled: i32 = @divTrunc(mg << shift, 1000);
    const clamped: i32 = std.math.clamp(scaled, std.math.minInt(i12), std.math.maxInt(i12));
    return @intCast(clamped);
}

pub const Reg = enum(u8) {
    int_status = 0x00,
    temp_out = 0x01,
    out_x_lsb = 0x04,
    buf_status = 0x0B,
    buf_x_lsb = 0x0C,
    prod_rev = 0x12,
    who_am_i = 0x13,
    sys_mode = 0x14,
    sens_config1 = 0x15,
    sens_config2 = 0x16,
    sens_config3 = 0x17,
    sens_config4 = 0x18,
    sens_config5 = 0x19,
    int_en = 0x20,
    int_pin_sel = 0x21,
    buf_config1 = 0x26,
    buf_config2 = 0x27,
    orient_status = 0x28,
    orient_config = 0x29,
    orient_dbcount = 0x2A,
    orient_bf_zcomp = 0x2B,
    orient_ths_reg = 0x2C,
    sdcd_int_src1 = 0x2D,
    sdcd_int_src2 = 0x2E,
    sdcd_config1 = 0x2F,
    sdcd_config2 = 0x30,
    sdcd_ot_dbcnt = 0x31,
    sdcd_wt_dbcnt = 0x32,
    sdcd_lths_lsb = 0x33,
    sdcd_lths_msb = 0x34,
    sdcd_uths_lsb = 0x35,
    sdcd_uths_msb = 0x36,
};

pub const Addr = enum(u16) {
    ADDR_0x18 = 0x18,
    ADDR_0x19 = 0x19,
};

pub const WHO_AM_I_VALUE: u8 = 0x86;

const sens_config1_active_mask: u8 = 0x01;
const sens_config1_fsr_mask: u8 = 0x06;
const sens_config1_fsr_shift: u3 = 1;
/// WAKE_PM = 00 (Low-Power Mode), SLEEP_PM = 00 (Low-Power Mode), LE_BE = 0 (Little-Endian)
const sens_config2_low_power: u8 = 0x00;
/// WAKE_ODR = 0xC (0.781 Hz), SLEEP_ODR = 0xC (0.781 Hz) — lowest ODR
const sens_config3_lowest_odr: u8 = 0xCC;
/// HIBERNATE_EN (bit 0): powers down internal blocks; wake requires SPI_CS_B/WAKE_UP pin toggle
const sens_config5_hibernate_en_mask: u8 = 0x01;

pub fn Fxls8974(
    comptime I2cType: type,
    comptime bus: *I2cType,
    comptime addr: Addr,
) type {
    return struct {
        who_am_i_id: u8,
        prod_rev: ProdRev,
        fsr: Fsr,
        initialized: bool,

        pub fn default() @This() {
            return .{
                .who_am_i_id = 0,
                .prod_rev = .{},
                .fsr = .g2,
                .initialized = false,
            };
        }

        pub fn readRegs(self: *const @This(), reg: Reg, buf: []u8) AccelError![]u8 {
            _ = self;
            return bus.read(@intFromEnum(addr), @intFromEnum(reg), buf) catch {
                return AccelError.read_error;
            };
        }

        pub fn readReg(self: *const @This(), reg: Reg) AccelError!u8 {
            _ = self;
            var buf: [1]u8 = .{0};
            const slice = bus.read(@intFromEnum(addr), @intFromEnum(reg), &buf) catch {
                return AccelError.read_error;
            };
            if (slice.len != 1) {
                return AccelError.read_error;
            }
            return buf[0];
        }

        pub fn writeRegs(self: *const @This(), reg: Reg, data: []const u8) AccelError!void {
            _ = self;
            _ = bus.write(@intFromEnum(addr), @intFromEnum(reg), data) catch {
                return AccelError.write_error;
            };
        }

        pub fn writeReg(self: *const @This(), reg: Reg, value: u8) AccelError!void {
            _ = self;
            const buf = [_]u8{value};
            _ = bus.write(@intFromEnum(addr), @intFromEnum(reg), &buf) catch {
                return AccelError.write_error;
            };
        }

        /// Read and test WHO_AM_I register
        pub fn whoAmI(self: *@This()) AccelError!void {
            self.who_am_i_id = try self.readReg(.who_am_i);

            return if (WHO_AM_I_VALUE != self.who_am_i_id) AccelError.unexpected_who_am_i;
        }

        /// Read and validate PROD_REV register (BCD major 1..9, minor 0..9)
        pub fn prodRev(self: *@This()) AccelError!void {
            self.prod_rev = @bitCast(try self.readReg(.prod_rev));

            return if (!self.prod_rev.isValid()) AccelError.unexpected_prod_rev;
        }

        /// Put the accelerometer into Standby mode with lowest-power sleep settings
        /// (LPM + 0.781 Hz ODR). I2C remains responsive for subsequent wake-up.
        pub fn enterStandby(self: *const @This()) AccelError!void {
            const cfg1 = try self.readReg(.sens_config1);
            try self.writeReg(.sens_config1, cfg1 & ~sens_config1_active_mask);

            const verify = try self.readReg(.sens_config1);
            if ((verify & sens_config1_active_mask) != 0) {
                return AccelError.mode_switch_failed;
            }

            const sleep_cfg = [_]u8{ sens_config2_low_power, sens_config3_lowest_odr };
            try self.writeRegs(.sens_config2, &sleep_cfg);
        }

        /// Configure full-scale range and wake ODR (in Standby) and transition to Active mode.
        pub fn enterActive(self: *@This(), fsr: Fsr, odr: Odr) AccelError!void {
            try self.enterStandby();

            const odr_reg: u8 = (@intFromEnum(odr) << 4) | @intFromEnum(Odr.hz_0_781);
            try self.writeReg(.sens_config3, odr_reg);

            const cfg1 = try self.readReg(.sens_config1);
            const next_cfg1 = (cfg1 & ~sens_config1_fsr_mask) |
                (@intFromEnum(fsr) << sens_config1_fsr_shift) |
                sens_config1_active_mask;
            try self.writeReg(.sens_config1, next_cfg1);

            const verify = try self.readReg(.sens_config1);
            if ((verify & sens_config1_active_mask) == 0) {
                return AccelError.mode_switch_failed;
            }

            self.fsr = fsr;
        }

        /// Put the accelerometer into Hibernate mode (lowest hardware power state).
        /// Note: I2C is disabled in Hibernate; waking requires toggling SPI_CS_B/WAKE_UP.
        pub fn enterHibernate(self: *const @This()) AccelError!void {
            try self.enterStandby();
            const cfg5 = try self.readReg(.sens_config5);
            try self.writeReg(.sens_config5, cfg5 | sens_config5_hibernate_en_mask);
        }

        /// Read INT_STATUS (0x00) real-time event flags.
        pub fn readIntStatus(self: *const @This()) AccelError!IntStatus {
            return @bitCast(try self.readReg(.int_status));
        }

        /// Configure SENS_CONFIG4 (0x18), INT_PIN_SEL (0x21), and INT_EN (0x20).
        /// Call while the accelerometer is in Standby mode.
        pub fn configureInterrupts(
            self: *const @This(),
            cfg4: SensConfig4,
            pin_sel: IntPinSel,
            enable: IntEn,
        ) AccelError!void {
            try self.writeReg(.sens_config4, @bitCast(cfg4));
            try self.writeReg(.int_pin_sel, @bitCast(pin_sel));
            try self.writeReg(.int_en, @bitCast(enable));
        }

        /// Disable all interrupt outputs in INT_EN (0x20), including BOOT_DIS.
        /// Call while the accelerometer is in Standby mode.
        pub fn disableInterrupts(self: *const @This()) AccelError!void {
            const disabled: IntEn = .{ .boot_dis = true };
            try self.writeReg(.int_en, @bitCast(disabled));
        }

        /// Read BUF_STATUS (0x0B) for watermark, overflow, and current FIFO sample count.
        pub inline fn readBufStatus(self: *const @This()) AccelError!BufStatus {
            return @bitCast(try self.readReg(.buf_status));
        }

        /// Configure the hardware 32-sample output buffer (BUF_CONFIG1 / BUF_CONFIG2).
        /// Call while the accelerometer is in Standby mode.
        pub fn configureBuffer(
            self: *const @This(),
            cfg1: BufConfig1,
            cfg2: BufConfig2,
        ) AccelError!void {
            const payload = [_]u8{ @bitCast(cfg1), @bitCast(cfg2) };
            try self.writeRegs(.buf_config1, &payload);
        }

        /// Burst-read all available 12-bit XYZ triplets (up to `out.len` and max 32)
        /// from BUF_X_LSB (0x0C) directly into `out` in a single zero-copy I2C transaction.
        pub fn readBuffer(self: *const @This(), out: []AccelData) AccelError![]AccelData {
            const status = try self.readBufStatus();
            const count: usize = @min(@as(usize, status.buf_cnt), @min(out.len, 32));
            const dst = out[0..count];
            if (count > 0) {
                const dst_bytes = std.mem.sliceAsBytes(dst);
                const slice = bus.read(@intFromEnum(addr), @intFromEnum(Reg.buf_x_lsb), dst_bytes) catch {
                    return AccelError.read_error;
                };
                if (slice.len != dst_bytes.len) {
                    return AccelError.read_error;
                }

                if (comptime builtin.cpu.arch.endian() == .big) {
                    for (dst) |*s| {
                        s.x = @byteSwap(s.x);
                        s.y = @byteSwap(s.y);
                        s.z = @byteSwap(s.z);
                    }
                }
            }

            return dst;
        }

        /// Read ORIENT_STATUS (0x28), clearing NEW_ORIENT and SRC_ORIENT.
        pub fn readOrientStatus(self: *const @This()) AccelError!OrientStatus {
            return @bitCast(try self.readReg(.orient_status));
        }

        /// Configure the FXLS8974CF hardware orientation detection engine.
        /// Call while the accelerometer is in Standby mode.
        pub fn configureOrientation(
            self: *const @This(),
            cfg: OrientConfig,
            dbcount: u8,
            bf_zcomp: OrientBfZcomp,
            ths_reg: OrientThsReg,
        ) AccelError!void {
            const params = [_]u8{ dbcount, @bitCast(bf_zcomp), @bitCast(ths_reg) };
            try self.writeRegs(.orient_dbcount, &params);
            try self.writeReg(.orient_config, @bitCast(cfg));
        }

        /// Read SDCD_INT_SRC1 (0x2D), clearing latched OT_EA and SRC_SDCD_OT.
        pub fn readSdcdIntSrc1(self: *const @This()) AccelError!SdcdIntSrc1 {
            return @bitCast(try self.readReg(.sdcd_int_src1));
        }

        /// Read SDCD_INT_SRC2 (0x2E), clearing latched WT_EA and SRC_SDCD_WT.
        pub fn readSdcdIntSrc2(self: *const @This()) AccelError!SdcdIntSrc2 {
            return @bitCast(try self.readReg(.sdcd_int_src2));
        }

        /// Configure the FXLS8974CF Sensor Data Change Detection (SDCD) block.
        /// Call while the accelerometer is in Standby mode.
        pub fn configureSdcd(
            self: *const @This(),
            cfg1: SdcdConfig1,
            cfg2: SdcdConfig2,
            ot_dbcnt: u8,
            wt_dbcnt: u8,
            lths_counts: i12,
            uths_counts: i12,
        ) AccelError!void {
            const lths = encodeSdcdThreshold(lths_counts);
            const uths = encodeSdcdThreshold(uths_counts);

            // Contiguous 0x31..0x36: OT_DBCNT, WT_DBCNT, LTHS_LSB/MSB, UTHS_LSB/MSB.
            const params = [_]u8{ ot_dbcnt, wt_dbcnt, lths.lsb, lths.msb, uths.lsb, uths.msb };
            try self.writeRegs(.sdcd_ot_dbcnt, &params);

            // Contiguous 0x2F..0x30: SDCD_CONFIG1, SDCD_CONFIG2 (enables SDCD last).
            const configs = [_]u8{ @bitCast(cfg1), @bitCast(cfg2) };
            try self.writeRegs(.sdcd_config1, &configs);
        }

        /// Disable the SDCD engine (clears SDCD_EN in SDCD_CONFIG2).
        /// Call while the accelerometer is in Standby mode.
        pub fn disableSdcd(self: *const @This()) AccelError!void {
            const disabled: SdcdConfig2 = .{};
            try self.writeReg(.sdcd_config2, @bitCast(disabled));
        }

        /// Burst-read 6 bytes starting at OUT_X_LSB (0x04) directly into `AccelData`.
        pub fn readAccel(self: *const @This()) AccelError!AccelData {
            _ = self;
            var out: AccelData = undefined;
            const dst_bytes = std.mem.asBytes(&out);
            const slice = bus.read(@intFromEnum(addr), @intFromEnum(Reg.out_x_lsb), dst_bytes) catch {
                return AccelError.read_error;
            };
            if (slice.len != dst_bytes.len) {
                return AccelError.read_error;
            }

            if (comptime builtin.cpu.arch.endian() == .big) {
                out.x = @byteSwap(out.x);
                out.y = @byteSwap(out.y);
                out.z = @byteSwap(out.z);
            }

            return out;
        }

        /// Probe WHO_AM_I and place the accelerometer into its lowest software-recoverable
        /// sleep mode (Standby with LPM + 0.781 Hz ODR configured).
        pub fn initialize(self: *@This()) AccelError!void {
            errdefer self.initialized = false;

            try self.whoAmI();
            try self.prodRev();

            try self.enterStandby();

            self.initialized = true;
        }
    };
}

test "FXLS8974CF interrupt register bit layouts" {
    const status: IntStatus = @bitCast(@as(u8, 0xA9)); // SRC_DRDY(7) | SRC_BUF(5) | SRC_SDCD_WT(3) | SRC_BOOT(0)
    try std.testing.expect(status.src_drdy);
    try std.testing.expect(!status.src_ovf);
    try std.testing.expect(status.src_buf);
    try std.testing.expect(!status.src_sdcd_ot);
    try std.testing.expect(status.src_sdcd_wt);
    try std.testing.expect(!status.src_orient);
    try std.testing.expect(!status.src_aslp);
    try std.testing.expect(status.src_boot);

    const cfg4: SensConfig4 = .{
        .int_pol = .active_high,
        .int_pp_od = .push_pull,
        .drdy_pul = false,
    };
    try std.testing.expectEqual(@as(u8, 0x01), @as(u8, @bitCast(cfg4)));

    const int_en_drdy: IntEn = .{
        .boot_dis = true,
        .drdy_en = true,
    };
    try std.testing.expectEqual(@as(u8, 0x82), @as(u8, @bitCast(int_en_drdy)));

    const int_en_sensor: IntEn = .{
        .boot_dis = true,
        .buf_en = true,
        .sdcd_wt_en = true,
    };
    try std.testing.expectEqual(@as(u8, 0x52), @as(u8, @bitCast(int_en_sensor)));

    const pin_sel_int1: IntPinSel = .{ .drdy_int2 = .int1 };
    try std.testing.expectEqual(@as(u8, 0x00), @as(u8, @bitCast(pin_sel_int1)));

    const pin_sel_int2: IntPinSel = .{ .drdy_int2 = .int2 };
    try std.testing.expectEqual(@as(u8, 0x80), @as(u8, @bitCast(pin_sel_int2)));

    const pin_sel_sensor: IntPinSel = .{ .buf_int2 = .int1, .sdcd_wt_int2 = .int2 };
    try std.testing.expectEqual(@as(u8, 0x10), @as(u8, @bitCast(pin_sel_sensor)));

    const buf_st: BufStatus = @bitCast(@as(u8, 0x99)); // BUF_WMRK=1, BUF_OVF=0, BUF_CNT=25
    try std.testing.expect(buf_st.buf_wmrk);
    try std.testing.expect(!buf_st.buf_ovf);
    try std.testing.expectEqual(@as(u6, 25), buf_st.buf_cnt);

    const buf_cfg1: BufConfig1 = .{ .buf_type = .fifo, .buf_mode = .stream };
    try std.testing.expectEqual(@as(u8, 0x20), @as(u8, @bitCast(buf_cfg1)));

    const buf_cfg2: BufConfig2 = .{ .buf_flush = true, .buf_wmrk = 25 };
    try std.testing.expectEqual(@as(u8, 0x99), @as(u8, @bitCast(buf_cfg2)));

    const orient_st: OrientStatus = @bitCast(@as(u8, 0xC5)); // NEW_ORIENT=1, LO=1, LAPO=landscape_right(2), BAFRO=back(1)
    try std.testing.expect(orient_st.new_orient);
    try std.testing.expect(orient_st.lo);
    try std.testing.expectEqual(Lapo.landscape_right, orient_st.lapo);
    try std.testing.expectEqual(Bafro.back, orient_st.bafro);

    const orient_cfg: OrientConfig = .{ .orient_dbcntm = true, .orient_enable = true };
    try std.testing.expectEqual(@as(u8, 0xC0), @as(u8, @bitCast(orient_cfg)));

    const orient_zcomp: OrientBfZcomp = .{ .bkfr = 0b01, .zlock = 0b100 };
    try std.testing.expectEqual(@as(u8, 0x44), @as(u8, @bitCast(orient_zcomp)));

    const orient_ths: OrientThsReg = .{}; // default 0x84
    try std.testing.expectEqual(@as(u8, 0x84), @as(u8, @bitCast(orient_ths)));

    const sdcd_src2: SdcdIntSrc2 = @bitCast(@as(u8, 0xAA)); // WT_EA | X_WT_EF | Y_WT_EF | Z_WT_EF
    try std.testing.expect(sdcd_src2.wt_ea);
    try std.testing.expect(sdcd_src2.x_wt_ef);
    try std.testing.expect(sdcd_src2.y_wt_ef);
    try std.testing.expect(sdcd_src2.z_wt_ef);

    const sdcd_cfg1: SdcdConfig1 = .{
        .wt_ele = true,
        .x_wt_en = true,
        .y_wt_en = true,
        .z_wt_en = true,
    };
    try std.testing.expectEqual(@as(u8, 0x47), @as(u8, @bitCast(sdcd_cfg1)));

    const sdcd_cfg2: SdcdConfig2 = .{
        .sdcd_en = true,
        .ref_updm = .absolute,
        .wt_dbctm = true,
        .wt_log_sel = .and_all,
        .mode = .xyz,
    };
    try std.testing.expectEqual(@as(u8, 0xE8), @as(u8, @bitCast(sdcd_cfg2)));

    const pos_300mg = milliGToCounts(300, .g2);
    const neg_300mg = milliGToCounts(-300, .g2);
    try std.testing.expectEqual(@as(i12, 307), pos_300mg);
    try std.testing.expectEqual(@as(i12, -307), neg_300mg);

    const uths = encodeSdcdThreshold(pos_300mg);
    try std.testing.expectEqual(@as(u8, 0x33), uths.lsb);
    try std.testing.expectEqual(@as(u8, 0x01), uths.msb);

    const lths = encodeSdcdThreshold(neg_300mg);
    try std.testing.expectEqual(@as(u8, 0xCD), lths.lsb);
    try std.testing.expectEqual(@as(u8, 0x0E), lths.msb);
}

test "AccelData extern wire layout matches FXLS8974CF 6-byte LE triplet" {
    try std.testing.expectEqual(@as(usize, 6), @sizeOf(AccelData));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(AccelData, "x"));
    try std.testing.expectEqual(@as(usize, 2), @offsetOf(AccelData, "y"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(AccelData, "z"));

    // Wire bytes for x = -1024 (0xFC00), y = 307 (0x0133), z = 1024 (0x0400)
    const wire = [_]u8{ 0x00, 0xFC, 0x33, 0x01, 0x00, 0x04 };
    var sample: AccelData = undefined;
    @memcpy(std.mem.asBytes(&sample), &wire);
    if (comptime builtin.cpu.arch.endian() == .big) {
        sample.x = @byteSwap(sample.x);
        sample.y = @byteSwap(sample.y);
        sample.z = @byteSwap(sample.z);
    }
    try std.testing.expectEqual(@as(i16, -1024), sample.x);
    try std.testing.expectEqual(@as(i16, 307), sample.y);
    try std.testing.expectEqual(@as(i16, 1024), sample.z);

    // Multi-sample FIFO slice zero-copy check (2 samples = 12 bytes)
    var fifo: [2]AccelData = undefined;
    const wire2 = wire ++ [_]u8{ 0xFF, 0xFF, 0x00, 0x00, 0xFF, 0x07 };
    @memcpy(std.mem.sliceAsBytes(&fifo), &wire2);
    if (comptime builtin.cpu.arch.endian() == .big) {
        for (&fifo) |*s| {
            s.x = @byteSwap(s.x);
            s.y = @byteSwap(s.y);
            s.z = @byteSwap(s.z);
        }
    }
    try std.testing.expectEqual(@as(i16, -1024), fifo[0].x);
    try std.testing.expectEqual(@as(i16, -1), fifo[1].x);
    try std.testing.expectEqual(@as(i16, 0), fifo[1].y);
    try std.testing.expectEqual(@as(i16, 2047), fifo[1].z);
}
