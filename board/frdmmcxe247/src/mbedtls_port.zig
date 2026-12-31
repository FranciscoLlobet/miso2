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

//! MCXE247 Platform Port for Mbed TLS 4.x / TF-PSA-Crypto.
//!
//! Provides all freestanding environment requirements so Mbed TLS runs cleanly on
//! Cortex-M4F + CMSIS-RTX5 + picolibc without calling libc `malloc()`:
//!
//! 1. **Static Memory Pool (`StaticMemoryPool`)**: 32 KiB 8-byte aligned `.bss`
//!    buffer backing `mbedtls_calloc` / `mbedtls_free` via `MBEDTLS_MEMORY_BUFFER_ALLOC_C`.
//! 2. **Zero-heap RTX5 Threading (`MBEDTLS_THREADING_ALT`)**: Inline `osRtxMutex_t`
//!    and `osRtxSemaphore_t` control blocks (defined in `mbedtls_config/threading_alt.h`),
//!    with pre-scheduler boot safety (`osKernelGetState() != osKernelRunning`).
//! 3. **Time Abstraction (`MBEDTLS_PLATFORM_TIME_ALT` + `MBEDTLS_PLATFORM_MS_TIME_ALT`)**:
//!    - Wall-clock UTC seconds from `board.system_rtc` (NTP-synced for X.509 validity).
//!    - Monotonic 64-bit milliseconds widened from RTX5's 1 kHz `osKernelGetTickCount()`.
//! 4. **Entropy Driver (`MBEDTLS_PSA_DRIVER_GET_ENTROPY`)**:
//!    - Exports `mbedtls_platform_get_entropy()` with an optional pluggable hardware
//!      callback (`setHardwareEntropyFn`) for future MCXE247 CSEc (`CSEC_CMD_RND`)
//!      once FlexNVM EEPROM partitioning (`DEPART = 0x04`) is provisioned.
//!    - Ships a bring-up fallback mixing 128-bit `SIM->UID*`, `DWT->CYCCNT`,
//!      `SysTick->VAL`, `RTC->TPR`/`TSR`, and RTX5 ticks conditioned through SHA-256.

const std = @import("std");
const mbedtls = @import("mbedtls");
const board = @import("board.zig");

const c_board = board.c;
const c_tls = mbedtls.c;

/// `MBEDTLS_ERR_ENTROPY_SOURCE_FAILED` (`-0x003C`, from `mbedtls/private/entropy.h`).
const err_entropy_source_failed: c_int = -0x003C;

/// Static memory pool size for Mbed TLS / TF-PSA-Crypto (32 KiB in `.bss`).
/// Sized for TLS 1.2/1.3 client handshakes with `IN=4096 / OUT=2048` + `p256-m`
/// while staying well inside MCXE247's 252 KiB SRAM budget.
pub const pool_size_bytes: usize = 32 * 1024;

/// Global static memory pool backing `mbedtls_calloc` and `mbedtls_free`.
pub var memory_pool = mbedtls.StaticMemoryPool(pool_size_bytes).default();

var port_initialized: bool = false;
var hw_entropy_cb: ?mbedtls.HardwareEntropyFn = null;

// Monotonic 64-bit millisecond widening state for 32-bit 1 kHz RTX5 ticks.
var ms_time_last_tick: u32 = 0;
var ms_time_high: u32 = 0;

// Bring-up entropy sponge state (32-byte chaining state + invocation counter).
var entropy_state: [32]u8 = std.mem.zeroes([32]u8);
var entropy_counter: u64 = 0;

// Cortex-M4 Debug/DWT and SysTick register addresses for cycle/tick jitter sampling.
const coredebug_demcr: *volatile u32 = @ptrFromInt(0xE000_EDFC);
const dwt_ctrl: *volatile u32 = @ptrFromInt(0xE000_1000);
const dwt_cyccnt: *volatile u32 = @ptrFromInt(0xE000_1004);
const systick_val: *volatile u32 = @ptrFromInt(0xE000_E018);

const demcr_trcena_mask: u32 = 1 << 24;
const dwt_ctrl_cyccntena_mask: u32 = 1 << 0;

fn enableDwtCycleCounter() void {
    coredebug_demcr.* |= demcr_trcena_mask;
    dwt_ctrl.* |= dwt_ctrl_cyccntena_mask;
}

// ============================================================================
// 1. CMSIS-RTX5 Threading Alt callbacks (MBEDTLS_THREADING_ALT)
// ============================================================================

