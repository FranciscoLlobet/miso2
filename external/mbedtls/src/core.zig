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

//! Core Mbed TLS 4.x / TF-PSA-Crypto error mapping, version info, and constants.

const std = @import("std");

pub const c = @import("c.zig").c;

/// Unified Zig error set mapped from Mbed TLS negative return codes and PSA status codes.
pub const mbedtlsError = error{
    want_read,
    want_write,
    peer_close_notify,
    bad_input_data,
    buffer_too_small,
    alloc_failed,
    feature_unavailable,
    invalid_signature,
    invalid_mac,
    cert_verify_failed,
    handshake_failed,
    fatal_alert_message,
    unexpected_message,
    timeout,
    insufficient_entropy,
    not_supported,
    not_permitted,
    invalid_handle,
    bad_state,
    corrupt_data,
    threading_usage_error,
    unknown_error,
};
pub const Error = mbedtlsError;

/// Mbed TLS version string (e.g. `"4.3.0"`).
pub const version_string: []const u8 = c.MBEDTLS_VERSION_STRING;

/// Mbed TLS numeric version (`0xMMNNPP00`).
pub const version_number: u32 = c.MBEDTLS_VERSION_NUMBER;

/// TF-PSA-Crypto version string (e.g. `"1.3.0"`).
pub const crypto_version_string: []const u8 = c.TF_PSA_CRYPTO_VERSION_STRING;

/// Configured incoming TLS record payload buffer capacity.
pub const ssl_in_content_len: usize = c.MBEDTLS_SSL_IN_CONTENT_LEN;

/// Configured outgoing TLS record payload buffer capacity.
pub const ssl_out_content_len: usize = c.MBEDTLS_SSL_OUT_CONTENT_LEN;

/// Whether `MBEDTLS_MEMORY_BUFFER_ALLOC_C` is compiled in.
pub const has_memory_buffer_alloc: bool = @hasDecl(c, "MBEDTLS_MEMORY_BUFFER_ALLOC_C");

/// Whether `MBEDTLS_MEMORY_DEBUG` watermark telemetry is compiled in.
pub const has_memory_debug: bool = @hasDecl(c, "MBEDTLS_MEMORY_DEBUG");

/// Whether `MBEDTLS_THREADING_C` and `MBEDTLS_THREADING_ALT` are compiled in.
pub const has_threading_alt: bool = @hasDecl(c, "MBEDTLS_THREADING_C") and @hasDecl(c, "MBEDTLS_THREADING_ALT");

/// Whether `MBEDTLS_PLATFORM_TIME_ALT` is compiled in.
pub const has_platform_time_alt: bool = @hasDecl(c, "MBEDTLS_PLATFORM_TIME_ALT");

/// Map an Mbed TLS `int` return code (`0` = success, negative = error) into a Zig error union.
pub fn mapErr(rc: c_int) mbedtlsError!void {
    if (rc == 0) return;
    if (rc == c.MBEDTLS_ERR_SSL_WANT_READ) return mbedtlsError.want_read;
    if (rc == c.MBEDTLS_ERR_SSL_WANT_WRITE) return mbedtlsError.want_write;
    if (rc == c.MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) return mbedtlsError.peer_close_notify;
    if (rc == c.MBEDTLS_ERR_SSL_BAD_INPUT_DATA or
        rc == c.MBEDTLS_ERR_X509_BAD_INPUT_DATA or
        rc == c.MBEDTLS_ERR_PK_BAD_INPUT_DATA)
    {
        return mbedtlsError.bad_input_data;
    }
    if (rc == c.MBEDTLS_ERR_SSL_BUFFER_TOO_SMALL or
        rc == c.MBEDTLS_ERR_X509_BUFFER_TOO_SMALL or
        rc == c.MBEDTLS_ERR_PK_BUFFER_TOO_SMALL)
    {
        return mbedtlsError.buffer_too_small;
    }
    if (rc == c.MBEDTLS_ERR_SSL_ALLOC_FAILED or
        rc == c.MBEDTLS_ERR_X509_ALLOC_FAILED or
        rc == c.MBEDTLS_ERR_PK_ALLOC_FAILED)
    {
        return mbedtlsError.alloc_failed;
    }
    if (rc == c.MBEDTLS_ERR_SSL_FEATURE_UNAVAILABLE or
        rc == c.MBEDTLS_ERR_X509_FEATURE_UNAVAILABLE or
        rc == c.MBEDTLS_ERR_PK_FEATURE_UNAVAILABLE)
    {
        return mbedtlsError.feature_unavailable;
    }
    if (rc == c.MBEDTLS_ERR_SSL_INVALID_MAC) return mbedtlsError.invalid_mac;
    if (rc == c.MBEDTLS_ERR_X509_CERT_VERIFY_FAILED) return mbedtlsError.cert_verify_failed;
    if (rc == c.MBEDTLS_ERR_SSL_HANDSHAKE_FAILURE) return mbedtlsError.handshake_failed;
    if (rc == c.MBEDTLS_ERR_SSL_FATAL_ALERT_MESSAGE) return mbedtlsError.fatal_alert_message;
    if (rc == c.MBEDTLS_ERR_SSL_UNEXPECTED_MESSAGE) return mbedtlsError.unexpected_message;
    if (rc == c.MBEDTLS_ERR_SSL_TIMEOUT) return mbedtlsError.timeout;
    if (rc == c.MBEDTLS_ERR_THREADING_USAGE_ERROR) return mbedtlsError.threading_usage_error;
    return mbedtlsError.unknown_error;
}

/// Map a PSA Cryptography `psa_status_t` into a Zig error union.
pub fn mapPsaErr(status: c.psa_status_t) mbedtlsError!void {
    if (status == c.PSA_SUCCESS) return;
    return switch (status) {
        c.PSA_ERROR_NOT_SUPPORTED => mbedtlsError.not_supported,
        c.PSA_ERROR_NOT_PERMITTED => mbedtlsError.not_permitted,
        c.PSA_ERROR_BUFFER_TOO_SMALL => mbedtlsError.buffer_too_small,
        c.PSA_ERROR_INSUFFICIENT_MEMORY => mbedtlsError.alloc_failed,
        c.PSA_ERROR_INVALID_ARGUMENT => mbedtlsError.bad_input_data,
        c.PSA_ERROR_INVALID_HANDLE => mbedtlsError.invalid_handle,
        c.PSA_ERROR_BAD_STATE => mbedtlsError.bad_state,
        c.PSA_ERROR_INVALID_SIGNATURE => mbedtlsError.invalid_signature,
        c.PSA_ERROR_CORRUPTION_DETECTED,
        c.PSA_ERROR_DATA_CORRUPT,
        c.PSA_ERROR_DATA_INVALID,
        => mbedtlsError.corrupt_data,
        c.PSA_ERROR_INSUFFICIENT_ENTROPY => mbedtlsError.insufficient_entropy,
        else => mbedtlsError.unknown_error,
    };
}

/// Format an Mbed TLS error code into `buf` using `mbedtls_strerror`.
pub fn formatError(rc: c_int, buf: []u8) []const u8 {
    if (buf.len == 0) return "";
    c.mbedtls_strerror(rc, buf.ptr, buf.len);
    return std.mem.sliceTo(buf, 0);
}

/// Securely zero a byte buffer using `mbedtls_platform_zeroize`.
pub inline fn zeroize(buf: []u8) void {
    if (buf.len == 0) return;
    c.mbedtls_platform_zeroize(buf.ptr, buf.len);
}
