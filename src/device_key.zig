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

//! Device EC Identity Key Service (NIST P-256 / `secp256r1`).
//!
//! Locally generates a device P-256 EC keypair via TF-PSA-Crypto (`p256-m`),
//! persists the raw private scalar (`ec_priv_key`, 32 B) and uncompressed SEC1
//! public point (`ec_pub_key`, 65 B) in the FlashDB `"settings"` KVDB, and
//! exposes zero-allocation helpers to query the Base64-encoded public key (both
//! standard 91-byte ASN.1 SubjectPublicKeyInfo DER → 124-char Base64 and raw
//! 65-byte SEC1 point → 88-char Base64) for MQTT/management queries.
//!
//! Security notes:
//! - Temporary stack buffers holding private key material are wiped with
//!   `mbedtls.zeroize()` immediately before returning.
//! - Querying the public key reads only `ec_pub_key` from KVDB and never loads
//!   the private scalar into RAM.
//! - On MCXE247 boards without CSEc FlexNVM partitioning, the private key is
//!   stored in DFlash KVDB; once CSEc is provisioned, key storage can be
//!   migrated without changing the public API.

const std = @import("std");
const builtin = @import("builtin");
const mbedtls = @import("mbedtls");
const settings = @import("settings.zig");

const c = mbedtls.c;

/// Raw NIST P-256 private scalar size in bytes.
pub const priv_key_len: usize = 32;

/// Uncompressed SEC1 NIST P-256 public key size (`0x04 || X(32) || Y(32)`).
pub const pub_key_raw_len: usize = 65;

/// Fixed 26-byte ASN.1 SubjectPublicKeyInfo (SPKI) DER prefix for NIST P-256
/// (`id-ecPublicKey` 1.2.840.10045.2.1 + `prime256v1` 1.2.840.10045.3.1.7,
/// followed directly by the 65-byte uncompressed SEC1 point).
const p256_spki_prefix = [_]u8{
    0x30, 0x59, // SEQUENCE (89 bytes)
    0x30, 0x13, // SEQUENCE (19 bytes) AlgorithmIdentifier
    0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, // OID id-ecPublicKey
    0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, // OID prime256v1 (secp256r1)
    0x03, 0x42, 0x00, // BIT STRING (66 bytes, 0 unused bits)
};

/// Standard ASN.1 SubjectPublicKeyInfo (SPKI) DER length for NIST P-256 (91 bytes).
pub const pub_key_spki_der_len: usize = p256_spki_prefix.len + pub_key_raw_len;

/// Exact Base64 length (without NUL) of the 91-byte SPKI DER public key (124 chars).
pub const pub_key_spki_base64_len: usize = ((pub_key_spki_der_len + 2) / 3) * 4;

/// Minimum buffer size (including trailing NUL written by `mbedtls_base64_encode`)
/// for `getPublicKeyBase64`.
pub const pub_key_spki_base64_buf_len: usize = pub_key_spki_base64_len + 1;

/// Exact Base64 length (without NUL) of the 65-byte raw SEC1 public point (88 chars).
pub const pub_key_raw_base64_len: usize = ((pub_key_raw_len + 2) / 3) * 4;

/// Minimum buffer size (including trailing NUL) for `getPublicKeyRawBase64`.
pub const pub_key_raw_base64_buf_len: usize = pub_key_raw_base64_len + 1;

/// Raw ECDSA P-256 signature length (`r(32) || s(32)`).
pub const sig_len: usize = 64;

pub const DeviceKeyError = settings.SettingsError || mbedtls.Error || error{
    key_not_found,
    invalid_key_length,
};

/// Outcome reported by `ensureKeypair()`.
pub const KeyStatus = enum {
    /// Existing valid P-256 keypair loaded from KVDB.
    loaded_existing,
    /// No valid keypair existed; generated a fresh P-256 keypair and saved it to KVDB.
    generated_new,
    /// Private key existed, and missing/mismatched cached public key was re-derived and saved.
    repaired_public_key,
};

