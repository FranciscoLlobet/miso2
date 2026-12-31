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

//! Static memory-pool allocator facade for Mbed TLS (`MBEDTLS_MEMORY_BUFFER_ALLOC_C`).
//!
//! Mbed TLS makes variable-sized allocations ranging from small MPI/ASN.1 nodes
//! (16-128 B) up to TLS record I/O buffers (2-4 KiB). In environments where libc
//! `malloc()` is disabled or strictly bounded (such as MCXE247 with `malloc() ->
//! unreachable`), this module backs `mbedtls_calloc` / `mbedtls_free` with a
//! statically sized, 8-byte aligned pool buffer with coalescing, integrity
//! verification, optional RTX5 mutex locking (`MBEDTLS_THREADING_C`), and peak
//! watermark telemetry (`MBEDTLS_MEMORY_DEBUG`).

const std = @import("std");
const core = @import("core.zig");
const c = core.c;

/// Automatic heap integrity verification policy for `mbedtls_memory_buffer_set_verify`.
pub const VerifyMode = enum(c_int) {
    none = c.MBEDTLS_MEMORY_VERIFY_NONE,
    on_alloc = c.MBEDTLS_MEMORY_VERIFY_ALLOC,
    on_free = c.MBEDTLS_MEMORY_VERIFY_FREE,
    always = c.MBEDTLS_MEMORY_VERIFY_ALWAYS,
};

/// Watermark and block statistics reported by the static memory pool.
/// When `MBEDTLS_MEMORY_DEBUG` is disabled, fields report zero.
pub const Stats = struct {
    capacity_bytes: usize,
    cur_used_bytes: usize,
    cur_blocks: usize,
    max_used_bytes: usize,
    max_blocks: usize,
    alloc_count: usize,
    free_count: usize,
};

/// Statically allocated memory pool for Mbed TLS.
///
/// Declare one global or module-scoped instance (for example in the board port)
/// and call `init()` before `psa.init()` or any TLS/X.509 operation.
pub fn StaticMemoryPool(comptime size_bytes: usize) type {
    comptime {
        if (size_bytes < 1024) {
            @compileError("StaticMemoryPool size_bytes must be at least 1024 bytes");
        }
        if (size_bytes % 8 != 0) {
            @compileError("StaticMemoryPool size_bytes must be a multiple of 8");
        }
    }

    return struct {
        /// Pool backing storage, 8-byte aligned for Cortex-M4 / 64-bit types.
        storage: [size_bytes]u8 align(8) = undefined,
        initialized: bool = false,

        pub const capacity: usize = size_bytes;

        pub fn default() @This() {
            return .{
                .storage = undefined,
                .initialized = false,
            };
        }

        /// Register this static pool as the global Mbed TLS `calloc`/`free` allocator.
        ///
        /// If `MBEDTLS_THREADING_C` + `MBEDTLS_THREADING_ALT` is enabled,
        /// `platform.setThreadingAlt()` MUST be called before `init()`.
        pub fn init(self: *@This()) void {
            if (!core.has_memory_buffer_alloc) {
                @compileError("MBEDTLS_MEMORY_BUFFER_ALLOC_C must be enabled to use StaticMemoryPool");
            }
            @memset(&self.storage, 0);
            c.mbedtls_memory_buffer_alloc_init(&self.storage, self.storage.len);
            self.initialized = true;
        }

        /// Tear down the memory pool, release its internal mutex, and wipe state.
        pub fn deinit(self: *@This()) void {
            if (!self.initialized) return;
            c.mbedtls_memory_buffer_alloc_free();
            core.zeroize(&self.storage);
            self.initialized = false;
        }

        /// Configure automatic header verification on alloc and/or free.
        pub fn setVerify(_: *const @This(), mode: VerifyMode) void {
            c.mbedtls_memory_buffer_set_verify(@intFromEnum(mode));
        }

        /// Run a full integrity walk over all pool headers. Returns `true` if healthy.
        pub fn verify(self: *const @This()) bool {
            if (!self.initialized) return false;
            return c.mbedtls_memory_buffer_alloc_verify() == 0;
        }

        /// Reset peak usage watermarks (only active when `MBEDTLS_MEMORY_DEBUG` is enabled).
        pub fn resetPeak(_: *const @This()) void {
            if (comptime core.has_memory_debug) {
                c.mbedtls_memory_buffer_alloc_max_reset();
            }
        }

        /// Query current and peak memory pool utilization.
        pub fn stats(self: *const @This()) Stats {
            var s = Stats{
                .capacity_bytes = self.storage.len,
                .cur_used_bytes = 0,
                .cur_blocks = 0,
                .max_used_bytes = 0,
                .max_blocks = 0,
                .alloc_count = 0,
                .free_count = 0,
            };
            if (comptime core.has_memory_debug) {
                if (self.initialized) {
                    c.mbedtls_memory_buffer_alloc_cur_get(&s.cur_used_bytes, &s.cur_blocks);
                    c.mbedtls_memory_buffer_alloc_max_get(&s.max_used_bytes, &s.max_blocks);
                    c.mbedtls_memory_buffer_alloc_count_get(&s.alloc_count, &s.free_count);
                }
            }
            return s;
        }
    };
}
