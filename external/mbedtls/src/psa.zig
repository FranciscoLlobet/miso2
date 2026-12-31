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

//! First-level Zig facade over TF-PSA-Crypto (PSA Cryptography API 1.x).
//!
//! All crypto in Mbed TLS 4.x runs through PSA Crypto. Call `init()` once after
//! initializing the memory pool (and threading alt on RTOS targets).

const std = @import("std");
const core = @import("core.zig");
const c = core.c;

pub const Error = core.mbedtlsError;
pub const KeyId = c.mbedtls_svc_key_id_t;
pub const KeyAttributes = c.psa_key_attributes_t;
pub const Algorithm = c.psa_algorithm_t;
pub const KeyType = c.psa_key_type_t;
pub const KeyUsage = c.psa_key_usage_t;

/// Initialize the PSA Cryptography subsystem and seed its internal DRBG.
pub fn init() Error!void {
    try core.mapPsaErr(c.psa_crypto_init());
}

/// Tear down the PSA Cryptography subsystem and free all internal slots/buffers.
pub fn deinit() void {
    c.mbedtls_psa_crypto_free();
}

/// Fill `out` with cryptographically strong random bytes from PSA DRBG.
pub fn generateRandom(out: []u8) Error!void {
    if (out.len == 0) return;
    try core.mapPsaErr(c.psa_generate_random(out.ptr, out.len));
}

/// Compute SHA-256 digest of `input` into a 32-byte array.
pub fn sha256(input: []const u8) Error![32]u8 {
    var digest: [32]u8 = undefined;
    var hash_len: usize = 0;
    const in_ptr: [*c]const u8 = if (input.len == 0) &digest else input.ptr;
    try core.mapPsaErr(c.psa_hash_compute(
        c.PSA_ALG_SHA_256,
        in_ptr,
        input.len,
        &digest,
        digest.len,
        &hash_len,
    ));
    if (hash_len != digest.len) return Error.corrupt_data;
    return digest;
}

/// Streaming SHA-256 hash context backed by `psa_hash_operation_t`
/// (allocation-free incremental hashing for flash partitions and OTA images).
pub const Sha256 = struct {
    op: c.psa_hash_operation_t = std.mem.zeroes(c.psa_hash_operation_t),
    active: bool = false,

    pub fn init() Sha256 {
        return .{
            .op = c.psa_hash_operation_init(),
            .active = false,
        };
    }

    /// Begin a new SHA-256 computation.
    pub fn start(self: *Sha256) Error!void {
        if (self.active) {
            _ = c.psa_hash_abort(&self.op);
            self.active = false;
        }
        self.op = c.psa_hash_operation_init();
        try core.mapPsaErr(c.psa_hash_setup(&self.op, c.PSA_ALG_SHA_256));
        self.active = true;
    }

    /// Feed a chunk of data into the ongoing SHA-256 computation.
    pub fn update(self: *Sha256, chunk: []const u8) Error!void {
        if (!self.active) return Error.bad_state;
        if (chunk.len == 0) return;
        try core.mapPsaErr(c.psa_hash_update(&self.op, chunk.ptr, chunk.len));
    }

    /// Finalize the SHA-256 computation and write the 32-byte digest into `out`.
    pub fn finish(self: *Sha256, out: *[32]u8) Error!void {
        if (!self.active) return Error.bad_state;
        defer self.active = false;
        var hash_len: usize = 0;
        try core.mapPsaErr(c.psa_hash_finish(&self.op, out, out.len, &hash_len));
        if (hash_len != out.len) return Error.corrupt_data;
    }

    /// Abort any in-progress hash operation and wipe internal state.
    pub fn deinit(self: *Sha256) void {
        _ = c.psa_hash_abort(&self.op);
        self.active = false;
    }
};

/// Import a volatile key and return its PSA key identifier.
pub fn importKey(attr: *const KeyAttributes, key_bytes: []const u8) Error!KeyId {
    var key_id: KeyId = std.mem.zeroes(KeyId);
    try core.mapPsaErr(c.psa_import_key(attr, key_bytes.ptr, key_bytes.len, &key_id));
    return key_id;
}

/// Generate a volatile key according to `attr`.
pub fn generateKey(attr: *const KeyAttributes) Error!KeyId {
    var key_id: KeyId = std.mem.zeroes(KeyId);
    try core.mapPsaErr(c.psa_generate_key(attr, &key_id));
    return key_id;
}

