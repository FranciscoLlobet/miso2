const std = @import("std");
const build_options = @import("build_options");
const board = @import("board");
const rtx = @import("cmsis_rtx");
const connection = @import("connection.zig");
const simpleConnection = @import("simpleConnection.zig");
const ntp = @import("ntp.zig");
const mqtt = @import("mqtt.zig");
const http = @import("http.zig");
const sensor = @import("sensor.zig");
const fw_crc = @import("fw_crc.zig");
const settings = @import("settings.zig");
const device_key = @import("device_key.zig");
const fw_key = @import("fw_key.zig");
pub const partition = @import("partition.zig");

/// Board-backed Program Flash partition type (MCXE247 PFlash, 4 KB sector write-back cache).
pub const PFlashPartition = partition.Partition(
    @TypeOf(board.pflash),
    &board.pflash,
    .{},
);

/// Board-backed Data Flash partition type (MCXE247 FlexNVM DFlash, 4 KB sector write-back cache).
pub const DFlashPartition = partition.Partition(
    @TypeOf(board.dflash),
    &board.dflash,
    .{},
);

comptime {
    _ = &PFlashPartition.mount;
    _ = &PFlashPartition.unmount;
    _ = &PFlashPartition.open;
    _ = &PFlashPartition.openDesc;
    _ = &PFlashPartition.close;
    _ = &PFlashPartition.sync;
    _ = &PFlashPartition.tell;
    _ = &PFlashPartition.write;
    _ = &PFlashPartition.read;
    _ = &PFlashPartition.readEof;
    _ = &PFlashPartition.lseek;
    _ = &PFlashPartition.rewind;
    _ = &PFlashPartition.truncate;
    _ = &PFlashPartition.erase;

    _ = &DFlashPartition.mount;
    _ = &DFlashPartition.unmount;
    _ = &DFlashPartition.open;
    _ = &DFlashPartition.openDesc;
    _ = &DFlashPartition.close;
    _ = &DFlashPartition.sync;
    _ = &DFlashPartition.write;
    _ = &DFlashPartition.read;
    _ = &DFlashPartition.erase;

    _ = &@TypeOf(board.pflash).programSection;
    _ = &@TypeOf(board.pflash).verifyErase;
    _ = &@TypeOf(board.pflash).verifyProgram;
    _ = &@TypeOf(board.pflash).getProtection;
    _ = &@TypeOf(board.pflash).setProtection;

    _ = &@TypeOf(board.dflash).programSection;
    _ = &@TypeOf(board.dflash).verifyErase;
    _ = &@TypeOf(board.dflash).verifyProgram;
    _ = &@TypeOf(board.dflash).getProtection;
    _ = &@TypeOf(board.dflash).setProtection;

    _ = &@TypeOf(board.flexram).enable;
    _ = &@TypeOf(board.flexram).write;
    _ = &@TypeOf(board.flexram).read;

    _ = &@TypeOf(board.eeprom).enable;
    _ = &@TypeOf(board.eeprom).partition;
    _ = &@TypeOf(board.eeprom).write;
    _ = &@TypeOf(board.eeprom).read;
    _ = &@TypeOf(board.eeprom).quickWriteEnable;
    _ = &@TypeOf(board.eeprom).quickWriteStatus;
    _ = &@TypeOf(board.eeprom).quickWriteRecover;
    _ = &@TypeOf(board.eeprom).getProtection;
    _ = &@TypeOf(board.eeprom).setProtection;
}

var jobQueue = rtx.JobQueue(
    rtx.JobMsg(anyopaque),
    "MainJobQueue",
    4096,
    .osPriorityAboveNormal,
    10,
    rtx.jobQueue.default_mq_attr,
    rtx.jobQueue.default_task_attr,
).default();

var ntpService: ntp.Ntp(
    connection.Connection(
        simpleConnection.LwipConnection(.udp_ip4),
    ),
) = undefined;

var httpClient: http.HttpClient(
    connection.Connection(
        simpleConnection.LwipConnection(.tcp_ip4),
    ),
) = undefined;

