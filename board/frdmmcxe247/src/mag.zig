const std = @import("std");

pub const MagError = error{
    unexpected_who_am_i,
    who_am_i_unprogrammed,
    unexpected_i2c_addr,
    not_in_i2c_mode,
    mode_switch_failed,
    invalid_threshold,
    read_error,
    write_error,
};

/// NMH1000 STATUS register (0x00).
/// Note: MDR and MDO are active-low for normal/ready states per datasheet:
/// - `mdr == false` (0) indicates new magnetic data is available in OUT_M_REG.
/// - `mdo == false` (0) indicates OUT_M_REG is within valid range (0x00..0x1F).
pub const Status = packed struct(u8) {
    out_b: bool = false,
    rst_stat: bool = false,
    _reserved2: u1 = 0,
    opmode: bool = false,
    _reserved4: u1 = 0,
    mdr: bool = true,
    mdo: bool = true,
    output: bool = false,

    /// Returns true when new magnetic data is available in OUT_M_REG (MDR == 0).
    pub fn isDataReady(self: Status) bool {
        return !self.mdr;
    }

    /// Returns true when OUT_M_REG is out of range (> 0x1F) or uninitialized (MDO == 1).
    pub fn isOutOfRange(self: Status) bool {
        return self.mdo;
    }

    /// Returns true when the internal state machine is in I2C user mode (OPMODE == 1).
    pub fn isI2cMode(self: Status) bool {
        return self.opmode;
    }
};

/// Output polarity selection for CONTROL_REG1.V_POL (bit 5).
pub const Polarity = enum(u1) {
    /// Assert High / Clear Low (factory reset default).
    active_high = 0,
    /// Assert Low / Clear High.
    active_low = 1,
};

/// NMH1000 CONTROL_REG1 register (0x01).
pub const ControlReg1 = packed struct(u8) {
    rst: bool = false,
    _reserved1: u1 = 0,
    one_shot: bool = false,
    auto: bool = false,
    i2c_dis: bool = false,
    v_pol: Polarity = .active_high,
    _reserved6: u2 = 0,
};

/// Sleep sample output data rate selection for USER_ODR[2:0] (0x06).
/// Value 0b111 is reserved as a configuration error and intentionally omitted.
pub const Odr = enum(u3) {
    hz_0_1 = 0x0,
    hz_0_5 = 0x1,
    hz_1 = 0x2,
    hz_5 = 0x3,
    hz_10 = 0x4,
    hz_50 = 0x5,
    hz_100 = 0x6,
};

/// Relative magnetic field strength sample decoded from OUT_M_REG (0x03).
/// Valid in-range values are 0x00 (0 G) through 0x1F (highest in-range field);
/// values > 0x1F indicate an out-of-range or fault condition (MDO == 1).
pub const MagData = struct {
    /// 6-bit MAG_DATA[7:2] value shifted right by 2.
    raw: u6,

    pub const max_in_range: u6 = 0x1F;

    /// Decode a raw OUT_M_REG (0x03) byte into MagData.
    pub fn fromReg(reg_val: u8) MagData {
        return .{ .raw = @truncate(reg_val >> mag_data_shift) };
    }

    /// Returns true when the sample is within the valid measurement range (0x00..0x1F).
    pub fn isInRange(self: MagData) bool {
        return self.raw <= max_in_range;
    }
};

pub const Reg = enum(u8) {
    status = 0x00,
    control_reg1 = 0x01,
    out_m_reg = 0x03,
    user_assert_thresh = 0x04,
    user_clear_thresh = 0x05,
    user_odr = 0x06,
    who_am_i = 0x08,
    i2c_addr = 0x09,
};

/// 7-bit I2C slave address. Default factory NVM address is 0x60; custom
/// NVM-programmed addresses are supported via `@enumFromInt`.
pub const Addr = enum(u16) {
    ADDR_0x60 = 0x60,
    _,
};

/// NMH1000 WHO_AM_I register (0x08) classification per datasheet Table 19:
/// - `0x00`: explicit error condition
/// - `0x01`: generic open-market factory default
/// - `0x02..0xFE`: customer-defined unique device IDs
/// - `0xFF`: NVM not programmed
pub const WhoAmI = enum(u8) {
    error_condition = 0x00,
    open_market_default = 0x01,
    not_programmed = 0xFF,
    _,

    /// Returns true for any valid programmed device ID (`0x01..0xFE`).
    pub fn isValid(self: WhoAmI) bool {
        return self != .error_condition and self != .not_programmed;
    }

    /// Returns true for customer-defined unique device IDs (`0x02..0xFE`).
    pub fn isCustomerDefined(self: WhoAmI) bool {
        const raw = @intFromEnum(self);
        return raw >= 0x02 and raw <= 0xFE;
    }
};

