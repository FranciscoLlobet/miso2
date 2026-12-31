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

//! First-level Zig facade over Mbed TLS X.509 certificate chains (`mbedtls_x509_crt`).

const std = @import("std");
const core = @import("core.zig");
const c = core.c;

pub const Error = core.mbedtlsError;

/// Managed X.509 certificate chain (`mbedtls_x509_crt`).
pub const CertificateChain = struct {
    raw: c.mbedtls_x509_crt = std.mem.zeroes(c.mbedtls_x509_crt),

    /// Initialize an empty X.509 certificate chain.
    pub fn init() CertificateChain {
        var chain = CertificateChain{};
        c.mbedtls_x509_crt_init(&chain.raw);
        return chain;
    }

    /// Release all memory allocated for certificates in this chain.
    pub fn deinit(self: *CertificateChain) void {
        c.mbedtls_x509_crt_free(&self.raw);
    }

    /// Parse one or more DER or NUL-terminated PEM certificates and append to the chain.
    ///
    /// Note: For PEM input, `buf` MUST include the trailing NUL byte (`0x00`),
    /// which Mbed TLS requires for PEM detection (use `parsePem` for Zig `:0` literals).
    pub fn parse(self: *CertificateChain, buf: []const u8) Error!void {
        if (buf.len == 0) return Error.bad_input_data;
        const rc = c.mbedtls_x509_crt_parse(&self.raw, buf.ptr, buf.len);
        if (rc < 0) return core.mapErr(rc);
        if (rc > 0) return Error.corrupt_data;
    }

    /// Parse a single DER-encoded certificate without copying the raw DER payload.
    /// The caller must keep `der` alive for the lifetime of the chain (saves pool RAM).
    pub fn parseDerNoCopy(self: *CertificateChain, der: []const u8) Error!void {
        if (der.len == 0) return Error.bad_input_data;
        try core.mapErr(c.mbedtls_x509_crt_parse_der_nocopy(&self.raw, der.ptr, der.len));
    }

    /// Parse a single DER-encoded certificate (copies into the Mbed TLS memory pool).
    pub fn parseDer(self: *CertificateChain, der: []const u8) Error!void {
        if (der.len == 0) return Error.bad_input_data;
        try core.mapErr(c.mbedtls_x509_crt_parse_der(&self.raw, der.ptr, der.len));
    }

    /// Parse one or more NUL-terminated PEM certificates (includes the trailing NUL in length).
    pub fn parsePem(self: *CertificateChain, pem: [:0]const u8) Error!void {
        try self.parse(pem.ptr[0 .. pem.len + 1]);
    }
};

/// Managed X.509 Certificate Revocation List (`mbedtls_x509_crl`).
pub const Crl = if (@hasDecl(c, "MBEDTLS_X509_CRL_PARSE_C")) struct {
    raw: c.mbedtls_x509_crl = std.mem.zeroes(c.mbedtls_x509_crl),

    pub fn init() @This() {
        var crl = @This(){};
        c.mbedtls_x509_crl_init(&crl.raw);
        return crl;
    }

    pub fn deinit(self: *@This()) void {
        c.mbedtls_x509_crl_free(&self.raw);
    }

    /// Parse one or more DER or NUL-terminated PEM CRLs.
    pub fn parse(self: *@This(), buf: []const u8) Error!void {
        if (buf.len == 0) return Error.bad_input_data;
        const rc = c.mbedtls_x509_crl_parse(&self.raw, buf.ptr, buf.len);
        if (rc < 0) return core.mapErr(rc);
        if (rc > 0) return Error.corrupt_data;
    }

    /// Parse a single DER-encoded CRL.
    pub fn parseDer(self: *@This(), der: []const u8) Error!void {
        if (der.len == 0) return Error.bad_input_data;
        try core.mapErr(c.mbedtls_x509_crl_parse_der(&self.raw, der.ptr, der.len));
    }

    /// Parse one or more NUL-terminated PEM CRLs.
    pub fn parsePem(self: *@This(), pem: [:0]const u8) Error!void {
        try self.parse(pem.ptr[0 .. pem.len + 1]);
    }
} else struct {};