fn kernelRunning() bool {
    return c_tls.osKernelGetState() == c_tls.osKernelRunning;
}

fn rtxMutexInit(mutex_ptr: [*c]c_tls.mbedtls_platform_mutex_t) callconv(.c) c_int {
    const mutex: *c_tls.mbedtls_platform_mutex_t = if (mutex_ptr != null) mutex_ptr else return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    mutex.cb = std.mem.zeroes(c_tls.osRtxMutex_t);
    const attr: c_tls.osMutexAttr_t = .{
        .name = "mbedtls_mtx",
        .attr_bits = c_tls.osMutexPrioInherit,
        .cb_mem = &mutex.cb,
        .cb_size = @sizeOf(c_tls.osRtxMutex_t),
    };
    mutex.id = c_tls.osMutexNew(&attr);
    return if (mutex.id != null) 0 else c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
}

fn rtxMutexDestroy(mutex_ptr: [*c]c_tls.mbedtls_platform_mutex_t) callconv(.c) void {
    const mutex: *c_tls.mbedtls_platform_mutex_t = if (mutex_ptr != null) mutex_ptr else return;
    if (mutex.id != null) {
        _ = c_tls.osMutexDelete(mutex.id);
        mutex.id = null;
    }
}

fn rtxMutexLock(mutex_ptr: [*c]c_tls.mbedtls_platform_mutex_t) callconv(.c) c_int {
    const mutex: *c_tls.mbedtls_platform_mutex_t = if (mutex_ptr != null) mutex_ptr else return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    if (mutex.id == null) return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    // Allow single-threaded boot initialization before osKernelStart().
    if (!kernelRunning()) return 0;
    const status = c_tls.osMutexAcquire(mutex.id, c_tls.osWaitForever);
    return if (status == c_tls.osOK) 0 else c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
}

fn rtxMutexUnlock(mutex_ptr: [*c]c_tls.mbedtls_platform_mutex_t) callconv(.c) c_int {
    const mutex: *c_tls.mbedtls_platform_mutex_t = if (mutex_ptr != null) mutex_ptr else return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    if (mutex.id == null) return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    if (!kernelRunning()) return 0;
    const status = c_tls.osMutexRelease(mutex.id);
    return if (status == c_tls.osOK) 0 else c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
}

fn rtxCondInit(cond_ptr: [*c]c_tls.mbedtls_platform_condition_variable_t) callconv(.c) c_int {
    const cond: *c_tls.mbedtls_platform_condition_variable_t = if (cond_ptr != null) cond_ptr else return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    cond.sem_cb = std.mem.zeroes(c_tls.osRtxSemaphore_t);
    cond.waiters = 0;
    const attr: c_tls.osSemaphoreAttr_t = .{
        .name = "mbedtls_cv",
        .attr_bits = 0,
        .cb_mem = &cond.sem_cb,
        .cb_size = @sizeOf(c_tls.osRtxSemaphore_t),
    };
    cond.sem = c_tls.osSemaphoreNew(0x7FFF, 0, &attr);
    return if (cond.sem != null) 0 else c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
}

fn rtxCondDestroy(cond_ptr: [*c]c_tls.mbedtls_platform_condition_variable_t) callconv(.c) void {
    const cond: *c_tls.mbedtls_platform_condition_variable_t = if (cond_ptr != null) cond_ptr else return;
    if (cond.sem != null) {
        _ = c_tls.osSemaphoreDelete(cond.sem);
        cond.sem = null;
    }
    cond.waiters = 0;
}

fn rtxCondSignal(cond_ptr: [*c]c_tls.mbedtls_platform_condition_variable_t) callconv(.c) c_int {
    const cond: *c_tls.mbedtls_platform_condition_variable_t = if (cond_ptr != null) cond_ptr else return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    if (cond.sem == null) return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    if (@atomicLoad(u32, @as(*u32, @ptrCast(@volatileCast(&cond.waiters))), .seq_cst) > 0) {
        _ = c_tls.osSemaphoreRelease(cond.sem);
    }
    return 0;
}

fn rtxCondBroadcast(cond_ptr: [*c]c_tls.mbedtls_platform_condition_variable_t) callconv(.c) c_int {
    const cond: *c_tls.mbedtls_platform_condition_variable_t = if (cond_ptr != null) cond_ptr else return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    if (cond.sem == null) return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    const count = @atomicLoad(u32, @as(*u32, @ptrCast(@volatileCast(&cond.waiters))), .seq_cst);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        _ = c_tls.osSemaphoreRelease(cond.sem);
    }
    return 0;
}

