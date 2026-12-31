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

//! Allocation-free Base64 encode/decode facade over `mbedtls/base64.h`.

const std = @import("std");
const core = @import("core.zig");
const c = core.c;

pub const Error = core.mbedtlsError;

/// Encode `src` as Base64 into `dst` (including trailing NUL terminator inside `dst`).
/// Returns the encoded slice excluding the trailing NUL terminator.
pub fn encode(src: []const u8, dst: []u8) Error![]u8 {
    var out_len: usize = 0;
    var dummy: [1]u8 = .{0};
    const src_ptr: [*c]const u8 = if (src.len == 0) &dummy else src.ptr;
    const dst_ptr: [*c]u8 = if (dst.len == 0) &dummy else dst.ptr;
    const rc = c.mbedtls_base64_encode(dst_ptr, dst.len, &out_len, src_ptr, src.len);
    if (rc == c.MBEDTLS_ERR_BASE64_BUFFER_TOO_SMALL) return Error.buffer_too_small;
    if (rc != 0) return Error.bad_input_data;
    return dst[0..out_len];
}

/// Decode Base64 `src` into `dst` and return the decoded byte slice.
pub fn decode(src: []const u8, dst: []u8) Error![]u8 {
    var out_len: usize = 0;
    var dummy: [1]u8 = .{0};
    const src_ptr: [*c]const u8 = if (src.len == 0) &dummy else src.ptr;
    const dst_ptr: [*c]u8 = if (dst.len == 0) &dummy else dst.ptr;
    const rc = c.mbedtls_base64_decode(dst_ptr, dst.len, &out_len, src_ptr, src.len);
    if (rc == c.MBEDTLS_ERR_BASE64_BUFFER_TOO_SMALL) return Error.buffer_too_small;
    if (rc == c.MBEDTLS_ERR_BASE64_INVALID_CHARACTER) return Error.bad_input_data;
    if (rc != 0) return Error.bad_input_data;
    return dst[0..out_len];
}

/// Decode a NUL-terminated Base64 C string into `dst`.
pub fn decodeZ(src: [:0]const u8, dst: []u8) Error![]u8 {
    return decode(src[0..src.len], dst);
}
