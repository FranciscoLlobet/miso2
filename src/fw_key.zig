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

//! Firmware Verification Public Key Service (NIST P-256 / `secp256r1`).
//!
//! Provides a two-tier trust anchor for verifying firmware images and signed
//! payloads (e.g., signed with OpenSSL `openssl dgst -sha256 -sign`):
//!
//! 1. **Compile-time Bootstrap Key (`bootstrap_spki_der`)**:
//!    A 91-byte ASN.1 SubjectPublicKeyInfo (SPKI) DER public key embedded into
//!    Flash `.rodata` at build time via `-Dfw_signing_pub_key=<path>` (derived
//!    from `keys/fw_private_key.pem` via OpenSSL). Always available on fresh or
//!    factory-reset devices.
//! 2. **Runtime KV Store Key (`settings.Keys.fw_pub_key`)**:
//!    A validated 91-byte P-256 SPKI DER public key that can be provisioned or
//!    rotated later into the FlashDB `"settings"` KVDB (`setKvPublicKeyDer`,
//!    `setKvPublicKeyBase64`, `setKvPublicKeyPem`). When present, it takes
//!    precedence as the active firmware verification key, with optional
//!    fallback to the bootstrap key during key-rotation transitions.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const mbedtls = @import("mbedtls");
const settings = @import("settings.zig");

const c = mbedtls.c;

/// Fixed 26-byte ASN.1 SubjectPublicKeyInfo (SPKI) DER header for NIST P-256.
pub const p256_spki_prefix = [_]u8{
    0x30, 0x59, // SEQUENCE (89 bytes)
    0x30, 0x13, // SEQUENCE (19 bytes) AlgorithmIdentifier
    0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, // OID id-ecPublicKey
    0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, // OID prime256v1 (secp256r1)
    0x03, 0x42, 0x00, // BIT STRING (66 bytes, 0 unused bits)
};

pub const pub_key_raw_len: usize = 65;
pub const spki_der_len: usize = p256_spki_prefix.len + pub_key_raw_len; // 91 bytes
pub const spki_base64_len: usize = ((spki_der_len + 2) / 3) * 4; // 124 chars
pub const spki_base64_buf_len: usize = spki_base64_len + 1; // 125 bytes incl. NUL
pub const raw_sig_len: usize = 64;

/// Compile-time embedded bootstrap public key (91-byte P-256 SPKI DER in Flash `.rodata`),
/// or `null` if built without `-Dfw_signing_pub_key` and without `keys/fw_public_key.*`.
pub const bootstrap_spki_der: ?[spki_der_len]u8 = blk: {
    const raw: []const u8 = build_options.fw_signing_pub_key_der;
    if (raw.len == 0) break :blk null;
    if (raw.len != spki_der_len) {
        @compileError("build_options.fw_signing_pub_key_der must be empty or 91-byte P-256 SPKI DER");
    }
    var out: [spki_der_len]u8 = undefined;
    @memcpy(&out, raw);
    break :blk out;
};

/// Whether a compile-time bootstrap firmware public key is embedded in this image.
pub const has_bootstrap_key: bool = bootstrap_spki_der != null;

/// Origin of a resolved firmware verification public key.
pub const KeySource = enum {
    /// Provisioned at runtime in FlashDB KVDB (`settings.Keys.fw_pub_key`).
    kv_store,
    /// Embedded at compile time in firmware Flash `.rodata`.
    bootstrap,
};

pub const FwKeyError = settings.SettingsError || mbedtls.Error || error{
    key_not_found,
    invalid_public_key,
};

/// Active public key lookup result.
pub const ResolvedKey = struct {
    source: KeySource,
    der: [spki_der_len]u8,

    /// Return the 65-byte uncompressed SEC1 point (`0x04 || X || Y`) inside the SPKI DER.
    pub fn rawPoint(self: *const ResolvedKey) *const [pub_key_raw_len]u8 {
        return self.der[p256_spki_prefix.len..][0..pub_key_raw_len];
    }
};

