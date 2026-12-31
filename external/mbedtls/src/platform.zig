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

//! Platform abstraction hooks for Mbed TLS 4.x / TF-PSA-Crypto:
//! custom allocators, wall-clock time, and RTOS threading callbacks.

const core = @import("core.zig");
const c = core.c;

/// C-ABI `calloc` callback accepted by `mbedtls_platform_set_calloc_free`.
pub const CallocFn = *const fn (usize, usize) callconv(.c) ?*anyopaque;

/// C-ABI `free` callback accepted by `mbedtls_platform_set_calloc_free`.
pub const FreeFn = *const fn (?*anyopaque) callconv(.c) void;

/// Register custom `calloc`/`free` functions (for custom slabs, RTX pools, or
/// diagnostics instead of `StaticMemoryPool`).
pub fn setCallocFree(calloc_fn: CallocFn, free_fn: FreeFn) core.mbedtlsError!void {
    try core.mapErr(c.mbedtls_platform_set_calloc_free(calloc_fn, free_fn));
}

/// C-ABI wall-clock time callback (`mbedtls_time_t (*)(mbedtls_time_t *)`).
pub const TimeFn = *const fn (?*c.mbedtls_time_t) callconv(.c) c.mbedtls_time_t;

/// Register a custom wall-clock UTC time provider (used for X.509 validity checks).
/// Only available when `MBEDTLS_PLATFORM_TIME_ALT` is enabled.
pub fn setTimeFn(time_fn: TimeFn) core.mbedtlsError!void {
    if (comptime !core.has_platform_time_alt) {
        @compileError("MBEDTLS_PLATFORM_TIME_ALT is not enabled in this build");
    }
    try core.mapErr(c.mbedtls_platform_set_time(time_fn));
}

/// Threading callback table for `MBEDTLS_THREADING_ALT` (Mbed TLS 4.x mutex + condvar API).
pub const ThreadingAlt = if (core.has_threading_alt) struct {
    mutex_init: *const fn ([*c]c.mbedtls_platform_mutex_t) callconv(.c) c_int,
    mutex_destroy: *const fn ([*c]c.mbedtls_platform_mutex_t) callconv(.c) void,
    mutex_lock: *const fn ([*c]c.mbedtls_platform_mutex_t) callconv(.c) c_int,
    mutex_unlock: *const fn ([*c]c.mbedtls_platform_mutex_t) callconv(.c) c_int,
    cond_init: *const fn ([*c]c.mbedtls_platform_condition_variable_t) callconv(.c) c_int,
    cond_destroy: *const fn ([*c]c.mbedtls_platform_condition_variable_t) callconv(.c) void,
    cond_signal: *const fn ([*c]c.mbedtls_platform_condition_variable_t) callconv(.c) c_int,
    cond_broadcast: *const fn ([*c]c.mbedtls_platform_condition_variable_t) callconv(.c) c_int,
    cond_wait: *const fn ([*c]c.mbedtls_platform_condition_variable_t, [*c]c.mbedtls_platform_mutex_t) callconv(.c) c_int,
} else struct {};

/// Register the alternate RTOS threading implementation and initialize Mbed TLS global mutexes.
/// Must be called once before `StaticMemoryPool.init()` and `psa.init()`.
pub fn setThreadingAlt(alt: ThreadingAlt) void {
    if (comptime !core.has_threading_alt) {
        @compileError("MBEDTLS_THREADING_ALT is not enabled in this build");
    }
    c.mbedtls_threading_set_alt(
        alt.mutex_init,
        alt.mutex_destroy,
        alt.mutex_lock,
        alt.mutex_unlock,
        alt.cond_init,
        alt.cond_destroy,
        alt.cond_signal,
        alt.cond_broadcast,
        alt.cond_wait,
    );
}

/// Release global Mbed TLS threading mutexes.
pub fn freeThreadingAlt() void {
    if (comptime !core.has_threading_alt) {
        @compileError("MBEDTLS_THREADING_ALT is not enabled in this build");
    }
    c.mbedtls_threading_free_alt();
}

/// Signature of a pluggable hardware entropy callback for freestanding targets.
/// Must fill `output` and return the number of full-entropy bytes written.
pub const HardwareEntropyFn = *const fn (output: []u8) bool;
