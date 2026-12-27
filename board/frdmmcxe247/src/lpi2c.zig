const c = @import("c.zig").c;

const rtx = @import("cmsis_rtx");

pub const Lpi2cError = error{
    invalid_argument,
    busy,
    nak,
    pin_low_timeout,
    arbitration_lost,
    fifo_error,
    bit_error,
    timeout,
    lpi2c_error,
};

const TransferStatus = struct {
    elements: usize,
    status: c.status_t,
};

inline fn error_map(ret: c.status_t) Lpi2cError!void {
    return switch (ret) {
        @as(c.status_t, @intCast(c.kStatus_Success)) => {},
        @as(c.status_t, @intCast(c.kStatus_InvalidArgument)) => Lpi2cError.invalid_argument,
        @as(c.status_t, @intCast(c.kStatus_LPI2C_Busy)) => Lpi2cError.busy,
        @as(c.status_t, @intCast(c.kStatus_LPI2C_Nak)) => Lpi2cError.nak,
        @as(c.status_t, @intCast(c.kStatus_LPI2C_PinLowTimeout)) => Lpi2cError.pin_low_timeout,
        @as(c.status_t, @intCast(c.kStatus_LPI2C_ArbitrationLost)) => Lpi2cError.arbitration_lost,
        @as(c.status_t, @intCast(c.kStatus_LPI2C_FifoError)) => Lpi2cError.fifo_error,
        @as(c.status_t, @intCast(c.kStatus_LPI2C_BitError)) => Lpi2cError.bit_error,
        @as(c.status_t, @intCast(c.kStatus_LPI2C_Timeout)) => Lpi2cError.timeout,
        else => Lpi2cError.lpi2c_error,
    };
}

pub fn lpi2c_if(
    comptime name: []const u8,
    comptime lpi2c_instance: [*c]c.LPI2C_Type,
    comptime lpi2c_master_config: [*c]const c.lpi2c_master_config_t,
) type {
    return struct {
        const mutex_timeout_ticks: u32 = 100;
        const transfer_timeout_ticks: u32 = rtx.osWaitForever;

        /// Base peripheral handle
        handle: [*c]c.LPI2C_Type,

        /// Master configuration
        master_config: @TypeOf(lpi2c_master_config),

        master_handle: c.lpi2c_master_handle_t,

        queue: rtx.StaticMessageQueue(TransferStatus, 1, name ++ "_mq"),

        mutex: rtx.StaticMutex(name ++ "_mtx"),

        freq: u32,

        fn master_transfer_callback(
            base: [*c]c.LPI2C_Type,
            handle: [*c]c.lpi2c_master_handle_t,
            completionStatus: c.status_t,
            userData: ?*anyopaque,
        ) callconv(.c) void {
            _ = base;

            const self: *@This() = @ptrCast(@alignCast(userData orelse return));

            const elements: usize = if (handle) |h| blk: {
                if (completionStatus == @as(c.status_t, @intCast(c.kStatus_Success))) {
                    break :blk h.*.transfer.dataSize;
                }
                break :blk h.*.transfer.dataSize -| h.*.remainingBytes;
            } else 0;

            const msg: TransferStatus = .{
                .elements = elements,
                .status = completionStatus,
            };

            // Non-blocking put (timeout = 0) required from ISR context in CMSIS-RTOS2.
            self.queue.put(&msg, 0, rtx.osWaitNever) catch {};
        }

        pub fn default() @This() {
            return .{
                .handle = lpi2c_instance,
                .master_config = lpi2c_master_config,
                .master_handle = undefined,
                .queue = rtx.StaticMessageQueue(TransferStatus, 1, name ++ "_mq").default(),
                .mutex = undefined,
                .freq = undefined,
            };
        }

        pub fn initialize(self: *@This()) !void {
            try self.queue.new(0);
            try self.mutex.new(rtx.mutex.osMutexPrioInherit);
        }

        pub fn deinitialize(self: *@This()) !void {
            _ = self;
            //self.disable();
        }

        pub fn enable(self: *@This()) !void {
            c.LPI2C_MasterTransferCreateHandle(
                self.handle,
                &self.master_handle,
                master_transfer_callback,
                @ptrCast(self),
            );
            c.LPI2C_MasterEnable(self.handle, true);
        }

        pub fn disable(self: *@This()) void {
            c.LPI2C_MasterEnable(self.handle, false);
        }

        pub fn write(
            self: *@This(),
            addr: u16,
            sub_addr: ?u8,
            data: []const u8,
        ) !usize {
            return self.start_transfer(
                addr,
                sub_addr,
                @constCast(data),
                @intCast(c.kLPI2C_Write),
            );
        }

        pub fn read(
            self: *@This(),
            addr: u16,
            sub_addr: ?u8,
            data: []u8,
        ) ![]u8 {
            const count = try self.start_transfer(
                addr,
                sub_addr,
                data,
                @intCast(c.kLPI2C_Read),
            );
            return data[0..count];
        }

        inline fn start_transfer(
            self: *@This(),
            addr: u16,
            sub_add: ?u8,
            data: []u8,
            direction: c.lpi2c_direction_t,
        ) !usize {
            var transfer_config: c.lpi2c_master_transfer_t = .{
                .flags = @intCast(c.kLPI2C_TransferDefaultFlag),
                .slaveAddress = @intCast(addr),
                .direction = direction,
                .subaddress = sub_add orelse 0,
                .subaddressSize = if (sub_add != null) 1 else 0,
                .data = data.ptr,
                .dataSize = data.len,
            };

            // If kernel is not running, fall back to blocking transfer.
            if (c.osKernelGetState() != c.osKernelRunning) {
                try error_map(c.LPI2C_MasterTransferBlocking(
                    self.handle,
                    &transfer_config,
                ));
                return data.len;
            }

            try self.mutex.acquire(mutex_timeout_ticks);
            defer self.mutex.release() catch {};

            const status_flags = c.LPI2C_MasterGetStatusFlags(self.handle);
            _ = c.LPI2C_MasterCheckAndClearError(self.handle, status_flags);

            try self.queue.reset();

            try error_map(c.LPI2C_MasterTransferNonBlocking(
                self.handle,
                &self.master_handle,
                &transfer_config,
            ));
            errdefer c.LPI2C_MasterTransferAbort(self.handle, &self.master_handle);

            const received = (try self.queue.getMsg(transfer_timeout_ticks)) orelse
                return Lpi2cError.timeout;

            try error_map(received.msg.status);
            return received.msg.elements;
        }
    };
}