/// Validate a 91-byte NIST P-256 SPKI DER public key structurally and via Mbed TLS PK parsing.
pub fn validateSpkiDer(der: []const u8) FwKeyError!void {
    if (der.len != spki_der_len) return FwKeyError.invalid_public_key;
    if (!std.mem.eql(u8, der[0..p256_spki_prefix.len], &p256_spki_prefix)) {
        return FwKeyError.invalid_public_key;
    }
    if (der[p256_spki_prefix.len] != 0x04) {
        return FwKeyError.invalid_public_key;
    }

    // Verify Mbed TLS accepts the DER structure and curve point as a 256-bit key.
    var pk_ctx = mbedtls.PkContext.init();
    defer pk_ctx.deinit();
    pk_ctx.parsePublicKey(der) catch return FwKeyError.invalid_public_key;
    if (pk_ctx.bitLen() != 256) return FwKeyError.invalid_public_key;
}

/// Strip ASCII whitespace (`\r`, `\n`, `' '`, `\t`) from Base64 text and decode into a 91-byte SPKI DER.
pub fn decodeBase64Spki(b64_text: []const u8, der_out: *[spki_der_len]u8) FwKeyError![]u8 {
    var clean: [spki_base64_len + 8]u8 = undefined;
    var n: usize = 0;
    for (b64_text) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') continue;
        if (n >= clean.len) return FwKeyError.invalid_public_key;
        clean[n] = ch;
        n += 1;
    }
    if (n != spki_base64_len) return FwKeyError.invalid_public_key;

    var tmp: [spki_der_len + 3]u8 = undefined;
    const decoded = mbedtls.base64Decode(clean[0..n], &tmp) catch return FwKeyError.invalid_public_key;
    if (decoded.len != spki_der_len) return FwKeyError.invalid_public_key;
    @memcpy(der_out, decoded[0..spki_der_len]);
    try validateSpkiDer(der_out);
    return der_out[0..spki_der_len];
}

/// Decode a PEM-encoded `-----BEGIN PUBLIC KEY-----` P-256 public key into a 91-byte SPKI DER.
pub fn decodePemSpki(pem_text: []const u8, der_out: *[spki_der_len]u8) FwKeyError![]u8 {
    const begin_marker = "-----BEGIN PUBLIC KEY-----";
    const end_marker = "-----END PUBLIC KEY-----";
    const start_idx = std.mem.indexOf(u8, pem_text, begin_marker) orelse return FwKeyError.invalid_public_key;
    const body_start = start_idx + begin_marker.len;
    const end_idx = std.mem.indexOfPos(u8, pem_text, body_start, end_marker) orelse return FwKeyError.invalid_public_key;
    return decodeBase64Spki(pem_text[body_start..end_idx], der_out);
}

// ============================================================================
// KV Store Key Management (parameterized over any SettingsStore + bootstrap key)
// ============================================================================

/// Read the optional runtime firmware public key from `kv_store` (returns `null` if absent or invalid).
pub fn getKvPublicKeyDerFrom(kv_store: anytype, der_out: *[spki_der_len]u8) FwKeyError!?[]u8 {
    const maybe = kv_store.getBlob(settings.Keys.fw_pub_key, der_out) catch |err| switch (err) {
        settings.SettingsError.buffer_too_small => return null,
        else => return err,
    };
    const slice = maybe orelse return null;
    validateSpkiDer(slice) catch return null;
    return slice;
}

/// Return `true` if a valid runtime firmware public key is stored in `kv_store`.
pub fn hasKvPublicKeyIn(kv_store: anytype) bool {
    var der: [spki_der_len]u8 = undefined;
    const maybe = getKvPublicKeyDerFrom(kv_store, &der) catch return false;
    return maybe != null;
}

/// Validate and store a 91-byte P-256 SPKI DER firmware verification public key into `kv_store`.
pub fn setKvPublicKeyDerIn(kv_store: anytype, der: []const u8) FwKeyError!void {
    try validateSpkiDer(der);
    try kv_store.setBlob(settings.Keys.fw_pub_key, der);
}

/// Decode, validate, and store a Base64-encoded P-256 SPKI public key into `kv_store`.
pub fn setKvPublicKeyBase64In(kv_store: anytype, b64: []const u8) FwKeyError!void {
    var der: [spki_der_len]u8 = undefined;
    const slice = try decodeBase64Spki(b64, &der);
    try kv_store.setBlob(settings.Keys.fw_pub_key, slice);
}