fn rtxCondWait(
    cond_ptr: [*c]c_tls.mbedtls_platform_condition_variable_t,
    mutex_ptr: [*c]c_tls.mbedtls_platform_mutex_t,
) callconv(.c) c_int {
    const cond: *c_tls.mbedtls_platform_condition_variable_t = if (cond_ptr != null) cond_ptr else return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    const mutex: *c_tls.mbedtls_platform_mutex_t = if (mutex_ptr != null) mutex_ptr else return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    if (cond.sem == null or mutex.id == null) return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    if (!kernelRunning()) return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;

    const waiters_ptr: *u32 = @ptrCast(@volatileCast(&cond.waiters));
    _ = @atomicRmw(u32, waiters_ptr, .Add, 1, .seq_cst);
    if (rtxMutexUnlock(mutex) != 0) {
        _ = @atomicRmw(u32, waiters_ptr, .Sub, 1, .seq_cst);
        return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    }

    const sem_status = c_tls.osSemaphoreAcquire(cond.sem, c_tls.osWaitForever);
    _ = @atomicRmw(u32, waiters_ptr, .Sub, 1, .seq_cst);

    if (rtxMutexLock(mutex) != 0) {
        return c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
    }
    return if (sem_status == c_tls.osOK) 0 else c_tls.MBEDTLS_ERR_THREADING_USAGE_ERROR;
}

// ============================================================================
// 2. Time Providers (RTC wall-clock UTC + RTX5 monotonic ms tick)
// ============================================================================

fn rtcPlatformTime(timer: ?*c_tls.mbedtls_time_t) callconv(.c) c_tls.mbedtls_time_t {
    const now: c_tls.mbedtls_time_t = @intCast(board.system_rtc.get_timestamp());
    if (timer) |out| {
        out.* = now;
    }
    return now;
}

/// Exported `MBEDTLS_PLATFORM_MS_TIME_ALT` hook backed by RTX5's 1 kHz tick counter.
export fn mbedtls_ms_time() callconv(.c) c_tls.mbedtls_ms_time_t {
    const primask = asm volatile ("mrs %[out], primask"
        : [out] "=r" (-> u32),
    );
    asm volatile ("cpsid i" ::: .{ .memory = true });
    defer if ((primask & 1) == 0) {
        asm volatile ("cpsie i" ::: .{ .memory = true });
    };

    const tick: u32 = c_tls.osKernelGetTickCount();
    if (tick < ms_time_last_tick) {
        ms_time_high +%= 1;
    }
    ms_time_last_tick = tick;

    const total_ms: u64 = (@as(u64, ms_time_high) << 32) | @as(u64, tick);
    return @intCast(total_ms & 0x7FFF_FFFF_FFFF_FFFF);
}

// ============================================================================
// 3. Hardware Entropy Driver (MBEDTLS_PSA_DRIVER_GET_ENTROPY)
// ============================================================================

/// Register an optional hardware TRNG / CSEc entropy callback.
/// When set, `mbedtls_platform_get_entropy()` delegates directly to `cb`.
pub fn setHardwareEntropyFn(cb: ?mbedtls.HardwareEntropyFn) void {
    hw_entropy_cb = cb;
}

// Direct builtin SHA-256 entry point (compiled at -O2 in libmbedtls.a).
// Used by the bring-up entropy conditioner instead of Zig std.crypto Sha256
// because mbedtls_platform_get_entropy() runs during psa_crypto_init() before
// the PSA Crypto subsystem is active, and reusing the C SHA-256 avoids linking
// a duplicate ~16 KiB Zig SHA-256 implementation in Debug builds.
extern fn mbedtls_sha256(input: [*]const u8, ilen: usize, output: *[32]u8, is224: c_int) callconv(.c) c_int;

