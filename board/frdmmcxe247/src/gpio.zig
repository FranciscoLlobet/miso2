const c = @import("c.zig").c;

const GPIO_Type = c.GPIO_Type;

pub fn Gpio(
    comptime id_type: type,
    comptime id: id_type,
    comptime gpio: *GPIO_Type,
    comptime pin: u32,
    comptime polarity: bool,
) type {
    return struct {
        pub const GpioCallbackFn = *const fn (id: id_type, val: bool) void;

        callback: ?GpioCallbackFn,

        pub fn default() @This() {
            return .{
                .callback = null,
            };
        }

        inline fn readPin() bool {
            return (@intFromBool(polarity) == c.GPIO_PinRead(gpio, pin));
        }

        pub fn setCallback(self: *@This(), callback: ?GpioCallbackFn) void {
            @atomicStore(?GpioCallbackFn, &self.callback, callback, .release);
        }

        pub fn handleIsr(self: *@This()) void {
            const val = readPin();

            if (@atomicLoad(?GpioCallbackFn, &self.callback, .acquire)) |callback| {
                callback(id, val);
            }
        }
    };
}