/// Decode, validate, and store a PEM-encoded P-256 public key into `kv_store`.
pub fn setKvPublicKeyPemIn(kv_store: anytype, pem: []const u8) FwKeyError!void {
    var der: [spki_der_len]u8 = undefined;
    const slice = try decodePemSpki(pem, &der);
    try kv_store.setBlob(settings.Keys.fw_pub_key, slice);
}

/// Remove the runtime KV firmware public key so the device falls back to the embedded bootstrap key.
pub fn clearKvPublicKeyIn(kv_store: anytype) FwKeyError!void {
    kv_store.del(settings.Keys.fw_pub_key) catch |err| switch (err) {
        settings.SettingsError.not_found => return,
        else => return err,
    };
}

/// Resolve the active firmware verification key: prefers `kv_store` over `bootstrap_key`.
pub fn resolveActiveKeyWithBootstrap(
    kv_store: anytype,
    bootstrap_key: ?[spki_der_len]u8,
) FwKeyError!ResolvedKey {
    var der: [spki_der_len]u8 = undefined;
    if (try getKvPublicKeyDerFrom(kv_store, &der)) |_| {
        return .{ .source = .kv_store, .der = der };
    }
    if (bootstrap_key) |boot| {
        try validateSpkiDer(&boot);
        return .{ .source = .bootstrap, .der = boot };
    }
    return FwKeyError.key_not_found;
}

/// Encode a 91-byte SPKI DER public key to Base64 (`out` must be >= `spki_base64_buf_len`).
pub fn encodeSpkiBase64(der: *const [spki_der_len]u8, out: []u8) FwKeyError![]u8 {
    if (out.len < spki_base64_buf_len) return FwKeyError.buffer_too_small;
    return try mbedtls.base64Encode(der, out);
}

/// Verify an ASN.1 DER ECDSA-SHA256 signature (e.g. from `openssl dgst -sha256 -sign`)
/// against a single 91-byte SPKI DER public key.
pub fn verifyDerSigWithKey(
    spki_der: *const [spki_der_len]u8,
    digest: *const [32]u8,
    der_sig: []const u8,
) FwKeyError!void {
    if (der_sig.len == 0) return FwKeyError.bad_input_data;
    var pk_ctx = mbedtls.PkContext.init();
    defer pk_ctx.deinit();
    try pk_ctx.parsePublicKey(spki_der);
    try pk_ctx.verifySha256(digest, der_sig);
}

/// Verify a 64-byte raw IEEE P1363 ECDSA-SHA256 signature (`r || s`) against a single
/// 91-byte SPKI DER public key via PSA Crypto (`p256-m`).
pub fn verifyRawSigWithKey(
    spki_der: *const [spki_der_len]u8,
    digest: *const [32]u8,
    raw_sig: []const u8,
) FwKeyError!void {
    if (raw_sig.len != raw_sig_len) return FwKeyError.bad_input_data;
    const raw_pub = spki_der[p256_spki_prefix.len..][0..pub_key_raw_len];

    var attr = c.psa_key_attributes_init();
    defer c.psa_reset_key_attributes(&attr);
    c.psa_set_key_type(&attr, c.PSA_KEY_TYPE_ECC_PUBLIC_KEY(c.PSA_ECC_FAMILY_SECP_R1));
    c.psa_set_key_bits(&attr, 256);
    c.psa_set_key_usage_flags(&attr, c.PSA_KEY_USAGE_VERIFY_HASH);
    c.psa_set_key_algorithm(&attr, c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256));

    const key_id = try mbedtls.psa.importKey(&attr, raw_pub);
    defer _ = mbedtls.psa.destroyKey(key_id) catch {};

    try mbedtls.mapPsaErr(c.psa_verify_hash(
        key_id,
        c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256),
        digest,
        digest.len,
        raw_sig.ptr,
        raw_sig.len,
    ));
}

/// Verify an ASN.1 DER ECDSA-SHA256 signature using the KV key first, optionally
/// falling back to `bootstrap_key` during key-rotation transitions.
/// Returns the `KeySource` that verified the signature.
pub fn verifySha256DerWithBootstrap(
    kv_store: anytype,
    bootstrap_key: ?[spki_der_len]u8,
    digest: *const [32]u8,
    der_sig: []const u8,
    allow_bootstrap_fallback: bool,
) FwKeyError!KeySource {
    var kv_der: [spki_der_len]u8 = undefined;
    const has_kv = (try getKvPublicKeyDerFrom(kv_store, &kv_der)) != null;
    if (has_kv) {
        if (verifyDerSigWithKey(&kv_der, digest, der_sig)) |_| {
            return .kv_store;
        } else |err| {
            if (!allow_bootstrap_fallback or bootstrap_key == null) return err;
        }
    }
    if (bootstrap_key) |boot| {
        try verifyDerSigWithKey(&boot, digest, der_sig);
        return .bootstrap;
    }
    return FwKeyError.key_not_found;
}

