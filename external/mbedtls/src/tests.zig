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

//! Host unit tests for the Mbed TLS 4.x + TF-PSA-Crypto Zig package,
//! verifying minimal-allocation static memory pool operation, PSA Crypto
//! primitives, X.509 parsing, and TLS client context setup.

const std = @import("std");
const mbedtls = @import("mbedtls");
const c = mbedtls.c;

// Dedicated 32 KiB static memory pool matching the Cortex-M4 MCXE247 budget.
var test_pool = mbedtls.StaticMemoryPool(32 * 1024).default();

test "mbedtls version and static memory pool lifecycle" {
    try std.testing.expectEqualStrings("4.3.0", mbedtls.version_string);
    try std.testing.expect(mbedtls.has_memory_buffer_alloc);

    test_pool.init();
    defer test_pool.deinit();

    test_pool.setVerify(.always);
    try std.testing.expect(test_pool.verify());

    try mbedtls.psa.init();
    defer mbedtls.psa.deinit();

    const stats = test_pool.stats();
    try std.testing.expectEqual(@as(usize, 32 * 1024), stats.capacity_bytes);
    try std.testing.expect(stats.max_used_bytes < 32 * 1024);
}

test "psa sha256 NIST test vector and random generation" {
    test_pool.init();
    defer test_pool.deinit();

    try mbedtls.psa.init();
    defer mbedtls.psa.deinit();

    // SHA-256("abc") = ba7816bf 8f01cfea 414140de 5dae2223 b00361a3 96177a9c b410ff61 f20015ad
    const expected = [_]u8{
        0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea,
        0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
        0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c,
        0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad,
    };
    const digest = try mbedtls.psa.sha256("abc");
    try std.testing.expectEqualSlices(u8, &expected, &digest);

    var rand_a: [32]u8 = std.mem.zeroes([32]u8);
    var rand_b: [32]u8 = std.mem.zeroes([32]u8);
    try mbedtls.psa.generateRandom(&rand_a);
    try mbedtls.psa.generateRandom(&rand_b);
    try std.testing.expect(!std.mem.eql(u8, &rand_a, &rand_b));
    try std.testing.expect(test_pool.verify());
}

test "psa hmac-sha256 and aes-128-gcm roundtrip with tamper rejection" {
    test_pool.init();
    defer test_pool.deinit();

    try mbedtls.psa.init();
    defer mbedtls.psa.deinit();

    // RFC 4231 test case 2: key = "Jefe", data = "what do ya want for nothing?"
    const expected_mac = [_]u8{
        0x5b, 0xdc, 0xc1, 0x46, 0xbf, 0x60, 0x75, 0x4e,
        0x6a, 0x04, 0x24, 0x26, 0x08, 0x95, 0x75, 0xc7,
        0x5a, 0x00, 0x3f, 0x08, 0x9d, 0x27, 0x39, 0x83,
        0x9d, 0xec, 0x58, 0xb9, 0x64, 0xec, 0x38, 0x43,
    };
    const mac = try mbedtls.psa.hmacSha256("Jefe", "what do ya want for nothing?");
    try std.testing.expectEqualSlices(u8, &expected_mac, &mac);

    const key = [_]u8{0x42} ** 16;
    const nonce = [_]u8{0x24} ** 12;
    const aad = "miso2-header";
    const plaintext = "hello from MCXE247 TLS memory pool!";

    var ct_buf: [plaintext.len + 16]u8 = undefined;
    const ct = try mbedtls.psa.aesGcmEncrypt(&key, &nonce, aad, plaintext, &ct_buf);
    try std.testing.expectEqual(plaintext.len + 16, ct.len);

    var pt_buf: [plaintext.len]u8 = undefined;
    const pt = try mbedtls.psa.aesGcmDecrypt(&key, &nonce, aad, ct, &pt_buf);
    try std.testing.expectEqualStrings(plaintext, pt);

    // Flipping a bit in ciphertext must fail authentication.
    ct_buf[0] ^= 0x01;
    try std.testing.expectError(
        mbedtls.Error.invalid_signature,
        mbedtls.psa.aesGcmDecrypt(&key, &nonce, aad, ct, &pt_buf),
    );
    try std.testing.expect(test_pool.verify());
}