/// Generic open-market factory default for WHO_AM_I (0x08).
pub const WHO_AM_I_VALUE: u8 = @intFromEnum(WhoAmI.open_market_default);

const mag_data_shift: u3 = 2;
const thresh_shift: u3 = 3;
const i2c_addr_mask: u8 = 0x7F;

pub fn Nmh1000(
    comptime I2cType: type,
    comptime bus: *I2cType,
    comptime addr: Addr,
) type {
    return struct {
        who_am_i_id: WhoAmI,
        i2c_addr: u8,
        odr: Odr,
        initialized: bool,

        pub fn default() @This() {
            return .{
                .who_am_i_id = .error_condition,
                .i2c_addr = 0,
                .odr = .hz_0_1,
                .initialized = false,
            };
        }

        pub fn readRegs(self: *const @This(), reg: Reg, buf: []u8) MagError![]u8 {
            _ = self;
            return bus.read(@intFromEnum(addr), @intFromEnum(reg), buf) catch {
                return MagError.read_error;
            };
        }

        pub fn readReg(self: *const @This(), reg: Reg) MagError!u8 {
            var buf: [1]u8 = .{0};
            const slice = try self.readRegs(reg, &buf);
            if (slice.len != buf.len) {
                return MagError.read_error;
            }
            return buf[0];
        }

        pub fn writeReg(self: *const @This(), reg: Reg, value: u8) MagError!void {
            _ = self;
            const buf = [_]u8{value};
            _ = bus.write(@intFromEnum(addr), @intFromEnum(reg), &buf) catch {
                return MagError.write_error;
            };
        }

        /// Read and verify WHO_AM_I register (0x08).
        /// Accepts open-market default (0x01) and customer-defined IDs (0x02..0xFE).
        /// Rejects 0x00 with `unexpected_who_am_i` and 0xFF with `who_am_i_unprogrammed`.
        pub fn whoAmI(self: *@This()) MagError!void {
            self.who_am_i_id = @enumFromInt(try self.readReg(.who_am_i));

            return switch (self.who_am_i_id) {
                .error_condition => MagError.unexpected_who_am_i,
                .not_programmed => MagError.who_am_i_unprogrammed,
                else => {},
            };
        }

        /// Read and verify I2C_ADDR register (0x09) matches the configured bus address.
        /// Per datasheet, a stored value of 0x00 maps to the default address 0x60.
        pub fn verifyI2cAddr(self: *@This()) MagError!void {
            const raw_addr = (try self.readReg(.i2c_addr)) & i2c_addr_mask;
            self.i2c_addr = if (raw_addr == 0x00) @intFromEnum(Addr.ADDR_0x60) else raw_addr;

            if (self.i2c_addr != @intFromEnum(addr)) {
                return MagError.unexpected_i2c_addr;
            }
        }

        /// Read STATUS register (0x00). Note that reading STATUS also clears RST_STAT
        /// and updates the latched OUT_B flag per datasheet.
        pub fn readStatus(self: *const @This()) MagError!Status {
            return @bitCast(try self.readReg(.status));
        }

        /// Halt autonomous sampling and configure the lowest sleep sample rate (0.1 Hz).
        /// I2C remains responsive for subsequent wake-up or one-shot triggers.
        pub fn enterStandby(self: *@This()) MagError!void {
            const cur: ControlReg1 = @bitCast(try self.readReg(.control_reg1));
            const next: ControlReg1 = .{
                .v_pol = cur.v_pol,
                .auto = false,
            };
            try self.writeReg(.control_reg1, @bitCast(next));

            const verify: ControlReg1 = @bitCast(try self.readReg(.control_reg1));
            if (verify.auto) {
                return MagError.mode_switch_failed;
            }

            try self.writeReg(.user_odr, @intFromEnum(Odr.hz_0_1));
            self.odr = .hz_0_1;
        }

        /// Configure the sleep sample ODR (while in Standby) and transition to autonomous
        /// periodic sampling mode (`CONTROL_REG1.AUTO = 1`).
        pub fn enterActive(self: *@This(), odr: Odr) MagError!void {
            try self.enterStandby();

            try self.writeReg(.user_odr, @intFromEnum(odr));

            const cur: ControlReg1 = @bitCast(try self.readReg(.control_reg1));
            const next: ControlReg1 = .{
                .v_pol = cur.v_pol,
                .auto = true,
            };
            try self.writeReg(.control_reg1, @bitCast(next));

            const verify: ControlReg1 = @bitCast(try self.readReg(.control_reg1));
            if (!verify.auto) {
                return MagError.mode_switch_failed;
            }

            self.odr = odr;
        }

        /// Trigger a single compare-to-VOUT measurement cycle (`CONTROL_REG1.ONE_SHOT = 1`).
        /// The sensor halts automatically upon completion and clears the ONE_SHOT bit.
        pub fn triggerOneShot(self: *const @This()) MagError!void {
            const cur: ControlReg1 = @bitCast(try self.readReg(.control_reg1));
            const next: ControlReg1 = .{
                .v_pol = cur.v_pol,
                .one_shot = true,
            };
            try self.writeReg(.control_reg1, @bitCast(next));
        }

        /// Force the sensor from I2C user mode into autonomous standalone mode (`I2C_DIS = 1`).
        /// Note: One-time operation; I2C is disabled until a full power-on reset (POR).
        pub fn enterStandalone(self: *@This()) MagError!void {
            try self.enterStandby();

            const cur: ControlReg1 = @bitCast(try self.readReg(.control_reg1));
            const next: ControlReg1 = .{
                .v_pol = cur.v_pol,
                .i2c_dis = true,
            };
            try self.writeReg(.control_reg1, @bitCast(next));
            self.initialized = false;
        }

        /// Trigger an internal device soft reset (`CONTROL_REG1.RST = 1`).
        pub fn softReset(self: *@This()) MagError!void {
            const next: ControlReg1 = .{ .rst = true };
            try self.writeReg(.control_reg1, @bitCast(next));
            self.odr = .hz_0_1;
            self.initialized = false;
        }

        /// Configure the VOUT pin assert/clear polarity while preserving active mode state.
        pub fn setPolarity(self: *const @This(), polarity: Polarity) MagError!void {
            const cur: ControlReg1 = @bitCast(try self.readReg(.control_reg1));
            const next: ControlReg1 = .{
                .v_pol = polarity,
                .auto = cur.auto,
            };
            try self.writeReg(.control_reg1, @bitCast(next));
        }

        /// Configure user-selectable assert and clear magnetic thresholds (5-bit counts in B_delta units).
        /// Passing (0, 0) restores the default reset register values; otherwise `assert_thresh` must
        /// strictly exceed `clear_thresh` to maintain valid hysteresis.
        pub fn setThresholds(self: *const @This(), assert_thresh: u5, clear_thresh: u5) MagError!void {
            if ((assert_thresh != 0 or clear_thresh != 0) and clear_thresh >= assert_thresh) {
                return MagError.invalid_threshold;
            }

            try self.writeReg(.user_assert_thresh, @as(u8, assert_thresh) << thresh_shift);
            try self.writeReg(.user_clear_thresh, @as(u8, clear_thresh) << thresh_shift);
        }

        /// Read OUT_M_REG (0x03) and decode the relative magnetic field strength.
        pub fn readMag(self: *const @This()) MagError!MagData {
            const reg_val = try self.readReg(.out_m_reg);
            return MagData.fromReg(reg_val);
        }

        /// Probe WHO_AM_I, verify I2C_ADDR and I2C user mode, and place the sensor into its
        /// lowest software-recoverable sleep mode (Standby with AUTO = 0 and 0.1 Hz ODR).
        pub fn initialize(self: *@This()) MagError!void {
            errdefer self.initialized = false;

            try self.whoAmI();
            try self.verifyI2cAddr();

            const status = try self.readStatus();
            if (!status.isI2cMode()) {
                return MagError.not_in_i2c_mode;
            }

            try self.enterStandby();

            self.initialized = true;
        }
    };
}