/// Destroy a PSA key and wipe its slot.
pub fn destroyKey(key_id: KeyId) Error!void {
    try core.mapPsaErr(c.psa_destroy_key(key_id));
}

/// Compute HMAC-SHA256 over `input` using `key_bytes`.
pub fn hmacSha256(key_bytes: []const u8, input: []const u8) Error![32]u8 {
    var attr = c.psa_key_attributes_init();
    defer c.psa_reset_key_attributes(&attr);
    c.psa_set_key_type(&attr, c.PSA_KEY_TYPE_HMAC);
    c.psa_set_key_usage_flags(&attr, c.PSA_KEY_USAGE_SIGN_MESSAGE);
    c.psa_set_key_algorithm(&attr, c.PSA_ALG_HMAC(c.PSA_ALG_SHA_256));

    const key_id = try importKey(&attr, key_bytes);
    defer _ = destroyKey(key_id) catch {};

    var mac: [32]u8 = undefined;
    var mac_len: usize = 0;
    const in_ptr: [*c]const u8 = if (input.len == 0) &mac else input.ptr;
    try core.mapPsaErr(c.psa_mac_compute(
        key_id,
        c.PSA_ALG_HMAC(c.PSA_ALG_SHA_256),
        in_ptr,
        input.len,
        &mac,
        mac.len,
        &mac_len,
    ));
    if (mac_len != mac.len) return Error.corrupt_data;
    return mac;
}

/// Encrypt and authenticate `plaintext` with AES-GCM (128- or 256-bit `key_bytes`).
/// `out` must have room for `plaintext.len + 16` bytes (ciphertext + 16-byte tag).
pub fn aesGcmEncrypt(
    key_bytes: []const u8,
    nonce: []const u8,
    additional_data: []const u8,
    plaintext: []const u8,
    out: []u8,
) Error![]u8 {
    var attr = c.psa_key_attributes_init();
    defer c.psa_reset_key_attributes(&attr);
    c.psa_set_key_type(&attr, c.PSA_KEY_TYPE_AES);
    c.psa_set_key_usage_flags(&attr, c.PSA_KEY_USAGE_ENCRYPT);
    c.psa_set_key_algorithm(&attr, c.PSA_ALG_GCM);

    const key_id = try importKey(&attr, key_bytes);
    defer _ = destroyKey(key_id) catch {};

    var out_len: usize = 0;
    var dummy: [1]u8 = .{0};
    const ad_ptr: [*c]const u8 = if (additional_data.len == 0) &dummy else additional_data.ptr;
    const pt_ptr: [*c]const u8 = if (plaintext.len == 0) &dummy else plaintext.ptr;
    try core.mapPsaErr(c.psa_aead_encrypt(
        key_id,
        c.PSA_ALG_GCM,
        nonce.ptr,
        nonce.len,
        ad_ptr,
        additional_data.len,
        pt_ptr,
        plaintext.len,
        out.ptr,
        out.len,
        &out_len,
    ));
    return out[0..out_len];
}

/// Decrypt and authenticate AES-GCM `ciphertext_and_tag` into `out`.
pub fn aesGcmDecrypt(
    key_bytes: []const u8,
    nonce: []const u8,
    additional_data: []const u8,
    ciphertext_and_tag: []const u8,
    out: []u8,
) Error![]u8 {
    var attr = c.psa_key_attributes_init();
    defer c.psa_reset_key_attributes(&attr);
    c.psa_set_key_type(&attr, c.PSA_KEY_TYPE_AES);
    c.psa_set_key_usage_flags(&attr, c.PSA_KEY_USAGE_DECRYPT);
    c.psa_set_key_algorithm(&attr, c.PSA_ALG_GCM);

    const key_id = try importKey(&attr, key_bytes);
    defer _ = destroyKey(key_id) catch {};

    var out_len: usize = 0;
    var dummy: [1]u8 = .{0};
    const ad_ptr: [*c]const u8 = if (additional_data.len == 0) &dummy else additional_data.ptr;
    const out_ptr: [*c]u8 = if (out.len == 0) &dummy else out.ptr;
    try core.mapPsaErr(c.psa_aead_decrypt(
        key_id,
        c.PSA_ALG_GCM,
        nonce.ptr,
        nonce.len,
        ad_ptr,
        additional_data.len,
        ciphertext_and_tag.ptr,
        ciphertext_and_tag.len,
        out_ptr,
        out.len,
        &out_len,
    ));
    return out[0..out_len];
}