/// Validate a 32-byte raw P-256 private scalar by importing it transiently into PSA Crypto
/// and deriving its 65-byte uncompressed SEC1 public key.
fn derivePublicFromPrivate(priv_key: *const [priv_key_len]u8, pub_out: *[pub_key_raw_len]u8) DeviceKeyError!void {
    var attr = c.psa_key_attributes_init();
    defer c.psa_reset_key_attributes(&attr);
    c.psa_set_key_type(&attr, c.PSA_KEY_TYPE_ECC_KEY_PAIR(c.PSA_ECC_FAMILY_SECP_R1));
    c.psa_set_key_bits(&attr, 256);
    c.psa_set_key_usage_flags(&attr, c.PSA_KEY_USAGE_SIGN_HASH);
    c.psa_set_key_algorithm(&attr, c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256));

    const key_id = try mbedtls.psa.importKey(&attr, priv_key);
    defer _ = mbedtls.psa.destroyKey(key_id) catch {};

    var out_len: usize = 0;
    try mbedtls.mapPsaErr(c.psa_export_public_key(key_id, pub_out, pub_out.len, &out_len));
    if (out_len != pub_key_raw_len or pub_out[0] != 0x04) {
        return DeviceKeyError.corrupt_data;
    }
}

/// Generate a fresh P-256 keypair via PSA Crypto (`p256-m`) and persist both
/// `ec_priv_key` (32 B) and `ec_pub_key` (65 B) in `kv_store`.
pub fn generateAndStore(kv_store: anytype) DeviceKeyError!void {
    var attr = c.psa_key_attributes_init();
    defer c.psa_reset_key_attributes(&attr);
    c.psa_set_key_type(&attr, c.PSA_KEY_TYPE_ECC_KEY_PAIR(c.PSA_ECC_FAMILY_SECP_R1));
    c.psa_set_key_bits(&attr, 256);
    c.psa_set_key_usage_flags(&attr, c.PSA_KEY_USAGE_EXPORT | c.PSA_KEY_USAGE_SIGN_HASH);
    c.psa_set_key_algorithm(&attr, c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256));

    const key_id = try mbedtls.psa.generateKey(&attr);
    defer _ = mbedtls.psa.destroyKey(key_id) catch {};

    var priv_buf: [priv_key_len]u8 = undefined;
    defer mbedtls.zeroize(&priv_buf);
    var priv_len: usize = 0;
    try mbedtls.mapPsaErr(c.psa_export_key(key_id, &priv_buf, priv_buf.len, &priv_len));
    if (priv_len != priv_key_len) return DeviceKeyError.invalid_key_length;

    var pub_buf: [pub_key_raw_len]u8 = undefined;
    var pub_len: usize = 0;
    try mbedtls.mapPsaErr(c.psa_export_public_key(key_id, &pub_buf, pub_buf.len, &pub_len));
    if (pub_len != pub_key_raw_len or pub_buf[0] != 0x04) return DeviceKeyError.corrupt_data;

    try kv_store.setBlob(settings.Keys.ec_priv_key, &priv_buf);
    try kv_store.setBlob(settings.Keys.ec_pub_key, &pub_buf);
}

/// Ensure the device has a valid P-256 keypair persisted in `kv_store`.
///
/// - If a valid `ec_priv_key` already exists, preserves it across reboots (and
///   re-derives/repairs `ec_pub_key` if missing or mismatched).
/// - If no valid `ec_priv_key` exists, generates a new keypair locally and stores it.
pub fn ensureKeypairIn(kv_store: anytype) DeviceKeyError!KeyStatus {
    var priv_buf: [priv_key_len]u8 = undefined;
    defer mbedtls.zeroize(&priv_buf);

    const existing_priv = kv_store.getBlob(settings.Keys.ec_priv_key, &priv_buf) catch |err| switch (err) {
        // Oversized/corrupt stored blob -> regenerate cleanly.
        settings.SettingsError.buffer_too_small => null,
        else => return err,
    };

    if (existing_priv) |priv_slice| {
        if (priv_slice.len == priv_key_len) {
            var derived_pub: [pub_key_raw_len]u8 = undefined;
            if (derivePublicFromPrivate(&priv_buf, &derived_pub)) |_| {
                var stored_pub: [pub_key_raw_len]u8 = undefined;
                const existing_pub = kv_store.getBlob(settings.Keys.ec_pub_key, &stored_pub) catch |err| switch (err) {
                    settings.SettingsError.buffer_too_small => null,
                    else => return err,
                };
                if (existing_pub) |pub_slice| {
                    if (pub_slice.len == pub_key_raw_len and std.mem.eql(u8, pub_slice, &derived_pub)) {
                        return .loaded_existing;
                    }
                }
                try kv_store.setBlob(settings.Keys.ec_pub_key, &derived_pub);
                return .repaired_public_key;
            } else |_| {
                // Stored scalar is invalid for P-256; regenerate below.
            }
        }
    }

    try generateAndStore(kv_store);
    return .generated_new;
}