const MockI2c = struct {
    regs: [16]u8 = .{0} ** 16,
    fail_reads: bool = false,
    fail_writes: bool = false,
    lock_auto_bit: bool = false,
    last_addr: u16 = 0,

    fn resetDefaults(self: *MockI2c) void {
        self.regs = .{0} ** 16;
        self.regs[@intFromEnum(Reg.status)] = @bitCast(Status{
            .out_b = false,
            .rst_stat = true,
            .opmode = true,
            .mdr = true,
            .mdo = true,
            .output = false,
        });
        self.regs[@intFromEnum(Reg.who_am_i)] = WHO_AM_I_VALUE;
        self.regs[@intFromEnum(Reg.i2c_addr)] = @intFromEnum(Addr.ADDR_0x60);
        self.fail_reads = false;
        self.fail_writes = false;
        self.lock_auto_bit = false;
        self.last_addr = 0;
    }

    pub fn read(self: *MockI2c, addr: u16, sub_addr: ?u8, data: []u8) ![]u8 {
        if (self.fail_reads) return error.BusError;
        self.last_addr = addr;
        const start = sub_addr orelse 0;
        for (data, 0..) |*byte, i| {
            byte.* = self.regs[start + i];
        }
        if (start == @intFromEnum(Reg.status)) {
            var st: Status = @bitCast(self.regs[@intFromEnum(Reg.status)]);
            st.rst_stat = false;
            self.regs[@intFromEnum(Reg.status)] = @bitCast(st);
        }
        return data;
    }

    pub fn write(self: *MockI2c, addr: u16, sub_addr: ?u8, data: []const u8) !usize {
        if (self.fail_writes) return error.BusError;
        self.last_addr = addr;
        const start = sub_addr orelse 0;
        for (data, 0..) |byte, i| {
            const idx = start + i;
            if (idx == @intFromEnum(Reg.control_reg1) and self.lock_auto_bit) {
                continue;
            }
            self.regs[idx] = byte;
        }
        return data.len;
    }
};