const mainRunType = struct {
    const main_event_wait_period: u32 = 1000;
    const http_test_uri: std.Uri = std.Uri.parse(build_options.http_test_url) catch unreachable;

    sntp_uri_buf: [settings.max_uri_len]u8,
    sntp_uri: std.Uri,
    mqtt_uri_buf: [settings.max_uri_len]u8,
    mqtt_uri: std.Uri,
    mqtt_client_id_buf: [settings.max_client_id_len]u8,
    mqtt_client_id: []const u8,

    thread: rtx.StaticThread(
        @This(),
        8192,
        "main",
        runner,
    ),

    //    ntpResponse: ntp.ntp_response,
    ntpSyncTime: u32,
    ntpSyncCount: u32,
    ntpLastPeer: ?ntp.PeerAddress,

    ntpTimer: rtx.StaticTimer(
        @This(),
        "ntpTimer",
        ntp_trigger,
    ),

    sensorTimer: rtx.StaticTimer(
        @This(),
        "SensorTimer1",
        sensor_timer_trigger,
    ),

    mainState: struct {
        dhcp_up: bool,
        ntp_acquired: bool,
        mqtt_running: bool,
        http_test_done: bool,
    } = .{
        .dhcp_up = false,
        .ntp_acquired = false,
        .mqtt_running = false,
        .http_test_done = false,
    },

    pub const mainEvents = enum(u32) {
        tcp_ip_init_done = 1 << 0,
        trigger_ntp = 1 << 1,
        ntp_aquired = 1 << 2,
        dhcp_up = 1 << 3,
        dhcp_down = 1 << 4,
        mqtt_started = 1 << 5,
        mqtt_connected = 1 << 6,
        mqtt_disconnected = 1 << 7,
        mqtt_error = 1 << 8,
        mqtt_ping = 1 << 9,
        accel_int1 = 1 << 10,
        accel_int2 = 1 << 11,
    };

    pub fn ntp_trigger(self: *@This()) void {
        _ = self.thread.flagsSet(@intFromEnum(mainEvents.trigger_ntp)) catch {};
    }

    pub fn sensor_timer_trigger(self: *@This()) void {
        _ = self;
    }

    pub fn new(self: *@This()) rtx.osError!void {
        try board.lpuart2.initialize();

        try self.thread.new(
            self,
            0,
            .osPriorityNormal,
        );

        try self.ntpTimer.new(
            .osTimerOnce,
            self,
            0,
        );

        try mqtt.service.init();
    }

    fn tcpip_init_done(arg: ?*anyopaque) callconv(.c) void {
        const thread = rtx.thread.create(arg) catch unreachable;

        _ = thread.flagsSet(@intFromEnum(mainEvents.tcp_ip_init_done)) catch unreachable;
    }

    fn getHostByName(name: []u8) board.c.ip_addr_t {
        var ipAddr: board.c.ip_addr_t = undefined;

        _ = board.c.netconn_gethostbyname(name.ptr, &ipAddr);

        return ipAddr;
    }

    /// Send DHCP up or down notification to main loop
    fn dhcp_up_down(arg: ?*anyopaque, up_down: bool) void {

        // Get thread to notify from arg
        const tread = rtx.thread.create(arg) catch unreachable;

        _ = tread.flagsSet(
            @intFromEnum(if (up_down) mainEvents.dhcp_up else mainEvents.dhcp_down),
        ) catch unreachable;
    }

    /// Send MQTT lifecycle event notifications to main loop
    fn mqtt_event_cb(arg: ?*anyopaque, event: mqtt.MqttClientEvent) void {
        const thread = rtx.thread.create(arg) catch return;

        const flag: mainEvents = switch (event) {
            .connected => .mqtt_connected,
            .disconnected => .mqtt_disconnected,
            .error_state => .mqtt_error,
            .ping => .mqtt_ping,
        };

        _ = thread.flagsSet(@intFromEnum(flag)) catch {};
    }

    var accel_test_cb_hits: u32 = 0;
    var accel_test_last_val: bool = false;

    fn accel_int_cb(id: board.GpioId, val: bool) void {
        _ = @atomicRmw(u32, &accel_test_cb_hits, .Add, 1, .monotonic);
        @atomicStore(bool, &accel_test_last_val, val, .monotonic);

        if (!val) return;

        const flag: mainEvents = switch (id) {
            .accel_int1 => .accel_int1,
            .accel_int2 => .accel_int2,
        };

        _ = main_task.thread.flagsSet(@intFromEnum(flag)) catch {};
    }

    fn orientation_cb(_: ?*anyopaque, event: sensor.SensorEvent) void {
        switch (event) {
            .orientation => |reading| {
                if (reading.changed or reading.source == .hw_orient) {
                    _ = board.c.printf(
                        "Orientation [%s] -> %s (mg: x=%d y=%d z=%d)\r\n",
                        reading.source.name(),
                        reading.orientation.name(),
                        reading.mg.x,
                        reading.mg.y,
                        reading.mg.z,
                    );
                }
            },
            .freefall => {
                _ = board.c.printf("FREEFALL detected!\r\n");
            },
        }
    }

    /// One-shot DRDY interrupt self-test for INT1 or INT2 (no board movement required).
    fn accelInterruptSelfTest(self: *@This(), comptime pin: board.accel.IntPin) !board.accel.AccelData {
        const gpio_pin = switch (pin) {
            .int1 => &board.gpio_accel_int1,
            .int2 => &board.gpio_accel_int2,
        };
        const pin_num: u32 = switch (pin) {
            .int1 => board.c.BOARD_INITACCELPINS_ACCEL_INT1_PIN,
            .int2 => board.c.BOARD_INITACCELPINS_ACCEL_INT2_PIN,
        };
        const event_flag: u32 = @intFromEnum(switch (pin) {
            .int1 => mainEvents.accel_int1,
            .int2 => mainEvents.accel_int2,
        });

        // Reset sensor interrupt/buffer state and clear any latched SRC_DRDY from a
        // previous run (an MCU/debugger reset does not power-cycle the FXLS8974CF).
        try board.accelerometer.enterStandby();
        try board.accelerometer.disableInterrupts();
        try board.accelerometer.disableSdcd();
        try board.accelerometer.configureBuffer(.{ .buf_mode = .disabled }, .{ .buf_flush = true });
        _ = try board.accelerometer.readAccel();
        _ = try board.accelerometer.readIntStatus();

        try board.accelerometer.configureInterrupts(
            .{
                .int_pol = .active_high,
                .int_pp_od = .push_pull,
                .drdy_pul = false,
            },
            .{ .drdy_int2 = pin },
            .{
                .boot_dis = true,
                .drdy_en = true,
            },
        );

        @atomicStore(u32, &accel_test_cb_hits, 0, .monotonic);
        @atomicStore(bool, &accel_test_last_val, false, .monotonic);
        _ = self.thread.flagsClear(event_flag) catch {};
        gpio_pin.setCallback(accel_int_cb);
        defer {
            gpio_pin.setCallback(null);
            board.accelerometer.enterStandby() catch {};
            board.accelerometer.disableInterrupts() catch {};
            _ = board.accelerometer.readAccel() catch {};
            _ = self.thread.flagsClear(event_flag) catch {};
        }

        try board.accelerometer.enterActive(.g2, .hz_50);

        const flags = try self.thread.flagsWait(event_flag, .osFlagsWaitAny, 100);
        if (flags == null) {
            const int_st = board.accelerometer.readReg(.int_status) catch 0xFF;
            const sys_m = board.accelerometer.readReg(.sys_mode) catch 0xFF;
            const cfg4 = board.accelerometer.readReg(.sens_config4) catch 0xFF;
            const en = board.accelerometer.readReg(.int_en) catch 0xFF;
            const sel = board.accelerometer.readReg(.int_pin_sel) catch 0xFF;
            const pin_lvl = board.c.GPIO_PinRead(board.c.GPIOE, pin_num);
            const isfr = board.c.GPIO_PortGetInterruptFlags(board.c.GPIOE);
            const hits = @atomicLoad(u32, &accel_test_cb_hits, .monotonic);
            const last_val: u32 = @intFromBool(@atomicLoad(bool, &accel_test_last_val, .monotonic));
            _ = board.c.printf(
                "  diag: int_st=0x%02x sys=0x%02x cfg4=0x%02x en=0x%02x sel=0x%02x pin=%u isfr=0x%08x hits=%u last=%u\r\n",
                int_st,
                sys_m,
                cfg4,
                en,
                sel,
                pin_lvl,
                isfr,
                hits,
                last_val,
            );
            return error.AccelIntTimeout;
        }

        const status = try board.accelerometer.readIntStatus();
        if (!status.src_drdy) {
            return error.UnexpectedIntStatus;
        }

        return try board.accelerometer.readAccel();
    }

    /// Main task loop runner
    fn runner(self: ?*@This()) void {
        self.?.ntpSyncTime = 0;
        self.?.ntpSyncCount = 0;
        self.?.ntpLastPeer = null;
        self.?.mainState = .{
            .dhcp_up = false,
            .ntp_acquired = false,
            .mqtt_running = false,
            .http_test_done = false,
        };

        board.lpuart2.write("MISO2 starting\r\n") catch {};

        // Initialize FlashDB settings partition (auto-formats & seeds defaults on blank flash)
        self.?.sntp_uri = std.Uri.parse(settings.Defaults.sntp_uri) catch unreachable;
        self.?.mqtt_uri = std.Uri.parse(settings.Defaults.mqtt_uri) catch unreachable;
        self.?.mqtt_client_id = settings.Defaults.mqtt_client_id;

        if (settings.init()) |init_status| {
            const boot_cnt = settings.incrementBootCount() catch 0;
            if (settings.getSntpUri(&self.?.sntp_uri_buf)) |uri| {
                self.?.sntp_uri = uri;
            } else |_| {}
            if (settings.getMqttUri(&self.?.mqtt_uri_buf)) |uri| {
                self.?.mqtt_uri = uri;
            } else |_| {}
            if (settings.getMqttClientId(&self.?.mqtt_client_id_buf)) |cid| {
                self.?.mqtt_client_id = cid;
            } else |_| {}

            _ = board.c.printf(
                "Settings ready (%s, boot=%u)\r\n",
                @tagName(init_status).ptr,
                boot_cnt,
            );

            // Ensure the device P-256 EC keypair exists in the KV store (generates once on first boot).
            if (device_key.ensureKeypair()) |key_status| {
                var pub_b64_buf: [device_key.pub_key_spki_base64_buf_len]u8 = undefined;
                if (device_key.getPublicKeyBase64(&pub_b64_buf)) |_| {
                    _ = board.c.printf(
                        "Device EC key ready (%s): %s\r\n",
                        @tagName(key_status).ptr,
                        &pub_b64_buf,
                    );
                } else |err| {
                    _ = board.c.printf("Device EC key ready (%s), pub export FAIL (%s)\r\n", @tagName(key_status).ptr, @errorName(err).ptr);
                }
            } else |err| {
                _ = board.c.printf("Device EC key init FAIL (%s)\r\n", @errorName(err).ptr);
            }

            // Report active firmware verification public key (KV store override or embedded bootstrap).
            var fw_pub_b64_buf: [fw_key.spki_base64_buf_len]u8 = undefined;
            if (fw_key.getActiveKeyBase64(&fw_pub_b64_buf)) |active| {
                _ = board.c.printf(
                    "FW verify key ready (%s): %s\r\n",
                    @tagName(active.source).ptr,
                    &fw_pub_b64_buf,
                );
            } else |_| {
                _ = board.c.printf("FW verify key not provisioned (no bootstrap or KV key)\r\n");
            }
        } else |err| {
            _ = board.c.printf("Settings init FAIL (%s); using compile-time defaults\r\n", @errorName(err).ptr);
        }

        // Startup firmware integrity self-check (hardware IEEE 802.3 CRC-32 over 0x00000000..__fw_length)
        const crc_report = fw_crc.selfTest(&board.crc32);
        switch (crc_report.status) {
            .pass => {
                _ = board.c.printf(
                    "FW CRC-32 self-test PASS (len=%u B, crc=0x%08x, check=0x%08x)\r\n",
                    crc_report.fw_length,
                    crc_report.crc_word,
                    crc_report.computed_crc,
                );
            },
            .invalid_length, .crc_mismatch, .hw_error => {
                _ = board.c.printf(
                    "FW CRC-32 self-test FAIL (%s: len=0x%08x, crc=0x%08x, check=0x%08x)\r\n",
                    @tagName(crc_report.status).ptr,
                    crc_report.fw_length,
                    crc_report.crc_word,
                    crc_report.computed_crc,
                );
                board.led_red.set();
                while (true) {}
            },
        }

        // Test again the Who am I registers
        board.accelerometer.whoAmI() catch unreachable;

        board.magnetometer.whoAmI() catch unreachable;

        // Accelerometer INT1 / INT2 DRDY self-test
        if (self.?.accelInterruptSelfTest(.int1)) |sample| {
            const mg = sample.toMilliG(.g2);
            _ = board.c.printf("ACCEL INT1 self-test PASS (mg: x=%d y=%d z=%d)\r\n", mg.x, mg.y, mg.z);
        } else |err| {
            _ = board.c.printf("ACCEL INT1 self-test FAIL: %s\r\n", @errorName(err).ptr);
        }

        if (self.?.accelInterruptSelfTest(.int2)) |sample| {
            const mg = sample.toMilliG(.g2);
            _ = board.c.printf("ACCEL INT2 self-test PASS (mg: x=%d y=%d z=%d)\r\n", mg.x, mg.y, mg.z);
        } else |err| {
            _ = board.c.printf("ACCEL INT2 self-test FAIL: %s\r\n", @errorName(err).ptr);
        }

        sensor.orientation.setCallback(orientation_cb, self);
        sensor.orientation.start(.osPriorityNormal) catch |err| {
            _ = board.c.printf("Orientation sensor start FAIL: %s\r\n", @errorName(err).ptr);
        };

        // ---------------------------------------------------------------

        // Use unique per-device MAC address derived from silicon ID.
        board.ethernet.enetConfig.init();

        // ---------------------------------------------------------------
        // lwIP init
        // ---------------------------------------------------------------
        board.c.tcpip_init(
            tcpip_init_done,
            self.?.thread.thread.id,
        );

        _ = self.?.thread.flagsWait(
            @intFromEnum(mainEvents.tcp_ip_init_done),
            .osFlagsWaitAny,
            rtx.osWaitForever,
        ) catch unreachable;

        board.netif.add() catch unreachable;

        board.netif.set_callbacks(
            dhcp_up_down,
            self.?.thread.getId(),
        );

        mqtt.service.setEventCallback(
            mqtt_event_cb,
            self.?.thread.getId(),
        );

        board.netif.dhcp_set_struct();

        board.netif.set_default() catch unreachable;

        board.netif.set_up();

        while (board.c.ERR_OK != board.c.ethernetif_wait_linkup(
            board.netif.getReference(),
            5000,
        )) {
            //
        }

        board.netif.dhcp_start();

        board.lpuart2.write("DHCP started\r\n") catch {};

        // ---------------------------------------------------------------
        // Polling loop — drives lwIP at POLL_MS intervals
        // ---------------------------------------------------------------
        //var last_print_ms: u32 = 0;
        //var dhcp_bound = false;

        //var state: u32 = 0;
        //_ = state;

        // Clear all flags
        //self.?.thread.flagsClear(rtx.core.osFlagsValidAll);

        while (true) {

            // Get current state

            // state no-linkup
            // ...

            // State dhcp not available
            // ...

            // Process input
            //board.netif.input() catch unreachable;

            // Check timeouts
            //board.c.sys_check_timeouts();

            // periodic state

            // Process events
            if (self.?.thread.flagsWait(
                rtx.osFlagsValidAll,
                .osFlagsWaitAny,
                main_event_wait_period,
            ) catch null) |flags| {

                // NTP time acquisition stopped
                if (0 != (flags & @intFromEnum(mainEvents.ntp_aquired))) {
                    self.?.ntpSyncTime = board.system_rtc.get_timestamp();
                    self.?.ntpSyncCount = 0;
                    self.?.ntpLastPeer = null;

                    // Re-sync in 15minutes
                    self.?.ntpTimer.start(@as(u32, 15 * 60 * 1000)) catch unreachable;

                    _ = board.c.printf("NTP Acquired: %u\r\n", self.?.ntpSyncTime);

                    if (!self.?.mainState.ntp_acquired) {
                        self.?.mainState.ntp_acquired = true;

                        mqtt.service.start(
                            &self.?.mqtt_uri,
                            self.?.mqtt_client_id,
                            .osPriorityNormal,
                        ) catch unreachable;
                    }

                    self.?.mainState.dhcp_up = true;
                }

                // NTP Timer trigger
                if (0 != (flags & @intFromEnum(mainEvents.trigger_ntp))) {
                    self.?.process_ntp_trigger(&self.?.sntp_uri) catch unreachable;
                }

                // DHCP is up
                if (0 != (flags & @intFromEnum(mainEvents.dhcp_up))) {
                    _ = board.c.printf("DHCP up \n\r");
                    self.?.ntpTimer.start(1000) catch unreachable;
                    self.?.mainState.dhcp_up = true;

                    if (!self.?.mainState.http_test_done) {
                        self.?.mainState.http_test_done = true;
                        self.?.run_http_head_test(&http_test_uri);
                    }
                }

                // DHCP is down
                if (0 != (flags & @intFromEnum(mainEvents.dhcp_down))) {
                    self.?.ntpTimer.stop() catch unreachable;
                    self.?.ntpSyncCount = 0;
                    self.?.ntpLastPeer = null;
                    self.?.mainState.dhcp_up = false;
                }

                // MQTT lifecycle events
                if (0 != (flags & @intFromEnum(mainEvents.mqtt_connected))) {
                    self.?.mainState.mqtt_running = true;
                    _ = board.c.printf("MQTT connected\r\n");
                }

                if (0 != (flags & @intFromEnum(mainEvents.mqtt_disconnected))) {
                    self.?.mainState.mqtt_running = false;
                    _ = board.c.printf("MQTT disconnected\r\n");
                }

                if (0 != (flags & @intFromEnum(mainEvents.mqtt_error))) {
                    self.?.mainState.mqtt_running = false;
                    _ = board.c.printf("MQTT error\r\n");
                }

                if (0 != (flags & @intFromEnum(mainEvents.mqtt_ping))) {
                    _ = board.c.printf("MQTT ping\r\n");
                }
            } else {
                // No event during time loop
            }

            // Process state

            _ = board.c.printf("Loop \n\r");
        }

        unreachable;
    }

    fn run_http_head_test(_: *@This(), uri: *const std.Uri) void {
        _ = board.c.printf(
            "HTTP HEAD test: %.*s\r\n",
            @as(c_int, @intCast(build_options.http_test_url.len)),
            build_options.http_test_url.ptr,
        );

        if (httpClient.head(uri, 5)) |parsed| {
            const content_len: u32 = @intCast(parsed.content_length orelse 0);
            const content_type_str = if (parsed.content_type) |ct| ct.getString() else "none";
            const ranges_str: [*:0]const u8 = if (parsed.accept_ranges) |ar| switch (ar) {
                .bytes => "bytes",
                .none => "none",
            } else "unset";
            _ = board.c.printf(
                "HTTP HEAD PASS: HTTP/1.%u %u (content-length=%u, type=%.*s, accept-ranges=%s)\r\n",
                parsed.minor_version,
                parsed.status_code,
                content_len,
                @as(c_int, @intCast(content_type_str.len)),
                content_type_str.ptr,
                ranges_str,
            );
            if (parsed.getEtag()) |etag| {
                _ = board.c.printf(
                    "HTTP ETag: %.*s\r\n",
                    @as(c_int, @intCast(etag.len)),
                    etag.ptr,
                );
            }
        } else |err| {
            _ = board.c.printf("HTTP HEAD FAIL: %s\r\n", @errorName(err).ptr);
        }
    }

    inline fn process_ntp_trigger(
        self: *@This(),
        uri: *const std.Uri,
    ) rtx.osError!void {
        self.ntpTimer.stop() catch {};

        if (ntpService.getTimeFromServer(
            uri,
            board.rtc.unix_to_ntp(
                board.system_rtc.get_timestamp(),
            ),
            kernel.getTickCount(),
        )) |ntpResponse| {
            const server_unix_s = board.rtc.ntp_to_unix(ntpResponse.timestamp_s);
            const current_unix_s = board.system_rtc.get_timestamp();
            const time_diff: u64 = @abs(
                @as(i64, @intCast(server_unix_s)) - @as(i64, @intCast(current_unix_s)),
            );
            const peer_changed = if (self.ntpLastPeer) |last_peer|
                !last_peer.eql(ntpResponse.peer_addr)
            else
                false;

            var sync_established = false;

            if (time_diff > 4) {
                // Large offset: step RTC and count this as the 1st consecutive attempt.
                _ = board.system_rtc.set_timestamp(server_unix_s);
                self.ntpSyncCount = 1;
                self.ntpLastPeer = ntpResponse.peer_addr;
            } else if (time_diff <= 2) {
                // Within tolerance: avoid stopping RTC / resetting TSR.
                // Accept 2 attempts from different peers or 3 from the same peer.
                self.ntpSyncCount += 1;
                if (self.ntpSyncCount >= 3 or (self.ntpSyncCount >= 2 and peer_changed)) {
                    sync_established = true;
                }
                self.ntpLastPeer = ntpResponse.peer_addr;
            } else {
                // 2 < time_diff <= 4: correct drift without breaking an ongoing streak.
                _ = board.system_rtc.set_timestamp(server_unix_s);
                if (self.ntpSyncCount == 0) {
                    self.ntpSyncCount = 1;
                }
                self.ntpLastPeer = ntpResponse.peer_addr;
            }

            if (sync_established) {
                _ = try self.thread.flagsSet(@intFromEnum(mainEvents.ntp_aquired));
            } else {
                const nextSyncTime: u32 = if (ntpResponse.poll_interval > (60 * 60))
                    @as(u32, 60 * 60 * 1000)
                else
                    (ntpResponse.poll_interval * 1000);

                try self.ntpTimer.start(nextSyncTime);
            }
            //_ = board.c.printf("NTP Sync: %u, %d\r\n", ntpResponse.timestamp_s, time_diff);
        } else |_| {
            self.ntpSyncCount = 0;
            self.ntpLastPeer = null;
            try self.ntpTimer.start(16000);
        }
    }

    pub fn job(_: ?*anyopaque) void {
        //
    }
};