/// Verify a 64-byte raw ECDSA-SHA256 signature (`r || s`) using the KV key first,
/// optionally falling back to `bootstrap_key`.
pub fn verifySha256RawWithBootstrap(
    kv_store: anytype,
    bootstrap_key: ?[spki_der_len]u8,
    digest: *const [32]u8,
    raw_sig: []const u8,
    allow_bootstrap_fallback: bool,
) FwKeyError!KeySource {
    var kv_der: [spki_der_len]u8 = undefined;
    const has_kv = (try getKvPublicKeyDerFrom(kv_store, &kv_der)) != null;
    if (has_kv) {
        if (verifyRawSigWithKey(&kv_der, digest, raw_sig)) |_| {
            return .kv_store;
        } else |err| {
            if (!allow_bootstrap_fallback or bootstrap_key == null) return err;
        }
    }
    if (bootstrap_key) |boot| {
        try verifyRawSigWithKey(&boot, digest, raw_sig);
        return .bootstrap;
    }
    return FwKeyError.key_not_found;
}

// ============================================================================
// Convenience wrappers backed by global `settings.store` and `bootstrap_spki_der`
// ============================================================================

pub fn getActiveKey() FwKeyError!ResolvedKey {
    return resolveActiveKeyWithBootstrap(&settings.store, bootstrap_spki_der);
}

pub fn getActiveKeyBase64(out: []u8) FwKeyError!struct { source: KeySource, base64: []u8 } {
    const resolved = try getActiveKey();
    return .{
        .source = resolved.source,
        .base64 = try encodeSpkiBase64(&resolved.der, out),
    };
}

pub fn hasKvPublicKey() bool {
    return hasKvPublicKeyIn(&settings.store);
}

pub fn setKvPublicKeyDer(der: []const u8) FwKeyError!void {
    return setKvPublicKeyDerIn(&settings.store, der);
}

pub fn setKvPublicKeyBase64(b64: []const u8) FwKeyError!void {
    return setKvPublicKeyBase64In(&settings.store, b64);
}

pub fn setKvPublicKeyPem(pem: []const u8) FwKeyError!void {
    return setKvPublicKeyPemIn(&settings.store, pem);
}

pub fn clearKvPublicKey() FwKeyError!void {
    return clearKvPublicKeyIn(&settings.store);
}

pub fn verifySha256Der(digest: *const [32]u8, der_sig: []const u8, allow_bootstrap_fallback: bool) FwKeyError!KeySource {
    return verifySha256DerWithBootstrap(&settings.store, bootstrap_spki_der, digest, der_sig, allow_bootstrap_fallback);
}

pub fn verifySha256Raw(digest: *const [32]u8, raw_sig: []const u8, allow_bootstrap_fallback: bool) FwKeyError!KeySource {
    return verifySha256RawWithBootstrap(&settings.store, bootstrap_spki_der, digest, raw_sig, allow_bootstrap_fallback);
}

// ============================================================================
// Host Unit Tests
// ============================================================================

var test_pool = if (builtin.is_test) mbedtls.StaticMemoryPool(32 * 1024).default() else struct {}{};