var test_bus: MockI2c = .{};

test "register bit layouts match NMH1000 datasheet" {
    const ctrl_auto: ControlReg1 = .{ .auto = true };
    try std.testing.expectEqual(@as(u8, 0x08), @as(u8, @bitCast(ctrl_auto)));

    const ctrl_one_shot: ControlReg1 = .{ .one_shot = true };
    try std.testing.expectEqual(@as(u8, 0x04), @as(u8, @bitCast(ctrl_one_shot)));

    const ctrl_all: ControlReg1 = .{
        .rst = true,
        .one_shot = true,
        .auto = true,
        .i2c_dis = true,
        .v_pol = .active_low,
    };
    try std.testing.expectEqual(@as(u8, 0x3D), @as(u8, @bitCast(ctrl_all)));

    const status: Status = @bitCast(@as(u8, 0x89)); // OUTPUT=1, MDO=0, MDR=0, OPMODE=1, OUT_B=1
    try std.testing.expect(status.output);
    try std.testing.expect(status.isDataReady());
    try std.testing.expect(!status.isOutOfRange());
    try std.testing.expect(status.isI2cMode());
    try std.testing.expect(!status.rst_stat);
    try std.testing.expect(status.out_b);
}

test "initialize probes device and enters standby" {
    test_bus.resetDefaults();
    test_bus.regs[@intFromEnum(Reg.control_reg1)] = @bitCast(ControlReg1{ .auto = true, .v_pol = .active_low });
    test_bus.regs[@intFromEnum(Reg.user_odr)] = @intFromEnum(Odr.hz_10);

    var mag = Nmh1000(MockI2c, &test_bus, .ADDR_0x60).default();
    try mag.initialize();

    try std.testing.expect(mag.initialized);
    try std.testing.expectEqual(WhoAmI.open_market_default, mag.who_am_i_id);
    try std.testing.expect(mag.who_am_i_id.isValid());
    try std.testing.expect(!mag.who_am_i_id.isCustomerDefined());
    try std.testing.expectEqual(@as(u8, 0x60), mag.i2c_addr);
    try std.testing.expectEqual(Odr.hz_0_1, mag.odr);
    try std.testing.expectEqual(@as(u16, 0x60), test_bus.last_addr);

    // AUTO must be cleared while V_POL is preserved
    const ctrl: ControlReg1 = @bitCast(test_bus.regs[@intFromEnum(Reg.control_reg1)]);
    try std.testing.expect(!ctrl.auto);
    try std.testing.expectEqual(Polarity.active_low, ctrl.v_pol);
    try std.testing.expectEqual(@as(u8, 0x00), test_bus.regs[@intFromEnum(Reg.user_odr)]);
}