var main_task: mainRunType = undefined;
var kernel = rtx.Kernel(
    idleThread,
    errorNotify,
).default();

export fn zmain() noreturn {
    // Board and Kernel init
    board.initPreKernel();
    kernel.initialize() catch unreachable;
    board.initialize();

    main_task.new() catch unreachable;
    jobQueue.initialize() catch unreachable;
    kernel.start() catch unreachable;
    unreachable;
}

const RtxErrorInfo = struct {
    code: ?rtx.osError = null,
    object_id: ?*anyopaque = null,
    thread_name: ?[*:0]const u8 = null,
};

var rtx_error_info: RtxErrorInfo = .{};

fn errorNotify(code: rtx.osError, object_id: ?*anyopaque) noreturn {
    rtx_error_info = .{
        .code = code,
        .object_id = object_id,
        .thread_name = if (code == rtx.osError.osRtxErrorStackOverflow and object_id != null)
            board.c.osThreadGetName(object_id)
        else
            null,
    };

    board.led_red.set();

    while (true) {}
    unreachable;
}

fn idleThread(_: ?*anyopaque) noreturn {
    while (true) {
        _ = kernel.kernelSuspend();
        kernel.kernelResume(0);
    }
    unreachable;
}

export fn _start() linksection(".init") callconv(.naked) void {
    asm volatile ("b Reset_Handler");
}

export fn malloc(_: usize) callconv(.c) ?*anyopaque {
    unreachable;
}