/// Explicitly generate and persist a fresh P-256 keypair, replacing any existing keys.
pub fn rotateKeypairIn(kv_store: anytype) DeviceKeyError!void {
    try generateAndStore(kv_store);
}

/// Non-destructively check whether both private and public key blobs are stored in `kv_store`.
pub fn hasKeypairIn(kv_store: anytype) bool {
    var priv_buf: [priv_key_len]u8 = undefined;
    defer mbedtls.zeroize(&priv_buf);
    const priv = (kv_store.getBlob(settings.Keys.ec_priv_key, &priv_buf) catch return false) orelse return false;
    if (priv.len != priv_key_len) return false;

    var pub_buf: [pub_key_raw_len]u8 = undefined;
    const pub_k = (kv_store.getBlob(settings.Keys.ec_pub_key, &pub_buf) catch return false) orelse return false;
    return pub_k.len == pub_key_raw_len and pub_k[0] == 0x04;
}

/// Read the raw 65-byte uncompressed SEC1 public key (`0x04 || X || Y`) from `kv_store`.
/// Never loads the private key into RAM.
pub fn getPublicKeyRawFrom(kv_store: anytype, out: *[pub_key_raw_len]u8) DeviceKeyError![]u8 {
    const raw = (try kv_store.getBlob(settings.Keys.ec_pub_key, out)) orelse return DeviceKeyError.key_not_found;
    if (raw.len != pub_key_raw_len or raw[0] != 0x04) return DeviceKeyError.invalid_key_length;
    return raw;
}

/// Encode the persisted public key as standard 91-byte ASN.1 SubjectPublicKeyInfo (SPKI) DER.
pub fn getPublicKeySpkiDerFrom(kv_store: anytype, out: *[pub_key_spki_der_len]u8) DeviceKeyError![]u8 {
    var raw_pub: [pub_key_raw_len]u8 = undefined;
    _ = try getPublicKeyRawFrom(kv_store, &raw_pub);
    @memcpy(out[0..p256_spki_prefix.len], &p256_spki_prefix);
    @memcpy(out[p256_spki_prefix.len..], &raw_pub);
    return out[0..pub_key_spki_der_len];
}

/// Return the standard Base64-encoded SubjectPublicKeyInfo (SPKI) DER public key (124 ASCII chars).
///
/// This is the standard OpenSSL / PEM body format (`MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE...`),
/// ready to return directly from an MQTT query command.
/// `out` must be at least `pub_key_spki_base64_buf_len` (125) bytes.
pub fn getPublicKeyBase64From(kv_store: anytype, out: []u8) DeviceKeyError![]u8 {
    if (out.len < pub_key_spki_base64_buf_len) return DeviceKeyError.buffer_too_small;
    var der: [pub_key_spki_der_len]u8 = undefined;
    const der_slice = try getPublicKeySpkiDerFrom(kv_store, &der);
    return try mbedtls.base64Encode(der_slice, out);
}

/// Return the Base64-encoded raw 65-byte uncompressed SEC1 public point (88 ASCII chars).
/// `out` must be at least `pub_key_raw_base64_buf_len` (89) bytes.
pub fn getPublicKeyRawBase64From(kv_store: anytype, out: []u8) DeviceKeyError![]u8 {
    if (out.len < pub_key_raw_base64_buf_len) return DeviceKeyError.buffer_too_small;
    var raw_pub: [pub_key_raw_len]u8 = undefined;
    const raw_slice = try getPublicKeyRawFrom(kv_store, &raw_pub);
    return try mbedtls.base64Encode(raw_slice, out);
}

/// Import the persisted P-256 private key into a transient volatile PSA key slot.
/// Caller is responsible for calling `mbedtls.psa.destroyKey(key_id)`.
pub fn importPsaKeyFrom(
    kv_store: anytype,
    usage: mbedtls.psa.KeyUsage,
    alg: mbedtls.psa.Algorithm,
) DeviceKeyError!mbedtls.psa.KeyId {
    var priv_buf: [priv_key_len]u8 = undefined;
    defer mbedtls.zeroize(&priv_buf);

    const priv_slice = (try kv_store.getBlob(settings.Keys.ec_priv_key, &priv_buf)) orelse return DeviceKeyError.key_not_found;
    if (priv_slice.len != priv_key_len) return DeviceKeyError.invalid_key_length;

    var attr = c.psa_key_attributes_init();
    defer c.psa_reset_key_attributes(&attr);
    c.psa_set_key_type(&attr, c.PSA_KEY_TYPE_ECC_KEY_PAIR(c.PSA_ECC_FAMILY_SECP_R1));
    c.psa_set_key_bits(&attr, 256);
    c.psa_set_key_usage_flags(&attr, usage);
    c.psa_set_key_algorithm(&attr, alg);

    return try mbedtls.psa.importKey(&attr, &priv_buf);
}