test "initialize validates WHO_AM_I classes and standalone mode" {
    var mag = Nmh1000(MockI2c, &test_bus, .ADDR_0x60).default();

    // 0x00: explicit WHO_AM_I error condition
    test_bus.resetDefaults();
    test_bus.regs[@intFromEnum(Reg.who_am_i)] = 0x00;
    try std.testing.expectError(MagError.unexpected_who_am_i, mag.initialize());
    try std.testing.expect(!mag.initialized);
    try std.testing.expectEqual(WhoAmI.error_condition, mag.who_am_i_id);
    try std.testing.expect(!mag.who_am_i_id.isValid());

    // 0xFF: unprogrammed NVM
    test_bus.resetDefaults();
    test_bus.regs[@intFromEnum(Reg.who_am_i)] = 0xFF;
    try std.testing.expectError(MagError.who_am_i_unprogrammed, mag.initialize());
    try std.testing.expect(!mag.initialized);
    try std.testing.expectEqual(WhoAmI.not_programmed, mag.who_am_i_id);
    try std.testing.expect(!mag.who_am_i_id.isValid());

    // 0x02..0xFE: valid customer-defined unique IDs
    for ([_]u8{ 0x02, 0x42, 0xFE }) |custom_id| {
        test_bus.resetDefaults();
        test_bus.regs[@intFromEnum(Reg.who_am_i)] = custom_id;
        try mag.initialize();
        try std.testing.expect(mag.initialized);
        try std.testing.expectEqual(@as(u8, custom_id), @intFromEnum(mag.who_am_i_id));
        try std.testing.expect(mag.who_am_i_id.isValid());
        try std.testing.expect(mag.who_am_i_id.isCustomerDefined());
    }

    // Standalone mode (OPMODE == 0) rejected
    test_bus.resetDefaults();
    test_bus.regs[@intFromEnum(Reg.status)] = @bitCast(Status{ .opmode = false });
    try std.testing.expectError(MagError.not_in_i2c_mode, mag.initialize());
    try std.testing.expect(!mag.initialized);
}

test "enterActive, triggerOneShot, readMag, and setThresholds" {
    test_bus.resetDefaults();

    var mag = Nmh1000(MockI2c, &test_bus, .ADDR_0x60).default();
    try mag.initialize();

    try mag.enterActive(.hz_5);
    try std.testing.expectEqual(Odr.hz_5, mag.odr);
    try std.testing.expectEqual(@as(u8, 0x03), test_bus.regs[@intFromEnum(Reg.user_odr)]);
    try std.testing.expectEqual(@as(u8, 0x08), test_bus.regs[@intFromEnum(Reg.control_reg1)]);

    try mag.setPolarity(.active_low);
    try std.testing.expectEqual(@as(u8, 0x28), test_bus.regs[@intFromEnum(Reg.control_reg1)]);

    try mag.triggerOneShot();
    try std.testing.expectEqual(@as(u8, 0x24), test_bus.regs[@intFromEnum(Reg.control_reg1)]);

    // Valid in-range OUT_M_REG (0x12 << 2 = 0x48, plus reserved lower bits ignored)
    test_bus.regs[@intFromEnum(Reg.out_m_reg)] = (0x12 << 2) | 0x03;
    const sample = try mag.readMag();
    try std.testing.expectEqual(@as(u6, 0x12), sample.raw);
    try std.testing.expect(sample.isInRange());

    // Out-of-range OUT_M_REG (0x25 << 2)
    test_bus.regs[@intFromEnum(Reg.out_m_reg)] = 0x25 << 2;
    const sat = try mag.readMag();
    try std.testing.expectEqual(@as(u6, 0x25), sat.raw);
    try std.testing.expect(!sat.isInRange());

    // Threshold validation and encoding
    try std.testing.expectError(MagError.invalid_threshold, mag.setThresholds(10, 10));
    try std.testing.expectError(MagError.invalid_threshold, mag.setThresholds(5, 8));
    try mag.setThresholds(12, 6);
    try std.testing.expectEqual(@as(u8, 12 << 3), test_bus.regs[@intFromEnum(Reg.user_assert_thresh)]);
    try std.testing.expectEqual(@as(u8, 6 << 3), test_bus.regs[@intFromEnum(Reg.user_clear_thresh)]);
}

test "mode switch failure and bus error propagation" {
    test_bus.resetDefaults();
    var mag = Nmh1000(MockI2c, &test_bus, .ADDR_0x60).default();
    try mag.initialize();

    test_bus.lock_auto_bit = true;
    try std.testing.expectError(MagError.mode_switch_failed, mag.enterActive(.hz_1));

    test_bus.lock_auto_bit = false;
    test_bus.fail_reads = true;
    try std.testing.expectError(MagError.read_error, mag.readMag());

    test_bus.fail_reads = false;
    test_bus.fail_writes = true;
    try std.testing.expectError(MagError.write_error, mag.softReset());
}
