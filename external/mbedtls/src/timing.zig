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

//! Zero-allocation DTLS retransmission timer (`mbedtls_ssl_set_timer_cb`) backed
//! by `mbedtls_ms_time()` (RTX5 1 kHz monotonic tick on MCXE247, OS monotonic
//! clock on host).
//!
//! Unlike creating per-connection RTOS software timers, this timestamp-based
//! state machine consumes zero kernel objects and zero dynamic memory.

const core = @import("core.zig");
const c = core.c;

/// Mbed TLS `f_get_delay` return states.
pub const DelayState = enum(c_int) {
    cancelled = -1,
    running = 0,
    intermediate_passed = 1,
    final_passed = 2,
};

/// Monotonic millisecond clock function used by `TimingDelay`.
pub const ClockMsFn = *const fn () i64;

fn defaultClockMs() i64 {
    return @intCast(c.mbedtls_ms_time());
}

/// Per-connection DTLS delay timer context compatible with `mbedtls_ssl_set_timer_cb`.
pub const TimingDelay = struct {
    start_ms: i64 = 0,
    int_ms: u32 = 0,
    fin_ms: u32 = 0,
    clock_fn: ClockMsFn = defaultClockMs,

    pub fn init() TimingDelay {
        return .{};
    }

    /// Create a timer driven by a custom clock source (useful for deterministic unit tests).
    pub fn initWithClock(clock_fn: ClockMsFn) TimingDelay {
        return .{ .clock_fn = clock_fn };
    }

    /// Set intermediate and final retransmission delays in milliseconds.
    /// Passing `fin_ms == 0` cancels the timer.
    pub fn setDelay(self: *TimingDelay, int_ms: u32, fin_ms: u32) void {
        self.int_ms = int_ms;
        self.fin_ms = fin_ms;
        if (fin_ms != 0) {
            self.start_ms = self.clock_fn();
        }
    }

    /// Query the current delay state relative to when `setDelay` was called.
    pub fn getDelay(self: *const TimingDelay) DelayState {
        if (self.fin_ms == 0) return .cancelled;
        const now = self.clock_fn();
        const elapsed: i64 = now - self.start_ms;
        if (elapsed >= @as(i64, self.fin_ms)) return .final_passed;
        if (self.int_ms != 0 and elapsed >= @as(i64, self.int_ms)) return .intermediate_passed;
        return .running;
    }

    /// C-ABI `f_set_delay` callback for `mbedtls_ssl_set_timer_cb`.
    pub fn setDelayC(ctx: ?*anyopaque, int_ms: u32, fin_ms: u32) callconv(.c) void {
        const self: *TimingDelay = @ptrCast(@alignCast(ctx orelse return));
        self.setDelay(int_ms, fin_ms);
    }

    /// C-ABI `f_get_delay` callback for `mbedtls_ssl_set_timer_cb`.
    pub fn getDelayC(ctx: ?*anyopaque) callconv(.c) c_int {
        const self: *const TimingDelay = @ptrCast(@alignCast(ctx orelse return @intFromEnum(DelayState.cancelled)));
        return @intFromEnum(self.getDelay());
    }
};
