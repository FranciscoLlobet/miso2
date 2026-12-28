const std = @import("std");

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
pub const Fsr = enum(u2) {
    g2 = 0b00,
    g4 = 0b01,
    g8 = 0b10,
    g16 = 0b11,
};

/// Output data rate selection for SENS_CONFIG3 WAKE_ODR[7:4] / SLEEP_ODR[3:0].
pub const Odr = enum(u4) {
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
pub const AccelData = struct {
    x: i16,
    y: i16,
    z: i16,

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
    _reserved0: u1 = 0,
    src_buf: bool = false,
    src_sdcd_ot: bool = false,
    src_sdcd_wt: bool = false,
    src_orient: bool = false,
    src_aslp: bool = false,
    src_boot: bool = false,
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
/// Note: `boot_dis` uses inverted logic per datasheet (`true` disables the boot interrupt).
pub const IntEn = packed struct(u8) {
    wake_out_en: bool = false,
    buf_en: bool = false,
    sdcd_ot_en: bool = false,
    sdcd_wt_en: bool = false,
    orient_en: bool = false,
    aslp_en: bool = false,
    boot_dis: bool = false,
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
    buf_int2: IntPin = .int1,
    sdcd_ot_int2: IntPin = .int1,
    sdcd_wt_int2: IntPin = .int1,
    orient_int2: IntPin = .int1,
    aslp_int2: IntPin = .int1,
    boot_int2: IntPin = .int1,
    drdy_int2: IntPin = .int1,
};

pub const Reg = enum(u8) {
    int_status = 0x00,
    temp_out = 0x01,
    out_x_lsb = 0x04,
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
            var buf: [1]u8 = .{0};
            _ = try self.readRegs(reg, &buf);
            return buf[0];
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

            try self.writeReg(.sens_config2, sens_config2_low_power);
            try self.writeReg(.sens_config3, sens_config3_lowest_odr);
        }

        /// Configure full-scale range and wake ODR (in Standby) and transition to Active mode.
        pub fn enterActive(self: *@This(), fsr: Fsr, odr: Odr) AccelError!void {
            try self.enterStandby();

            const odr_reg: u8 = (@as(u8, @intFromEnum(odr)) << 4) | @as(u8, @intFromEnum(Odr.hz_0_781));
            try self.writeReg(.sens_config3, odr_reg);

            const cfg1 = try self.readReg(.sens_config1);
            const next_cfg1 = (cfg1 & ~sens_config1_fsr_mask) |
                (@as(u8, @intFromEnum(fsr)) << sens_config1_fsr_shift) |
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

        /// Burst-read 6 bytes starting at OUT_X_LSB (0x04) and decode XYZ counts.
        pub fn readAccel(self: *const @This()) AccelError!AccelData {
            var buf: [6]u8 = .{0} ** 6;
            const slice = try self.readRegs(.out_x_lsb, &buf);
            if (slice.len != buf.len) {
                return AccelError.read_error;
            }

            return .{
                .x = std.mem.readInt(i16, buf[0..2], .little),
                .y = std.mem.readInt(i16, buf[2..4], .little),
                .z = std.mem.readInt(i16, buf[4..6], .little),
            };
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
    const status: IntStatus = @bitCast(@as(u8, 0xC0)); // SRC_DRDY | SRC_BOOT
    try std.testing.expect(status.src_drdy);
    try std.testing.expect(status.src_boot);
    try std.testing.expect(!status.src_orient);

    const cfg4: SensConfig4 = .{
        .int_pol = .active_high,
        .int_pp_od = .push_pull,
        .drdy_pul = false,
    };
    try std.testing.expectEqual(@as(u8, 0x01), @as(u8, @bitCast(cfg4)));

    const int_en: IntEn = .{
        .boot_dis = true,
        .drdy_en = true,
    };
    try std.testing.expectEqual(@as(u8, 0xC0), @as(u8, @bitCast(int_en)));

    const pin_sel_int1: IntPinSel = .{ .drdy_int2 = .int1 };
    try std.testing.expectEqual(@as(u8, 0x00), @as(u8, @bitCast(pin_sel_int1)));

    const pin_sel_int2: IntPinSel = .{ .drdy_int2 = .int2 };
    try std.testing.expectEqual(@as(u8, 0x80), @as(u8, @bitCast(pin_sel_int2)));
}
