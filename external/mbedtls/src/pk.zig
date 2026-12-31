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

//! First-level Zig facade over Mbed TLS 4.x Public Key abstraction (`mbedtls_pk_context`).
//!
//! Used for mutual-TLS client keys (`TlsConfig.setOwnCert`) and firmware/config
//! signature verification (`verifySha256`).

const std = @import("std");
const core = @import("core.zig");
const c = core.c;

pub const Error = core.mbedtlsError;

/// Managed public/private key context (`mbedtls_pk_context`).
pub const PkContext = struct {
    raw: c.mbedtls_pk_context = std.mem.zeroes(c.mbedtls_pk_context),

    pub fn init() PkContext {
        var ctx = PkContext{};
        c.mbedtls_pk_init(&ctx.raw);
        return ctx;
    }

    pub fn deinit(self: *PkContext) void {
        c.mbedtls_pk_free(&self.raw);
    }

    /// Parse a public key in DER or NUL-terminated PEM format.
    pub fn parsePublicKey(self: *PkContext, key: []const u8) Error!void {
        if (key.len == 0) return Error.bad_input_data;
        try core.mapErr(c.mbedtls_pk_parse_public_key(&self.raw, key.ptr, key.len));
    }

    /// Parse a NUL-terminated PEM public key (includes the trailing NUL in length).
    pub fn parsePublicKeyPem(self: *PkContext, pem: [:0]const u8) Error!void {
        try self.parsePublicKey(pem.ptr[0 .. pem.len + 1]);
    }

    /// Parse a private key in DER or NUL-terminated PEM format with optional password.
    pub fn parseKey(self: *PkContext, key: []const u8, password: ?[]const u8) Error!void {
        if (key.len == 0) return Error.bad_input_data;
        const pwd_ptr: [*c]const u8 = if (password) |p| p.ptr else null;
        const pwd_len: usize = if (password) |p| p.len else 0;
        try core.mapErr(c.mbedtls_pk_parse_key(&self.raw, key.ptr, key.len, pwd_ptr, pwd_len));
    }

    /// Parse a NUL-terminated PEM private key with optional password.
    pub fn parseKeyPem(self: *PkContext, pem: [:0]const u8, password: ?[]const u8) Error!void {
        try self.parseKey(pem.ptr[0 .. pem.len + 1], password);
    }

    /// Verify a signature over a 32-byte SHA-256 digest using this public key.
    pub fn verifySha256(self: *PkContext, hash: *const [32]u8, sig: []const u8) Error!void {
        if (sig.len == 0) return Error.bad_input_data;
        const rc = c.mbedtls_pk_verify(
            &self.raw,
            c.MBEDTLS_MD_SHA256,
            hash,
            hash.len,
            sig.ptr,
            sig.len,
        );
        if (rc != 0) return Error.invalid_signature;
    }

    /// Return key size in bits (0 if uninitialized).
    pub fn bitLen(self: *const PkContext) usize {
        return c.mbedtls_pk_get_bitlen(&self.raw);
    }
};
