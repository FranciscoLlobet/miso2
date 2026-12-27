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