/// Software-whitened hardware-jitter collector used until MCXE247 FlexNVM CSEc
/// partitioning (`DEPART = 0x04`) is provisioned for hardware `CSEC_CMD_RND`.
fn collectBringupEntropy(out: []u8) void {
    const sim = c_board.SIM;
    const rtc = c_board.RTC_PERIPHERAL;

    var written: usize = 0;
    while (written < out.len) {
        // Mix 128-bit chip-unique SIM UID, DWT cycle counter, SysTick current value,
        // 32.768 kHz RTC prescaler/seconds, RTX5 tick count, and monotonic counter.
        entropy_counter +%= 1;
        const words = [_]u32{
            sim.*.UIDH,
            sim.*.UIDMH,
            sim.*.UIDML,
            sim.*.UIDL,
            dwt_cyccnt.*,
            systick_val.*,
            rtc.*.TPR,
            rtc.*.TSR,
            c_tls.osKernelGetTickCount(),
            @truncate(entropy_counter),
            @truncate(entropy_counter >> 32),
        };
        const word_bytes = std.mem.asBytes(&words);

        var seed_in: [32 + word_bytes.len]u8 = undefined;
        @memcpy(seed_in[0..32], &entropy_state);
        @memcpy(seed_in[32..], word_bytes);

        var block: [32]u8 = undefined;
        _ = mbedtls_sha256(&seed_in, seed_in.len, &block, 0);

        // Update chaining state separately from output for backtracking resistance.
        var next_in: [64]u8 = undefined;
        @memcpy(next_in[0..32], &block);
        @memcpy(next_in[32..64], &entropy_state);
        _ = mbedtls_sha256(&next_in, next_in.len, &entropy_state, 0);

        const chunk = @min(out.len - written, block.len);
        @memcpy(out[written .. written + chunk], block[0..chunk]);
        mbedtls.zeroize(&seed_in);
        mbedtls.zeroize(&next_in);
        mbedtls.zeroize(&block);
        written += chunk;
    }
}

/// Exported `MBEDTLS_PSA_DRIVER_GET_ENTROPY` callback invoked by TF-PSA-Crypto.
export fn mbedtls_platform_get_entropy(
    flags: u32,
    estimate_bits: ?*usize,
    output: [*c]u8,
    output_size: usize,
) callconv(.c) c_int {
    if (flags != 0) return err_entropy_source_failed;
    const est = estimate_bits orelse return err_entropy_source_failed;
    if (output_size == 0) {
        est.* = 0;
        return 0;
    }
    if (output == null) return err_entropy_source_failed;

    const slice = output[0..output_size];
    if (hw_entropy_cb) |cb| {
        if (!cb(slice)) {
            est.* = 0;
            return err_entropy_source_failed;
        }
    } else {
        collectBringupEntropy(slice);
    }

    est.* = output_size * 8;
    return 0;
}

// ============================================================================
// 4. Lifecycle & Diagnostics
// ============================================================================

/// Initialize Mbed TLS platform services for FRDM-MCXE247:
/// RTX5 threading, 32 KiB static memory pool, RTC time hook, DWT counter, and PSA Crypto.
///
/// Must be called after `kernel.initialize()` and `system_rtc.start()`.
pub fn initialize() mbedtls.Error!void {
    if (port_initialized) return;

    enableDwtCycleCounter();

    if (comptime mbedtls.has_threading_alt) {
        mbedtls.platform.setThreadingAlt(.{
            .mutex_init = rtxMutexInit,
            .mutex_destroy = rtxMutexDestroy,
            .mutex_lock = rtxMutexLock,
            .mutex_unlock = rtxMutexUnlock,
            .cond_init = rtxCondInit,
            .cond_destroy = rtxCondDestroy,
            .cond_signal = rtxCondSignal,
            .cond_broadcast = rtxCondBroadcast,
            .cond_wait = rtxCondWait,
        });
    }

    memory_pool.init();

    if (comptime mbedtls.has_platform_time_alt) {
        try mbedtls.platform.setTimeFn(rtcPlatformTime);
    }

    try mbedtls.psa.init();
    port_initialized = true;
}

/// Tear down PSA Crypto, wipe the static memory pool, and release RTX5 mutexes.
pub fn deinit() void {
    if (!port_initialized) return;
    mbedtls.psa.deinit();
    memory_pool.deinit();
    if (comptime mbedtls.has_threading_alt) {
        mbedtls.platform.freeThreadingAlt();
    }
    port_initialized = false;
}

/// Query static memory pool utilization statistics.
pub fn poolStats() mbedtls.MemoryPoolStats {
    return memory_pool.stats();
}

/// Verify integrity of all block headers in the Mbed TLS static memory pool.
pub fn verifyPool() bool {
    return memory_pool.verify();
}

/// Force-reference exported C hooks so the linker resolves `libmbedtls.a`.
pub fn link() void {
    comptime {
        _ = &mbedtls_ms_time;
        _ = &mbedtls_platform_get_entropy;
    }
}
