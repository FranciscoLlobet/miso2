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

//! First-level Zig facade over Mbed TLS 4.x + TF-PSA-Crypto (`external/mbedtls/mbedtls`).
//!
//! Structured after `external/flashdb`, `external/cmsis-rtx`, and `external/picohttpparser`:
//! RTOS-agnostic, static-memory-pool backed, error-mapped wrappers over PSA Crypto,
//! X.509 certificate parsing, and TLS 1.2 / 1.3 client sessions.

pub const core = @import("core.zig");
pub const c = core.c;
pub const memory_pool = @import("memory_pool.zig");
pub const platform = @import("platform.zig");
pub const psa = @import("psa.zig");
pub const base64 = @import("base64.zig");
pub const pk = @import("pk.zig");
pub const timing = @import("timing.zig");
pub const x509 = @import("x509.zig");
pub const tls = @import("tls.zig");

// Core re-exports
pub const mbedtlsError = core.mbedtlsError;
pub const Error = core.Error;
pub const mapErr = core.mapErr;
pub const mapPsaErr = core.mapPsaErr;
pub const formatError = core.formatError;
pub const zeroize = core.zeroize;
pub const version_string = core.version_string;
pub const version_number = core.version_number;
pub const crypto_version_string = core.crypto_version_string;
pub const ssl_in_content_len = core.ssl_in_content_len;
pub const ssl_out_content_len = core.ssl_out_content_len;
pub const has_memory_buffer_alloc = core.has_memory_buffer_alloc;
pub const has_memory_debug = core.has_memory_debug;
pub const has_threading_alt = core.has_threading_alt;
pub const has_platform_time_alt = core.has_platform_time_alt;

// Memory pool re-exports
pub const StaticMemoryPool = memory_pool.StaticMemoryPool;
pub const MemoryPoolStats = memory_pool.Stats;
pub const MemoryVerifyMode = memory_pool.VerifyMode;

// Platform re-exports
pub const CallocFn = platform.CallocFn;
pub const FreeFn = platform.FreeFn;
pub const TimeFn = platform.TimeFn;
pub const ThreadingAlt = platform.ThreadingAlt;
pub const HardwareEntropyFn = platform.HardwareEntropyFn;

// Crypto, Base64, PK, Timing, X.509 & TLS re-exports
pub const Sha256 = psa.Sha256;
pub const base64Encode = base64.encode;
pub const base64Decode = base64.decode;
pub const base64DecodeZ = base64.decodeZ;
pub const PkContext = pk.PkContext;
pub const TimingDelay = timing.TimingDelay;
pub const DelayState = timing.DelayState;
pub const CertificateChain = x509.CertificateChain;
pub const Crl = x509.Crl;
pub const TlsConfig = tls.Config;
pub const TlsContext = tls.Context;
pub const TlsEndpoint = tls.Endpoint;
pub const TlsTransport = tls.Transport;
pub const TlsPreset = tls.Preset;
pub const TlsAuthMode = tls.AuthMode;
pub const TlsMaxFragLen = tls.MaxFragLen;
pub const TlsProtocolVersion = tls.ProtocolVersion;