fn generateTestKeyPair() !struct { key_id: mbedtls.psa.KeyId, spki_der: [spki_der_len]u8 } {
    var attr = c.psa_key_attributes_init();
    defer c.psa_reset_key_attributes(&attr);
    c.psa_set_key_type(&attr, c.PSA_KEY_TYPE_ECC_KEY_PAIR(c.PSA_ECC_FAMILY_SECP_R1));
    c.psa_set_key_bits(&attr, 256);
    c.psa_set_key_usage_flags(&attr, c.PSA_KEY_USAGE_SIGN_HASH);
    c.psa_set_key_algorithm(&attr, c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256));

    const key_id = try mbedtls.psa.generateKey(&attr);
    errdefer _ = mbedtls.psa.destroyKey(key_id) catch {};

    var raw_pub: [pub_key_raw_len]u8 = undefined;
    var pub_len: usize = 0;
    try mbedtls.mapPsaErr(c.psa_export_public_key(key_id, &raw_pub, raw_pub.len, &pub_len));
    try std.testing.expectEqual(pub_key_raw_len, pub_len);

    var spki: [spki_der_len]u8 = undefined;
    @memcpy(spki[0..p256_spki_prefix.len], &p256_spki_prefix);
    @memcpy(spki[p256_spki_prefix.len..], &raw_pub);
    return .{ .key_id = key_id, .spki_der = spki };
}

/// Convert a 64-byte raw ECDSA signature (`r || s`) to ASN.1 DER (`SEQUENCE { INTEGER r, INTEGER s }`)
/// matching `openssl dgst -sha256 -sign` output.
fn rawSigToAsn1Der(raw_sig: *const [64]u8, out: []u8) []u8 {
    const encodeInt = struct {
        fn write(bytes: []const u8, dst: []u8) usize {
            var start: usize = 0;
            while (start + 1 < bytes.len and bytes[start] == 0) : (start += 1) {}
            const sig_bytes = bytes[start..];
            const need_pad: usize = if ((sig_bytes[0] & 0x80) != 0) 1 else 0;
            dst[0] = 0x02;
            dst[1] = @intCast(sig_bytes.len + need_pad);
            var idx: usize = 2;
            if (need_pad == 1) {
                dst[idx] = 0x00;
                idx += 1;
            }
            @memcpy(dst[idx .. idx + sig_bytes.len], sig_bytes);
            return idx + sig_bytes.len;
        }
    }.write;

    var body: [72]u8 = undefined;
    const r_len = encodeInt(raw_sig[0..32], body[0..]);
    const s_len = encodeInt(raw_sig[32..64], body[r_len..]);
    const total = r_len + s_len;
    out[0] = 0x30;
    out[1] = @intCast(total);
    @memcpy(out[2 .. 2 + total], body[0..total]);
    return out[0 .. 2 + total];
}