/// Sign a 32-byte SHA-256 digest with the persisted device P-256 private key.
/// Writes the 64-byte raw ECDSA signature (`r || s`) into `sig_out`.
pub fn signSha256From(
    kv_store: anytype,
    digest: *const [32]u8,
    sig_out: *[sig_len]u8,
) DeviceKeyError![]u8 {
    const key_id = try importPsaKeyFrom(
        kv_store,
        c.PSA_KEY_USAGE_SIGN_HASH,
        c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256),
    );
    defer _ = mbedtls.psa.destroyKey(key_id) catch {};

    var out_len: usize = 0;
    try mbedtls.mapPsaErr(c.psa_sign_hash(
        key_id,
        c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256),
        digest,
        digest.len,
        sig_out,
        sig_out.len,
        &out_len,
    ));
    return sig_out[0..out_len];
}

// ============================================================================
// Convenience wrappers backed by the global `settings.store`
// ============================================================================

pub fn ensureKeypair() DeviceKeyError!KeyStatus {
    return ensureKeypairIn(&settings.store);
}

pub fn rotateKeypair() DeviceKeyError!void {
    return rotateKeypairIn(&settings.store);
}

pub fn hasKeypair() bool {
    return hasKeypairIn(&settings.store);
}

pub fn getPublicKeyRaw(out: *[pub_key_raw_len]u8) DeviceKeyError![]u8 {
    return getPublicKeyRawFrom(&settings.store, out);
}

pub fn getPublicKeySpkiDer(out: *[pub_key_spki_der_len]u8) DeviceKeyError![]u8 {
    return getPublicKeySpkiDerFrom(&settings.store, out);
}

pub fn getPublicKeyBase64(out: []u8) DeviceKeyError![]u8 {
    return getPublicKeyBase64From(&settings.store, out);
}

pub fn getPublicKeyRawBase64(out: []u8) DeviceKeyError![]u8 {
    return getPublicKeyRawBase64From(&settings.store, out);
}

pub fn signSha256(digest: *const [32]u8, sig_out: *[sig_len]u8) DeviceKeyError![]u8 {
    return signSha256From(&settings.store, digest, sig_out);
}

// ============================================================================
// Host Unit Tests (in-memory FlashDB NOR-flash + Mbed TLS 32 KiB static pool)
// ============================================================================

var test_tls_pool = if (builtin.is_test) mbedtls.StaticMemoryPool(32 * 1024).default() else struct {}{};