test "psa p256-m keygen, ecdsa sign/verify, and ecdh shared secret" {
    test_pool.init();
    defer test_pool.deinit();

    try mbedtls.psa.init();
    defer mbedtls.psa.deinit();

    // Generate two P-256 key pairs for ECDH.
    var ecdh_attr = c.psa_key_attributes_init();
    defer c.psa_reset_key_attributes(&ecdh_attr);
    c.psa_set_key_type(&ecdh_attr, c.PSA_KEY_TYPE_ECC_KEY_PAIR(c.PSA_ECC_FAMILY_SECP_R1));
    c.psa_set_key_bits(&ecdh_attr, 256);
    c.psa_set_key_usage_flags(&ecdh_attr, c.PSA_KEY_USAGE_DERIVE);
    c.psa_set_key_algorithm(&ecdh_attr, c.PSA_ALG_ECDH);

    const alice_key = try mbedtls.psa.generateKey(&ecdh_attr);
    defer _ = mbedtls.psa.destroyKey(alice_key) catch {};
    const bob_key = try mbedtls.psa.generateKey(&ecdh_attr);
    defer _ = mbedtls.psa.destroyKey(bob_key) catch {};

    var alice_pub: [65]u8 = undefined;
    var alice_pub_len: usize = 0;
    try mbedtls.mapPsaErr(c.psa_export_public_key(alice_key, &alice_pub, alice_pub.len, &alice_pub_len));

    var bob_pub: [65]u8 = undefined;
    var bob_pub_len: usize = 0;
    try mbedtls.mapPsaErr(c.psa_export_public_key(bob_key, &bob_pub, bob_pub.len, &bob_pub_len));

    var secret_a: [32]u8 = undefined;
    var secret_a_len: usize = 0;
    try mbedtls.mapPsaErr(c.psa_raw_key_agreement(
        c.PSA_ALG_ECDH,
        alice_key,
        &bob_pub,
        bob_pub_len,
        &secret_a,
        secret_a.len,
        &secret_a_len,
    ));

    var secret_b: [32]u8 = undefined;
    var secret_b_len: usize = 0;
    try mbedtls.mapPsaErr(c.psa_raw_key_agreement(
        c.PSA_ALG_ECDH,
        bob_key,
        &alice_pub,
        alice_pub_len,
        &secret_b,
        secret_b.len,
        &secret_b_len,
    ));

    try std.testing.expectEqual(@as(usize, 32), secret_a_len);
    try std.testing.expectEqualSlices(u8, secret_a[0..secret_a_len], secret_b[0..secret_b_len]);

    // ECDSA P-256 sign + verify over a SHA-256 hash.
    var sign_attr = c.psa_key_attributes_init();
    defer c.psa_reset_key_attributes(&sign_attr);
    c.psa_set_key_type(&sign_attr, c.PSA_KEY_TYPE_ECC_KEY_PAIR(c.PSA_ECC_FAMILY_SECP_R1));
    c.psa_set_key_bits(&sign_attr, 256);
    c.psa_set_key_usage_flags(&sign_attr, c.PSA_KEY_USAGE_SIGN_HASH | c.PSA_KEY_USAGE_VERIFY_HASH);
    c.psa_set_key_algorithm(&sign_attr, c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256));

    const sign_key = try mbedtls.psa.generateKey(&sign_attr);
    defer _ = mbedtls.psa.destroyKey(sign_key) catch {};

    const hash = try mbedtls.psa.sha256("miso2 firmware attestation");
    var sig: [64]u8 = undefined;
    var sig_len: usize = 0;
    try mbedtls.mapPsaErr(c.psa_sign_hash(
        sign_key,
        c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256),
        &hash,
        hash.len,
        &sig,
        sig.len,
        &sig_len,
    ));
    try mbedtls.mapPsaErr(c.psa_verify_hash(
        sign_key,
        c.PSA_ALG_ECDSA(c.PSA_ALG_SHA_256),
        &hash,
        hash.len,
        &sig,
        sig_len,
    ));
    try std.testing.expect(test_pool.verify());
}

test "tls client config and context stay within 32 KiB static memory pool with zero leaks" {
    test_pool.init();
    defer test_pool.deinit();
    test_pool.setVerify(.always);

    try mbedtls.psa.init();
    defer mbedtls.psa.deinit();

    const baseline = test_pool.stats();

    {
        var cfg = mbedtls.TlsConfig.init();
        defer cfg.deinit();
        try cfg.defaults(.client, .stream, .default);
        cfg.setAuthMode(.required);
        // With ssl_out_content_len == 1460 (lwIP TCP_MSS), MFL 1024 fits and 2048 is rejected.
        try cfg.setMaxFragLen(.len_1024);
        try std.testing.expectError(mbedtls.Error.bad_input_data, cfg.setMaxFragLen(.len_2048));

        var ca = mbedtls.CertificateChain.init();
        defer ca.deinit();
        cfg.setCaChain(&ca);

        var ctx = mbedtls.TlsContext.init();
        defer ctx.deinit();
        try ctx.setup(&cfg);
        try ctx.setHostname("mqtt.example.org");

        const active = test_pool.stats();
        try std.testing.expect(active.cur_used_bytes > baseline.cur_used_bytes);
        try std.testing.expect(active.max_used_bytes < 16 * 1024);
        try std.testing.expect(test_pool.verify());
    }

    // After Config + CertificateChain + Context teardown, pool usage returns to baseline.
    const after = test_pool.stats();
    try std.testing.expectEqual(baseline.cur_used_bytes, after.cur_used_bytes);
    try std.testing.expect(test_pool.verify());
}