test "fw_key bootstraps from embedded key, provisions KV override via Base64/PEM, and verifies DER + raw signatures" {
    test_pool.init();
    defer test_pool.deinit();
    test_pool.setVerify(.always);

    try mbedtls.psa.init();
    defer mbedtls.psa.deinit();

    var kv = settings.SettingsStore(settings.NoopLockAdapter).default();
    _ = try kv.init();
    try kv.resetDefaults();

    // Generate two distinct P-256 signing keypairs: bootstrap key and later-provisioned KV key.
    const boot_kp = try generateTestKeyPair();
    defer _ = mbedtls.psa.destroyKey(boot_kp.key_id) catch {};

    const kv_kp = try generateTestKeyPair();
    defer _ = mbedtls.psa.destroyKey(kv_kp.key_id) catch {};

    const digest = try mbedtls.psa.sha256("miso2-firmware-image-v1.0.0");

    // Sign digest with bootstrap key (both raw 64B and OpenSSL-compatible ASN.1 DER).
    var boot_raw_sig: [64]u8 = undefined;
    var sig_out_len: usize = 0;
    try mbedtls.mapPsaErr(c.psa_sign_hash(boot_kp.key_id, c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256), &digest, digest.len, &boot_raw_sig, boot_raw_sig.len, &sig_out_len));
    var boot_der_buf: [74]u8 = undefined;
    const boot_der_sig = rawSigToAsn1Der(&boot_raw_sig, &boot_der_buf);

    // Sign digest with runtime KV key.
    var kv_raw_sig: [64]u8 = undefined;
    try mbedtls.mapPsaErr(c.psa_sign_hash(kv_kp.key_id, c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256), &digest, digest.len, &kv_raw_sig, kv_raw_sig.len, &sig_out_len));
    var kv_der_buf: [74]u8 = undefined;
    const kv_der_sig = rawSigToAsn1Der(&kv_raw_sig, &kv_der_buf);

    // 1. Fresh device (no KV key) -> resolves bootstrap key and verifies bootstrap signatures.
    try std.testing.expect(!hasKvPublicKeyIn(&kv));
    const active1 = try resolveActiveKeyWithBootstrap(&kv, boot_kp.spki_der);
    try std.testing.expectEqual(KeySource.bootstrap, active1.source);
    try std.testing.expectEqualSlices(u8, &boot_kp.spki_der, &active1.der);

    try std.testing.expectEqual(KeySource.bootstrap, try verifySha256DerWithBootstrap(&kv, boot_kp.spki_der, &digest, boot_der_sig, false));
    try std.testing.expectEqual(KeySource.bootstrap, try verifySha256RawWithBootstrap(&kv, boot_kp.spki_der, &digest, &boot_raw_sig, false));
    try std.testing.expectError(FwKeyError.invalid_signature, verifySha256DerWithBootstrap(&kv, boot_kp.spki_der, &digest, kv_der_sig, false));

    // 2. Reject invalid keys before writing to KVDB.
    try std.testing.expectError(FwKeyError.invalid_public_key, setKvPublicKeyBase64In(&kv, "not-a-valid-key"));
    try std.testing.expect(!hasKvPublicKeyIn(&kv));

    // 3. Provision second public key into KV store via Base64 SPKI.
    var kv_b64_buf: [spki_base64_buf_len]u8 = undefined;
    const kv_b64 = try encodeSpkiBase64(&kv_kp.spki_der, &kv_b64_buf);
    try setKvPublicKeyBase64In(&kv, kv_b64);
    try std.testing.expect(hasKvPublicKeyIn(&kv));

    // Active key is now KV store; KV signatures pass, bootstrap fails strict check, passes fallback.
    const active2 = try resolveActiveKeyWithBootstrap(&kv, boot_kp.spki_der);
    try std.testing.expectEqual(KeySource.kv_store, active2.source);
    try std.testing.expectEqualSlices(u8, &kv_kp.spki_der, &active2.der);

    try std.testing.expectEqual(KeySource.kv_store, try verifySha256DerWithBootstrap(&kv, boot_kp.spki_der, &digest, kv_der_sig, false));
    try std.testing.expectEqual(KeySource.kv_store, try verifySha256RawWithBootstrap(&kv, boot_kp.spki_der, &digest, &kv_raw_sig, false));
    try std.testing.expectError(FwKeyError.invalid_signature, verifySha256DerWithBootstrap(&kv, boot_kp.spki_der, &digest, boot_der_sig, false));
    try std.testing.expectEqual(KeySource.bootstrap, try verifySha256DerWithBootstrap(&kv, boot_kp.spki_der, &digest, boot_der_sig, true));

    // 4. Remount KVDB (simulate reboot) -> KV public key persists; also test PEM import.
    try kv.deinit();
    var kv2 = settings.SettingsStore(settings.NoopLockAdapter).default();
    try std.testing.expectEqual(settings.InitStatus.mounted_existing, try kv2.init());
    const active3 = try resolveActiveKeyWithBootstrap(&kv2, boot_kp.spki_der);
    try std.testing.expectEqual(KeySource.kv_store, active3.source);
    try std.testing.expectEqualSlices(u8, &kv_kp.spki_der, &active3.der);

    // Re-import via PEM format.
    var pem_buf: [256]u8 = undefined;
    const pem_str = try std.fmt.bufPrint(&pem_buf, "-----BEGIN PUBLIC KEY-----\n{s}\n-----END PUBLIC KEY-----\n", .{kv_b64});
    try setKvPublicKeyPemIn(&kv2, pem_str);
    try std.testing.expectEqual(KeySource.kv_store, try verifySha256DerWithBootstrap(&kv2, boot_kp.spki_der, &digest, kv_der_sig, false));

    // 5. Clearing KV key cleanly restores bootstrap fallback.
    try clearKvPublicKeyIn(&kv2);
    try std.testing.expect(!hasKvPublicKeyIn(&kv2));
    const active4 = try resolveActiveKeyWithBootstrap(&kv2, boot_kp.spki_der);
    try std.testing.expectEqual(KeySource.bootstrap, active4.source);

    // If neither KV nor bootstrap key is set, report key_not_found.
    try std.testing.expectError(FwKeyError.key_not_found, resolveActiveKeyWithBootstrap(&kv2, null));

    try kv2.deinit();
    try std.testing.expect(test_pool.verify());
}