test "device_key generates, persists across remount, exports valid SPKI Base64, signs, repairs, and rotates" {
    test_tls_pool.init();
    defer test_tls_pool.deinit();
    test_tls_pool.setVerify(.always);

    try mbedtls.psa.init();
    defer mbedtls.psa.deinit();

    // Format a fresh mock settings partition via settings.zig's built-in NOR-flash FAL mock.
    var kv = settings.SettingsStore(settings.NoopLockAdapter).default();
    _ = try kv.init();
    try kv.resetDefaults();

    try std.testing.expect(!hasKeypairIn(&kv));
    var pub_b64_1: [pub_key_spki_base64_buf_len]u8 = undefined;
    try std.testing.expectError(DeviceKeyError.key_not_found, getPublicKeyBase64From(&kv, &pub_b64_1));

    // 1. First boot generates and persists a fresh P-256 keypair.
    try std.testing.expectEqual(KeyStatus.generated_new, try ensureKeypairIn(&kv));
    try std.testing.expect(hasKeypairIn(&kv));

    const b64_1 = try getPublicKeyBase64From(&kv, &pub_b64_1);
    try std.testing.expectEqual(pub_key_spki_base64_len, b64_1.len);
    // Every NIST P-256 SPKI DER Base64 starts with the fixed header prefix "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE".
    try std.testing.expect(std.mem.startsWith(u8, b64_1, "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE"));

    var raw_b64_buf: [pub_key_raw_base64_buf_len]u8 = undefined;
    const raw_b64 = try getPublicKeyRawBase64From(&kv, &raw_b64_buf);
    try std.testing.expectEqual(pub_key_raw_base64_len, raw_b64.len);

    // 2. Decode SPKI Base64 back to DER and validate it parses cleanly as a 256-bit EC public key in Mbed TLS PK.
    var decoded_der: [pub_key_spki_der_len]u8 = undefined;
    const der_slice = try mbedtls.base64Decode(b64_1, &decoded_der);
    try std.testing.expectEqual(pub_key_spki_der_len, der_slice.len);

    var pk_ctx = mbedtls.PkContext.init();
    defer pk_ctx.deinit();
    try pk_ctx.parsePublicKey(der_slice);
    try std.testing.expectEqual(@as(usize, 256), pk_ctx.bitLen());

    // 3. Sign a SHA-256 digest with the persisted private key and verify via PSA using the exported public key.
    const digest = try mbedtls.psa.sha256("miso2-device-attestation-challenge");
    var sig: [sig_len]u8 = undefined;
    const sig_slice = try signSha256From(&kv, &digest, &sig);
    try std.testing.expectEqual(sig_len, sig_slice.len);

    var raw_pub: [pub_key_raw_len]u8 = undefined;
    const raw_pub_slice = try getPublicKeyRawFrom(&kv, &raw_pub);

    var pub_attr = c.psa_key_attributes_init();
    defer c.psa_reset_key_attributes(&pub_attr);
    c.psa_set_key_type(&pub_attr, c.PSA_KEY_TYPE_ECC_PUBLIC_KEY(c.PSA_ECC_FAMILY_SECP_R1));
    c.psa_set_key_bits(&pub_attr, 256);
    c.psa_set_key_usage_flags(&pub_attr, c.PSA_KEY_USAGE_VERIFY_HASH);
    c.psa_set_key_algorithm(&pub_attr, c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256));

    const pub_key_id = try mbedtls.psa.importKey(&pub_attr, raw_pub_slice);
    defer _ = mbedtls.psa.destroyKey(pub_key_id) catch {};

    try mbedtls.mapPsaErr(c.psa_verify_hash(
        pub_key_id,
        c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256),
        &digest,
        digest.len,
        sig_slice.ptr,
        sig_slice.len,
    ));

    // Tampering with digest must fail signature verification.
    var bad_digest = digest;
    bad_digest[0] ^= 0xFF;
    try std.testing.expectError(
        mbedtls.Error.invalid_signature,
        mbedtls.mapPsaErr(c.psa_verify_hash(
            pub_key_id,
            c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256),
            &bad_digest,
            bad_digest.len,
            sig_slice.ptr,
            sig_slice.len,
        )),
    );

    // 4. Remount KVDB (simulating reboot) -> preserves exact same keypair.
    try kv.deinit();
    var kv2 = settings.SettingsStore(settings.NoopLockAdapter).default();
    try std.testing.expectEqual(settings.InitStatus.mounted_existing, try kv2.init());
    try std.testing.expectEqual(KeyStatus.loaded_existing, try ensureKeypairIn(&kv2));

    var pub_b64_2: [pub_key_spki_base64_buf_len]u8 = undefined;
    const b64_2 = try getPublicKeyBase64From(&kv2, &pub_b64_2);
    try std.testing.expectEqualStrings(b64_1, b64_2);

    // 5. Deleting cached ec_pub_key repairs it from ec_priv_key without changing the identity.
    try kv2.del(settings.Keys.ec_pub_key);
    try std.testing.expectEqual(KeyStatus.repaired_public_key, try ensureKeypairIn(&kv2));

    var pub_b64_repaired: [pub_key_spki_base64_buf_len]u8 = undefined;
    const b64_rep = try getPublicKeyBase64From(&kv2, &pub_b64_repaired);
    try std.testing.expectEqualStrings(b64_1, b64_rep);

    // 6. Explicit rotation replaces the keypair with a brand-new public key.
    try rotateKeypairIn(&kv2);
    var pub_b64_rot: [pub_key_spki_base64_buf_len]u8 = undefined;
    const b64_rot = try getPublicKeyBase64From(&kv2, &pub_b64_rot);
    try std.testing.expect(!std.mem.eql(u8, b64_1, b64_rot));
    try std.testing.expect(std.mem.startsWith(u8, b64_rot, "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE"));

    try kv2.deinit();
    try std.testing.expect(test_tls_pool.verify());
}