test "streaming psa sha256 matches one-shot digest" {
    test_pool.init();
    defer test_pool.deinit();

    try mbedtls.psa.init();
    defer mbedtls.psa.deinit();

    const expected = try mbedtls.psa.sha256("The quick brown fox jumps over the lazy dog");

    var hasher = mbedtls.Sha256.init();
    defer hasher.deinit();
    try hasher.start();
    try hasher.update("The quick ");
    try hasher.update("brown fox jumps ");
    try hasher.update("over the lazy dog");

    var actual: [32]u8 = undefined;
    try hasher.finish(&actual);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    try std.testing.expect(test_pool.verify());
}

test "base64 encode and decode roundtrip" {
    const input = "miso2-mcxe247-public-key-payload";
    var enc_buf: [64]u8 = undefined;
    const encoded = try mbedtls.base64Encode(input, &enc_buf);
    try std.testing.expectEqualStrings("bWlzbzItbWN4ZTI0Ny1wdWJsaWMta2V5LXBheWxvYWQ=", encoded);

    var dec_buf: [64]u8 = undefined;
    const decoded = try mbedtls.base64Decode(encoded, &dec_buf);
    try std.testing.expectEqualStrings(input, decoded);

    const decoded_z = try mbedtls.base64DecodeZ("bWlzbzItbWN4ZTI0Ny1wdWJsaWMta2V5LXBheWxvYWQ=", &dec_buf);
    try std.testing.expectEqualStrings(input, decoded_z);

    try std.testing.expectError(mbedtls.Error.bad_input_data, mbedtls.base64Decode("!!!invalid!!!", &dec_buf));
}

var fake_clock_ms: i64 = 1000;
fn testClockMs() i64 {
    return fake_clock_ms;
}

test "dtls timing delay state transitions without RTOS timer allocation" {
    fake_clock_ms = 1000;
    var timer = mbedtls.TimingDelay.initWithClock(testClockMs);
    try std.testing.expectEqual(mbedtls.DelayState.cancelled, timer.getDelay());

    // Set int=250ms, fin=1000ms via C-ABI callback
    mbedtls.TimingDelay.setDelayC(&timer, 250, 1000);
    try std.testing.expectEqual(@intFromEnum(mbedtls.DelayState.running), mbedtls.TimingDelay.getDelayC(&timer));

    fake_clock_ms = 1249;
    try std.testing.expectEqual(mbedtls.DelayState.running, timer.getDelay());

    fake_clock_ms = 1250;
    try std.testing.expectEqual(mbedtls.DelayState.intermediate_passed, timer.getDelay());

    fake_clock_ms = 1999;
    try std.testing.expectEqual(mbedtls.DelayState.intermediate_passed, timer.getDelay());

    fake_clock_ms = 2000;
    try std.testing.expectEqual(mbedtls.DelayState.final_passed, timer.getDelay());

    // fin_ms == 0 cancels the timer
    mbedtls.TimingDelay.setDelayC(&timer, 0, 0);
    try std.testing.expectEqual(mbedtls.DelayState.cancelled, timer.getDelay());
}

test "dtls 1.2 psk + connection id + crl + pk setup within 32 KiB pool" {
    test_pool.init();
    defer test_pool.deinit();
    test_pool.setVerify(.always);

    try mbedtls.psa.init();
    defer mbedtls.psa.deinit();

    const baseline = test_pool.stats();

    {
        var cfg = mbedtls.TlsConfig.init();
        defer cfg.deinit();
        try cfg.defaults(.client, .datagram, .default);
        try cfg.setMaxFragLen(.len_1024);
        cfg.setAuthMode(.optional);
        cfg.setReadTimeout(5000);
        cfg.setMinTlsVersion(.tls1_2);

        const psk_key = [_]u8{ 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10 };
        try cfg.setPsk(&psk_key, "miso2-device-01");

        const psk_suites = [_:0]c_int{
            c.MBEDTLS_TLS_PSK_WITH_AES_128_GCM_SHA256,
            c.MBEDTLS_TLS_PSK_WITH_AES_128_CCM_8,
            c.MBEDTLS_TLS_PSK_WITH_AES_128_CCM,
        };
        cfg.setCiphersuites(&psk_suites);
        try cfg.setCid(8, false);

        var ca = mbedtls.CertificateChain.init();
        defer ca.deinit();
        var crl = mbedtls.Crl.init();
        defer crl.deinit();
        cfg.setCaChainWithCrl(&ca, &crl);

        var pk_ctx = mbedtls.PkContext.init();
        defer pk_ctx.deinit();
        try std.testing.expectEqual(@as(usize, 0), pk_ctx.bitLen());

        var ctx = mbedtls.TlsContext.init();
        defer ctx.deinit();
        try ctx.setup(&cfg);

        var own_cid: [8]u8 = undefined;
        try mbedtls.psa.generateRandom(&own_cid);
        try ctx.setCid(true, &own_cid);

        var timer = mbedtls.TimingDelay.init();
        ctx.setTimer(&timer);
        ctx.setMtu(1472);

        const active = test_pool.stats();
        try std.testing.expect(active.max_used_bytes < 16 * 1024);
        try std.testing.expect(test_pool.verify());
    }

    const after = test_pool.stats();
    try std.testing.expectEqual(baseline.cur_used_bytes, after.cur_used_bytes);
    try std.testing.expect(test_pool.verify());
}
