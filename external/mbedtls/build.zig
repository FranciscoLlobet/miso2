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
const std = @import("std");

fn defineFlag(hdr: *std.Build.Step.ConfigHeader, name: []const u8, enabled: bool) void {
    if (enabled) {
        hdr.addValue(name, void, {});
    }
}

fn definePsaWant(hdr: *std.Build.Step.ConfigHeader, name: []const u8, enabled: bool) void {
    if (enabled) {
        hdr.addValue(name, i64, 1);
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const is_freestanding = target.result.os.tag == .freestanding;

    // =========================================================================
    // Mbed TLS 4.x + TF-PSA-Crypto compile-time configuration options
    // =========================================================================
    const tls_client = b.option(bool, "tls_client", "Enable TLS client support (default: true)") orelse true;
    const tls_server = b.option(bool, "tls_server", "Enable TLS server support (default: false)") orelse false;
    const tls12 = b.option(bool, "tls12", "Enable TLS 1.2 protocol support (default: true)") orelse true;
    const tls13 = b.option(bool, "tls13", "Enable TLS 1.3 protocol support (default: true)") orelse true;
    const dtls = b.option(bool, "dtls", "Enable DTLS 1.2 with Connection ID support (default: true)") orelse true;
    const enable_psk = b.option(bool, "psk", "Enable PSK and ECDHE-PSK key exchanges (default: true)") orelse true;
    const enable_rsa = b.option(bool, "rsa", "Enable RSA signature verification for X.509/TLS (default: true)") orelse true;
    const enable_secp384r1 = b.option(bool, "secp384r1", "Enable secp384r1 curve and SHA-384/512 (default: false)") orelse false;
    const enable_p256m = b.option(bool, "p256m", "Use compact p256-m driver for secp256r1 (default: true)") orelse true;
    const enable_chacha20 = b.option(bool, "chacha20", "Enable ChaCha20-Poly1305 AEAD (default: false)") orelse false;
    const enable_pem = b.option(bool, "pem", "Enable PEM/Base64 certificate and key parsing (default: true)") orelse true;
    const enable_crl = b.option(bool, "crl", "Enable X.509 CRL parsing (default: true)") orelse true;
    const enable_sni = b.option(bool, "sni", "Enable TLS Server Name Indication (default: true)") orelse true;
    const enable_alpn = b.option(bool, "alpn", "Enable TLS ALPN extension (default: true)") orelse true;
    const enable_session_tickets = b.option(bool, "session_tickets", "Enable TLS session tickets (default: false)") orelse false;
    const variable_buffer_length = b.option(bool, "variable_buffer_length", "Dynamically shrink TLS I/O buffers when negotiated (default: true)") orelse true;
    const ssl_in_content_len = b.option(u32, "ssl_in_content_len", "Max TLS incoming record buffer size in bytes (default: 4096)") orelse 4096;
    // Default 1460 matches lwIP TCP_MSS so outgoing records fit in one Ethernet TCP segment.
    const ssl_out_content_len = b.option(u32, "ssl_out_content_len", "Max TLS outgoing record buffer size in bytes (default: 1460)") orelse 1460;
    const psa_key_slot_count = b.option(u32, "psa_key_slot_count", "Static PSA crypto key slot count (default: 16)") orelse 16;
    const enable_threading = b.option(bool, "threading", "Enable thread safety via MBEDTLS_THREADING_ALT (default: true on freestanding)") orelse is_freestanding;
    const enable_memory_pool = b.option(bool, "memory_pool", "Enable static buffer memory pool allocator (default: true)") orelse true;
    const memory_debug = b.option(bool, "memory_debug", "Enable buffer allocator peak/current usage telemetry (default: true on host, false on freestanding)") orelse !is_freestanding;
    const enable_error_strings = b.option(bool, "error_strings", "Enable mbedtls_strerror() string table (default: false)") orelse false;
    const enable_debug = b.option(bool, "debug", "Enable TLS runtime debug logging (default: false)") orelse false;

    if (!tls12 and !tls13) {
        @panic("mbedtls: at least one of -Dtls12 or -Dtls13 must be enabled");
    }
    if (!tls_client and !tls_server) {
        @panic("mbedtls: at least one of -Dtls_client or -Dtls_server must be enabled");
    }
    if (ssl_in_content_len < 512 or ssl_in_content_len > 16384) {
        @panic("mbedtls: ssl_in_content_len must be in 512..16384");
    }
    if (ssl_out_content_len < 512 or ssl_out_content_len > 16384) {
        @panic("mbedtls: ssl_out_content_len must be in 512..16384");
    }

    // Use p256-m driver when requested and only P-256 is enabled (for minimal ROM/RAM).
    const use_p256m = enable_p256m and !enable_secp384r1;
    // MPI max size: 512 bytes (4096-bit RSA) if RSA is enabled, else 48 bytes (up to 384-bit ECC).
    const mpi_max_size: i64 = if (enable_rsa) 512 else 48;

    // =========================================================================
    // Generated configuration headers (TF-PSA-Crypto + Mbed TLS)
    // =========================================================================
    const crypto_cfg_header = b.addConfigHeader(.{
        .style = .blank,
        .include_path = "tf_psa_crypto_miso_config.h",
    }, .{
        .TF_PSA_CRYPTO_CONFIG_VERSION = @as(i64, 0x01000000),
        .MBEDTLS_PSA_KEY_SLOT_COUNT = @as(i64, psa_key_slot_count),
        .MBEDTLS_MPI_MAX_SIZE = mpi_max_size,
    });

    // Core PSA Crypto + Platform
    defineFlag(crypto_cfg_header, "MBEDTLS_PSA_CRYPTO_C", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_PLATFORM_C", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_PLATFORM_MEMORY", true);
    // On freestanding, forbid Mbed TLS from referencing libc calloc/free/malloc/time directly;
    // all dynamic memory goes through StaticMemoryPool (MBEDTLS_MEMORY_BUFFER_ALLOC_C).
    defineFlag(crypto_cfg_header, "MBEDTLS_PLATFORM_NO_STD_FUNCTIONS", is_freestanding);
    if (is_freestanding) {
        crypto_cfg_header.addValues(.{
            .MBEDTLS_PLATFORM_STD_MEM_HDR = "stdio.h",
            .MBEDTLS_PLATFORM_SNPRINTF_MACRO = .snprintf,
            .MBEDTLS_PLATFORM_VSNPRINTF_MACRO = .vsnprintf,
        });
    }
    defineFlag(crypto_cfg_header, "MBEDTLS_MEMORY_BUFFER_ALLOC_C", enable_memory_pool);
    defineFlag(crypto_cfg_header, "MBEDTLS_MEMORY_DEBUG", enable_memory_pool and memory_debug);
    defineFlag(crypto_cfg_header, "MBEDTLS_HAVE_ASM", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_HAVE_TIME", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_HAVE_TIME_DATE", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_PLATFORM_TIME_ALT", is_freestanding);
    defineFlag(crypto_cfg_header, "MBEDTLS_PLATFORM_MS_TIME_ALT", is_freestanding);

    // Entropy: freestanding uses board-supplied mbedtls_platform_get_entropy();
    // host uses built-in OS entropy (/dev/urandom, getrandom).
    defineFlag(crypto_cfg_header, "MBEDTLS_PSA_DRIVER_GET_ENTROPY", is_freestanding);
    defineFlag(crypto_cfg_header, "MBEDTLS_PSA_BUILTIN_GET_ENTROPY", !is_freestanding);

    // Threading: consumer injects threading_alt.h and calls mbedtls_threading_set_alt()
    defineFlag(crypto_cfg_header, "MBEDTLS_THREADING_C", enable_threading);
    defineFlag(crypto_cfg_header, "MBEDTLS_THREADING_ALT", enable_threading);

    // Minimal allocation & ROM/RAM trade-offs for Cortex-M4
    defineFlag(crypto_cfg_header, "MBEDTLS_AES_ROM_TABLES", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_SHA256_SMALLER", true);
    if (!use_p256m) {
        crypto_cfg_header.addValue("MBEDTLS_ECP_WINDOW_SIZE", i64, 2);
        crypto_cfg_header.addValue("MBEDTLS_ECP_FIXED_POINT_OPTIM", i64, 0);
        defineFlag(crypto_cfg_header, "MBEDTLS_ECP_NIST_OPTIM", true);
    }
    defineFlag(crypto_cfg_header, "MBEDTLS_PSA_P256M_DRIVER_ENABLED", use_p256m);
    defineFlag(crypto_cfg_header, "MBEDTLS_RSA_NO_CRT", enable_rsa);

    // Support & parsing modules
    defineFlag(crypto_cfg_header, "MBEDTLS_ASN1_PARSE_C", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_ASN1_WRITE_C", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_CTR_DRBG_C", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_MD_C", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_PK_C", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_PK_PARSE_C", true);
    defineFlag(crypto_cfg_header, "MBEDTLS_BASE64_C", enable_pem);
    defineFlag(crypto_cfg_header, "MBEDTLS_PEM_PARSE_C", enable_pem);

    // PSA algorithms: Hashes, HMAC, KDFs
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_SHA_256", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_SHA_384", enable_secp384r1);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_SHA_512", enable_secp384r1);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_HMAC", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_HKDF", tls13);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_HKDF_EXTRACT", tls13);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_HKDF_EXPAND", tls13);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_TLS12_PRF", tls12);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_TLS12_PSK_TO_MS", tls12);

    // PSA algorithms: Symmetric AEAD (AES-GCM + AES-CCM, optional ChaCha20-Poly1305)
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_AES", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_GCM", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_CCM", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_CHACHA20", enable_chacha20);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_CHACHA20_POLY1305", enable_chacha20);

    // PSA algorithms: ECC (P-256 via p256-m or builtin, optional P-384)
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_ECDH", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_ECDSA", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ECC_SECP_R1_256", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ECC_SECP_R1_384", enable_secp384r1);
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_ECC_PUBLIC_KEY", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_ECC_KEY_PAIR_BASIC", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_ECC_KEY_PAIR_IMPORT", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_ECC_KEY_PAIR_EXPORT", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_ECC_KEY_PAIR_GENERATE", true);

    // PSA algorithms: RSA verification (PKCS#1 v1.5 + PSS for TLS 1.2/1.3)
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_RSA_PUBLIC_KEY", enable_rsa);
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_RSA_KEY_PAIR_BASIC", enable_rsa);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_RSA_PKCS1V15_SIGN", enable_rsa);
    definePsaWant(crypto_cfg_header, "PSA_WANT_ALG_RSA_PSS", enable_rsa);

    // PSA key types needed by KDFs/TLS
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_DERIVE", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_RAW_DATA", true);
    definePsaWant(crypto_cfg_header, "PSA_WANT_KEY_TYPE_HMAC", true);

    const mbedtls_cfg_header = b.addConfigHeader(.{
        .style = .blank,
        .include_path = "mbedtls_miso_config.h",
    }, .{
        .MBEDTLS_CONFIG_VERSION = @as(i64, 0x04000000),
        .MBEDTLS_SSL_IN_CONTENT_LEN = @as(i64, ssl_in_content_len),
        .MBEDTLS_SSL_OUT_CONTENT_LEN = @as(i64, ssl_out_content_len),
    });

    // TLS / X.509 core modules
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_TLS_C", true);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_CLI_C", tls_client);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_SRV_C", tls_server);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_X509_USE_C", true);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_X509_CRT_PARSE_C", true);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_X509_CRL_PARSE_C", enable_crl);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_X509_RSASSA_PSS_SUPPORT", enable_rsa);

    // Protocol versions (TLS 1.2, TLS 1.3, DTLS 1.2 + Connection ID)
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_PROTO_TLS1_2", tls12);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_PROTO_TLS1_3", tls13);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_TLS1_3_COMPATIBILITY_MODE", tls13);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_TLS1_3_KEY_EXCHANGE_MODE_EPHEMERAL_ENABLED", tls13);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_TLS1_3_KEY_EXCHANGE_MODE_PSK_ENABLED", tls13 and enable_psk);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_TLS1_3_KEY_EXCHANGE_MODE_PSK_EPHEMERAL_ENABLED", tls13 and enable_psk);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_PROTO_DTLS", dtls and tls12);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_DTLS_ANTI_REPLAY", dtls and tls12);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_DTLS_CONNECTION_ID", dtls and tls12);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_DTLS_CLIENT_PORT_REUSE", dtls and tls12 and tls_server);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_DTLS_HELLO_VERIFY", dtls and tls12 and tls_server);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_ALL_ALERT_MESSAGES", true);

    // Key exchanges (TLS 1.2 / DTLS 1.2)
    defineFlag(mbedtls_cfg_header, "MBEDTLS_KEY_EXCHANGE_PSK_ENABLED", tls12 and enable_psk);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_KEY_EXCHANGE_ECDHE_PSK_ENABLED", tls12 and enable_psk);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_KEY_EXCHANGE_ECDHE_ECDSA_ENABLED", tls12);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_KEY_EXCHANGE_ECDHE_RSA_ENABLED", tls12 and enable_rsa);

    // Extensions & memory footprint controls
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_SERVER_NAME_INDICATION", enable_sni);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_ALPN", enable_alpn);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_MAX_FRAGMENT_LENGTH", true);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_VARIABLE_BUFFER_LENGTH", variable_buffer_length);
    // Required by Mbed TLS 4.x when TLS 1.3 is enabled; omit for TLS 1.2-only builds to save RAM.
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_KEEP_PEER_CERTIFICATE", tls13);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_SSL_SESSION_TICKETS", enable_session_tickets);

    // Version & diagnostics
    defineFlag(mbedtls_cfg_header, "MBEDTLS_VERSION_C", true);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_ERROR_C", enable_error_strings);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_ERROR_STRERROR_DUMMY", !enable_error_strings);
    defineFlag(mbedtls_cfg_header, "MBEDTLS_DEBUG_C", enable_debug);

    // =========================================================================
    // Static C Library (libmbedtls.a — bundles TF-PSA-Crypto, X.509, and TLS)
    // =========================================================================
    const lib = b.addLibrary(.{
        .name = "mbedtls",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = !is_freestanding,
        }),
    });

    // C flags tuned for Cortex-M4 minimal footprint and clean freestanding builds.
    const c_flags: []const []const u8 = &.{
        "-std=c99",
        "-O2",
        "-ffunction-sections",
        "-fdata-sections",
        "-fno-common",
        "-fno-sanitize=undefined",
        "-DMBEDTLS_CONFIG_FILE=\"mbedtls_miso_config.h\"",
        "-DTF_PSA_CRYPTO_CONFIG_FILE=\"tf_psa_crypto_miso_config.h\"",
    };

    // --- TF-PSA-Crypto core ---
    lib.root_module.addCSourceFiles(.{
        .root = b.path("mbedtls/tf-psa-crypto/core"),
        .files = &.{
            "psa_crypto.c",
            "psa_crypto_client.c",
            "psa_crypto_random.c",
            "psa_crypto_slot_management.c",
            "psa_crypto_storage.c",
            "psa_its_file.c",
            "psa_util.c",
            "tf_psa_crypto_config.c",
            "tf_psa_crypto_version.c",
        },
        .flags = c_flags,
    });

    // --- TF-PSA-Crypto generated driver dispatch ---
    lib.root_module.addCSourceFiles(.{
        .root = b.path("generated/tf-psa-crypto"),
        .files = &.{
            "psa_crypto_driver_wrappers_no_static.c",
        },
        .flags = c_flags,
    });

    // --- TF-PSA-Crypto platform & utilities & extras ---
    lib.root_module.addCSourceFiles(.{
        .root = b.path("mbedtls/tf-psa-crypto/platform"),
        .files = &.{
            "memory_buffer_alloc.c",
            "platform.c",
            "platform_util.c",
            "threading.c",
        },
        .flags = c_flags,
    });

    lib.root_module.addCSourceFiles(.{
        .root = b.path("mbedtls/tf-psa-crypto/utilities"),
        .files = &.{
            "asn1parse.c",
            "asn1write.c",
            "base64.c",
            "constant_time.c",
            "oid.c",
            "pem.c",
            "pkcs5.c",
        },
        .flags = c_flags,
    });

    lib.root_module.addCSourceFiles(.{
        .root = b.path("mbedtls/tf-psa-crypto/extras"),
        .files = &.{
            "lmots.c",
            "lms.c",
            "md.c",
            "nist_kw.c",
            "pk.c",
            "pk_ecc.c",
            "pk_rsa.c",
            "pk_wrap.c",
            "pkparse.c",
            "pkwrite.c",
        },
        .flags = c_flags,
    });

    // --- TF-PSA-Crypto drivers: builtin, p256-m, everest ---
    lib.root_module.addCSourceFiles(.{
        .root = b.path("mbedtls/tf-psa-crypto/drivers/builtin/src"),
        .files = &.{
            "aes.c",
            "aesce.c",
            "aesni.c",
            "aria.c",
            "bignum.c",
            "bignum_core.c",
            "bignum_mod.c",
            "bignum_mod_raw.c",
            "block_cipher.c",
            "camellia.c",
            "ccm.c",
            "chacha20.c",
            "chacha20_neon.c",
            "chachapoly.c",
            "cipher.c",
            "cipher_wrap.c",
            "cmac.c",
            "ctr_drbg.c",
            "ecdsa.c",
            "ecjpake.c",
            "ecp.c",
            "ecp_curves.c",
            "entropy.c",
            "entropy_poll.c",
            "gcm.c",
            "hmac_drbg.c",
            "md5.c",
            "poly1305.c",
            "psa_crypto_aead.c",
            "psa_crypto_cipher.c",
            "psa_crypto_ecp.c",
            "psa_crypto_ffdh.c",
            "psa_crypto_hash.c",
            "psa_crypto_mac.c",
            "psa_crypto_pake.c",
            "psa_crypto_rsa.c",
            "psa_crypto_xof.c",
            "psa_util_internal.c",
            "ripemd160.c",
            "rsa.c",
            "rsa_alt_helpers.c",
            "sha1.c",
            "sha256.c",
            "sha3.c",
            "sha512.c",
        },
        .flags = c_flags,
    });

    lib.root_module.addCSourceFiles(.{
        .root = b.path("mbedtls/tf-psa-crypto/drivers/p256-m"),
        .files = &.{
            "p256-m_driver_entrypoints.c",
            "p256-m/p256-m.c",
        },
        .flags = c_flags,
    });

    lib.root_module.addCSourceFiles(.{
        .root = b.path("mbedtls/tf-psa-crypto/drivers/everest/library"),
        .files = &.{
            "x25519.c",
            "Hacl_Curve25519_joined.c",
        },
        .flags = c_flags,
    });

    // --- Mbed TLS X.509 & TLS library ---
    lib.root_module.addCSourceFiles(.{
        .root = b.path("mbedtls/library"),
        .files = &.{
            "debug.c",
            "mbedtls_config.c",
            "mps_reader.c",
            "mps_trace.c",
            "pkcs7.c",
            "ssl_cache.c",
            "ssl_ciphersuites.c",
            "ssl_client.c",
            "ssl_cookie.c",
            "ssl_msg.c",
            "ssl_ticket.c",
            "ssl_tls.c",
            "ssl_tls12_client.c",
            "ssl_tls12_server.c",
            "ssl_tls13_client.c",
            "ssl_tls13_generic.c",
            "ssl_tls13_keys.c",
            "ssl_tls13_server.c",
            "timing.c",
            "version.c",
            "x509.c",
            "x509_create.c",
            "x509_crl.c",
            "x509_crt.c",
            "x509_csr.c",
            "x509_oid.c",
            "x509write.c",
            "x509write_crt.c",
            "x509write_csr.c",
        },
        .flags = c_flags,
    });

    lib.root_module.addCSourceFiles(.{
        .root = b.path("generated/mbedtls"),
        .files = &.{
            "error.c",
            "ssl_debug_helpers_generated.c",
            "version_features.c",
        },
        .flags = c_flags,
    });

    // --- Include paths for C compilation ---
    lib.root_module.addConfigHeader(crypto_cfg_header);
    lib.root_module.addConfigHeader(mbedtls_cfg_header);
    lib.root_module.addIncludePath(b.path("mbedtls/include"));
    lib.root_module.addIncludePath(b.path("mbedtls/library"));
    lib.root_module.addIncludePath(b.path("generated/mbedtls"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/include"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/core"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/dispatch"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/extras"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/platform"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/utilities"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/drivers/builtin/include"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/drivers/builtin/src"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/drivers/p256-m"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/drivers/p256-m/p256-m"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/drivers/everest/include"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/drivers/everest/include/tf-psa-crypto/private/everest"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/drivers/everest/include/tf-psa-crypto/private/everest/kremlib"));
    lib.root_module.addIncludePath(b.path("mbedtls/tf-psa-crypto/drivers/pqcp/include"));
    lib.root_module.addIncludePath(b.path("generated/tf-psa-crypto"));
    if (is_freestanding) {
        lib.root_module.addIncludePath(b.path("../picolibc/include"));
    }

    // Export public headers for C/Zig consumers under `mbedtls/include/`.
    lib.installHeader(crypto_cfg_header.getOutputFile(), "mbedtls/include/tf_psa_crypto_miso_config.h");
    lib.installHeader(mbedtls_cfg_header.getOutputFile(), "mbedtls/include/mbedtls_miso_config.h");
    lib.installHeadersDirectory(
        b.path("mbedtls/include"),
        "mbedtls/include",
        .{ .include_extensions = &.{".h"} },
    );
    lib.installHeadersDirectory(
        b.path("mbedtls/tf-psa-crypto/include"),
        "mbedtls/include",
        .{ .include_extensions = &.{".h"} },
    );
    lib.installHeadersDirectory(
        b.path("mbedtls/tf-psa-crypto/drivers/builtin/include"),
        "mbedtls/include",
        .{ .include_extensions = &.{".h"} },
    );

    b.installArtifact(lib);

    // =========================================================================
    // Zig Module ("mbedtls")
    // =========================================================================
    const mod = b.addModule("mbedtls", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = !is_freestanding,
    });
    mod.addCMacro("MBEDTLS_CONFIG_FILE", "\"mbedtls_miso_config.h\"");
    mod.addCMacro("TF_PSA_CRYPTO_CONFIG_FILE", "\"tf_psa_crypto_miso_config.h\"");
    mod.addConfigHeader(crypto_cfg_header);
    mod.addConfigHeader(mbedtls_cfg_header);
    mod.addIncludePath(b.path("src"));
    mod.addIncludePath(b.path("mbedtls/include"));
    mod.addIncludePath(b.path("mbedtls/tf-psa-crypto/include"));
    mod.addIncludePath(b.path("mbedtls/tf-psa-crypto/drivers/builtin/include"));
    if (is_freestanding) {
        mod.addIncludePath(b.path("../picolibc/include"));
    }
    mod.linkLibrary(lib);

    // =========================================================================
    // Host Unit Tests
    // =========================================================================
    const test_mod = b.addModule("mbedtls_tests", .{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = !is_freestanding,
        .imports = &.{
            .{ .name = "mbedtls", .module = mod },
        },
    });
    const mod_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const test_step = b.step("test", "Run Mbed TLS Zig package host unit tests");
    test_step.dependOn(&run_mod_tests.step);
}
