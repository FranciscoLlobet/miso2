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

//! MCXE247 Hardware CRC-32 Driver.
//!
//! Wraps the NXP MCUXpresso SDK `fsl_crc` peripheral driver for standard
//! IEEE 802.3 CRC-32 (polynomial `0x04C11DB7`, initial seed `0xFFFFFFFF`,
//! reflected input/output, final complement; check value `0xCBF43926` for
//! `"123456789"`), matching `std.hash.Crc32` and `fw_crc.zig`.
//!
//! Thread safety:
//! - Hardware register access (`CRC_Init` -> `CRC_WriteData` -> `CRC_Get32bitResult`)
//!   is serialized with a priority-inheriting CMSIS-RTX static mutex when the
//!   kernel is running, and executes directly prior to kernel start.
//! - Streaming `Hasher` instances keep only their 32-bit raw LFSR state on the
//!   caller's stack and acquire the hardware mutex solely for the duration of
//!   each `update()` / `final()` call using `kCrcIntermediateChecksum`, allowing
//!   multiple RTOS tasks to interleave incremental CRC computations safely.

const c = @import("c.zig").c;
const rtx = @import("cmsis_rtx");

pub const CrcError = error{
    not_initialized,
    mutex_error,
};

pub fn Crc32(
    comptime name: []const u8,
    comptime crc_instance: [*c]c.CRC_Type,
) type {
    return struct {
        const Self = @This();

        /// Standard IEEE 802.3 CRC-32 generator polynomial (normal, MSB-first).
        pub const polynomial: u32 = 0x04C1_1DB7;
        /// Standard IEEE 802.3 CRC-32 initial seed value.
        pub const initial_seed: u32 = 0xFFFF_FFFF;
        /// Standard IEEE 802.3 CRC-32 check value for ASCII `"123456789"`.
        pub const check_value: u32 = 0xCBF4_3926;

        const mutex_timeout_ticks: u32 = rtx.osWaitForever;

        /// Incremental streaming CRC-32 hasher backed by the hardware CRC engine.
        ///
        /// Multiple `Hasher` instances may be used concurrently from different
        /// RTOS tasks; each `update()` / `final()` acquires the peripheral mutex
        /// only while feeding its chunk into the hardware registers.
        pub const Hasher = struct {
            parent: *Self,
            state: u32,

            /// Feed `data` into the running CRC-32 computation.
            pub fn update(self: *Hasher, data: []const u8) CrcError!void {
                self.state = try self.parent.updateRaw(data, self.state);
            }

            /// Return the finalized IEEE 802.3 CRC-32 digest without mutating
            /// the running state (further `update()` calls remain valid).
            pub fn final(self: *const Hasher) CrcError!u32 {
                return self.parent.finalizeRaw(self.state);
            }

            /// Reset the streaming state back to `initial_seed`.
            pub fn reset(self: *Hasher) void {
                self.state = initial_seed;
            }
        };

        initialized: bool,
        mutex: rtx.StaticMutex(name ++ "_mtx"),

        pub fn default() Self {
            return .{
                .initialized = false,
                .mutex = undefined,
            };
        }

        fn makeConfig(seed: u32, result_mode: c.crc_result_t) c.crc_config_t {
            return .{
                .polynomial = polynomial,
                .seed = seed,
                .reflectIn = true,
                .reflectOut = true,
                .complementChecksum = true,
                .crcBits = c.kCrcBits32,
                .crcResult = result_mode,
            };
        }

        /// Initialize the RTX mutex and configure the hardware CRC peripheral
        /// for IEEE 802.3 CRC-32.
        pub fn initialize(self: *Self) !void {
            if (self.initialized) return;

            try self.mutex.new(rtx.mutex.osMutexPrioInherit);

            const cfg = makeConfig(initial_seed, c.kCrcFinalChecksum);
            c.CRC_Init(crc_instance, &cfg);

            self.initialized = true;
        }

        /// Disable the hardware CRC peripheral clock gate.
        pub fn deinitialize(self: *Self) CrcError!void {
            if (!self.initialized) return;

            const locked = try self.lock();
            defer self.unlock(locked);

            c.CRC_Deinit(crc_instance);
            self.initialized = false;
        }

        fn lock(self: *Self) CrcError!bool {
            if (c.osKernelGetState() != c.osKernelRunning) return false;
            self.mutex.acquire(mutex_timeout_ticks) catch return CrcError.mutex_error;
            return true;
        }

        fn unlock(self: *Self, locked: bool) void {
            if (locked) {
                self.mutex.release() catch {};
            }
        }

        /// Compute the IEEE 802.3 CRC-32 of `data` in a single hardware pass.
        pub fn hash(self: *Self, data: []const u8) CrcError!u32 {
            return self.hashWithSeed(data, initial_seed);
        }

        /// Compute a finalized CRC-32 over `data` starting from raw LFSR `seed`.
        pub fn hashWithSeed(self: *Self, data: []const u8, seed: u32) CrcError!u32 {
            return self.hashSlicesWithSeed(&.{data}, seed);
        }

        /// Compute the IEEE 802.3 CRC-32 over multiple slices in a single
        /// mutex-protected hardware pass (`CRC_Init` -> `CRC_WriteData` per
        /// slice -> `CRC_Get32bitResult`).
        pub fn hashSlices(self: *Self, slices: []const []const u8) CrcError!u32 {
            return self.hashSlicesWithSeed(slices, initial_seed);
        }

        /// Compute a finalized CRC-32 over multiple slices starting from raw
        /// LFSR `seed`.
        pub fn hashSlicesWithSeed(self: *Self, slices: []const []const u8, seed: u32) CrcError!u32 {
            if (!self.initialized) return CrcError.not_initialized;

            const locked = try self.lock();
            defer self.unlock(locked);

            const cfg = makeConfig(seed, c.kCrcFinalChecksum);
            c.CRC_Init(crc_instance, &cfg);
            for (slices) |slice| {
                if (slice.len > 0) {
                    c.CRC_WriteData(crc_instance, slice.ptr, slice.len);
                }
            }
            return c.CRC_Get32bitResult(crc_instance);
        }

        /// Feed `data` into the hardware CRC engine starting from an intermediate
        /// raw LFSR `state`, returning the updated raw LFSR state.
        pub fn updateRaw(self: *Self, data: []const u8, state: u32) CrcError!u32 {
            if (!self.initialized) return CrcError.not_initialized;
            if (data.len == 0) return state;

            const locked = try self.lock();
            defer self.unlock(locked);

            const cfg = makeConfig(state, c.kCrcIntermediateChecksum);
            c.CRC_Init(crc_instance, &cfg);
            c.CRC_WriteData(crc_instance, data.ptr, data.len);
            return c.CRC_Get32bitResult(crc_instance);
        }

        /// Finalize an intermediate raw LFSR `state` into an IEEE 802.3 CRC-32
        /// digest using hardware output reflection and complement.
        pub fn finalizeRaw(self: *Self, state: u32) CrcError!u32 {
            if (!self.initialized) return CrcError.not_initialized;

            const locked = try self.lock();
            defer self.unlock(locked);

            const cfg = makeConfig(state, c.kCrcFinalChecksum);
            c.CRC_Init(crc_instance, &cfg);
            return c.CRC_Get32bitResult(crc_instance);
        }

        /// Create a streaming `Hasher` initialized with `initial_seed`.
        pub fn hasher(self: *Self) Hasher {
            return self.hasherWithSeed(initial_seed);
        }

        /// Create a streaming `Hasher` initialized with a custom raw LFSR `seed`.
        pub fn hasherWithSeed(self: *Self, seed: u32) Hasher {
            return .{
                .parent = self,
                .state = seed,
            };
        }

        /// Verify one-shot, multi-slice, and chunked streaming hardware CRC-32
        /// against the standard IEEE 802.3 check vector (`"123456789"` -> `0xCBF43926`).
        pub fn selfTest(self: *Self) CrcError!bool {
            const vector = "123456789";

            if (try self.hash(vector) != check_value) {
                return false;
            }

            if (try self.hashSlices(&.{ vector[0..3], vector[3..8], vector[8..9] }) != check_value) {
                return false;
            }

            var h = self.hasher();
            try h.update(vector[0..3]);
            try h.update(vector[3..8]);
            try h.update(vector[8..9]);
            return (try h.final()) == check_value;
        }

        comptime {
            _ = &Self.default;
            _ = &Self.initialize;
            _ = &Self.deinitialize;
            _ = &Self.hash;
            _ = &Self.hashWithSeed;
            _ = &Self.hashSlices;
            _ = &Self.hashSlicesWithSeed;
            _ = &Self.updateRaw;
            _ = &Self.finalizeRaw;
            _ = &Self.hasher;
            _ = &Self.hasherWithSeed;
            _ = &Self.selfTest;
            _ = &Hasher.update;
            _ = &Hasher.final;
            _ = &Hasher.reset;
        }
    };
}
