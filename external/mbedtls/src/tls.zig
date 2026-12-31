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

//! First-level Zig facade over Mbed TLS 4.x SSL/TLS configuration and session context.
//!
//! Designed for lwIP or custom transport callbacks passed via `setBio()` with
//! zero implicit OS socket assumptions.

const std = @import("std");
const core = @import("core.zig");
const pk = @import("pk.zig");
const timing = @import("timing.zig");
const x509 = @import("x509.zig");
const c = core.c;

pub const Error = core.mbedtlsError;

/// TLS endpoint role.
pub const Endpoint = enum(c_int) {
    client = c.MBEDTLS_SSL_IS_CLIENT,
    server = c.MBEDTLS_SSL_IS_SERVER,
};

/// Underlying transport framing.
pub const Transport = enum(c_int) {
    stream = c.MBEDTLS_SSL_TRANSPORT_STREAM,
    datagram = c.MBEDTLS_SSL_TRANSPORT_DATAGRAM,
};

/// Built-in Mbed TLS security preset.
pub const Preset = enum(c_int) {
    default = c.MBEDTLS_SSL_PRESET_DEFAULT,
    suiteb = c.MBEDTLS_SSL_PRESET_SUITEB,
};

/// Peer certificate verification mode.
pub const AuthMode = enum(c_int) {
    none = c.MBEDTLS_SSL_VERIFY_NONE,
    optional = c.MBEDTLS_SSL_VERIFY_OPTIONAL,
    required = c.MBEDTLS_SSL_VERIFY_REQUIRED,
};

/// TLS Max Fragment Length (RFC 6066) negotiation option to minimize buffer RAM.
pub const MaxFragLen = enum(u8) {
    none = c.MBEDTLS_SSL_MAX_FRAG_LEN_NONE,
    len_512 = c.MBEDTLS_SSL_MAX_FRAG_LEN_512,
    len_1024 = c.MBEDTLS_SSL_MAX_FRAG_LEN_1024,
    len_2048 = c.MBEDTLS_SSL_MAX_FRAG_LEN_2048,
    len_4096 = c.MBEDTLS_SSL_MAX_FRAG_LEN_4096,
};

/// TLS protocol version enumeration (`mbedtls_ssl_protocol_version`).
pub const ProtocolVersion = enum(c.mbedtls_ssl_protocol_version) {
    tls1_2 = c.MBEDTLS_SSL_VERSION_TLS1_2,
    tls1_3 = c.MBEDTLS_SSL_VERSION_TLS1_3,
};

/// DTLS Connection ID maximum lengths (RFC 9146).
pub const has_dtls: bool = @hasDecl(c, "MBEDTLS_SSL_PROTO_DTLS");
pub const has_dtls_cid: bool = @hasDecl(c, "MBEDTLS_SSL_DTLS_CONNECTION_ID");
pub const cid_in_len_max: usize = if (has_dtls_cid) c.MBEDTLS_SSL_CID_IN_LEN_MAX else 0;
pub const cid_out_len_max: usize = if (has_dtls_cid) c.MBEDTLS_SSL_CID_OUT_LEN_MAX else 0;

/// BIO callback function pointer types matching Mbed TLS C ABI.
pub const SendFn = *const fn (?*anyopaque, [*c]const u8, usize) callconv(.c) c_int;
pub const RecvFn = *const fn (?*anyopaque, [*c]u8, usize) callconv(.c) c_int;
pub const RecvTimeoutFn = *const fn (?*anyopaque, [*c]u8, usize, u32) callconv(.c) c_int;

/// Shared TLS configuration (`mbedtls_ssl_config`).
/// One `Config` can be shared safely across multiple `Context` sessions.
pub const Config = struct {
    raw: c.mbedtls_ssl_config = std.mem.zeroes(c.mbedtls_ssl_config),

    pub fn init() Config {
        var cfg = Config{};
        c.mbedtls_ssl_config_init(&cfg.raw);
        return cfg;
    }

    pub fn deinit(self: *Config) void {
        c.mbedtls_ssl_config_free(&self.raw);
    }

    /// Populate defaults for the given endpoint, transport, and preset.
    pub fn defaults(self: *Config, endpoint: Endpoint, transport: Transport, preset: Preset) Error!void {
        try core.mapErr(c.mbedtls_ssl_config_defaults(
            &self.raw,
            @intFromEnum(endpoint),
            @intFromEnum(transport),
            @intFromEnum(preset),
        ));
    }

    /// Set peer certificate authentication mode.
    pub fn setAuthMode(self: *Config, mode: AuthMode) void {
        c.mbedtls_ssl_conf_authmode(&self.raw, @intFromEnum(mode));
    }

    /// Attach trusted CA certificate chain (caller retains ownership for the lifetime of `Config`).
    pub fn setCaChain(self: *Config, ca_chain: *x509.CertificateChain) void {
        c.mbedtls_ssl_conf_ca_chain(&self.raw, &ca_chain.raw, null);
    }

    /// Attach trusted CA certificate chain alongside an optional CRL (for mutual/EC certificate mode).
    pub fn setCaChainWithCrl(self: *Config, ca_chain: *x509.CertificateChain, crl: ?*x509.Crl) void {
        if (comptime @hasDecl(c, "MBEDTLS_X509_CRL_PARSE_C")) {
            c.mbedtls_ssl_conf_ca_chain(&self.raw, &ca_chain.raw, if (crl) |p| &p.raw else null);
        } else {
            c.mbedtls_ssl_conf_ca_chain(&self.raw, &ca_chain.raw, null);
        }
    }

    /// Attach own client/server certificate chain and private key (for mutual TLS).
    pub fn setOwnCert(self: *Config, own_cert: *x509.CertificateChain, own_key: *pk.PkContext) Error!void {
        try core.mapErr(c.mbedtls_ssl_conf_own_cert(&self.raw, &own_cert.raw, &own_key.raw));
    }

    /// Configure a Pre-Shared Key (PSK) and identity for TLS/DTLS PSK or ECDHE-PSK modes.
    pub fn setPsk(self: *Config, psk: []const u8, identity: []const u8) Error!void {
        if (psk.len == 0 or identity.len == 0) return Error.bad_input_data;
        try core.mapErr(c.mbedtls_ssl_conf_psk(&self.raw, psk.ptr, psk.len, identity.ptr, identity.len));
    }

    /// Restrict allowed TLS ciphersuites (`0`-terminated array of `MBEDTLS_TLS_*` IDs).
    pub fn setCiphersuites(self: *Config, ciphersuites: [*:0]const c_int) void {
        c.mbedtls_ssl_conf_ciphersuites(&self.raw, ciphersuites);
    }

    /// Restrict supported named groups (`MBEDTLS_SSL_IANA_TLS_GROUP_NONE`-terminated `u16` array).
    pub fn setGroups(self: *Config, groups: [*]const u16) void {
        c.mbedtls_ssl_conf_groups(&self.raw, groups);
    }

    /// Restrict supported signature algorithms (`MBEDTLS_TLS1_3_SIG_NONE`-terminated `u16` array).
    pub fn setSigAlgs(self: *Config, sig_algs: [*]const u16) void {
        c.mbedtls_ssl_conf_sig_algs(&self.raw, sig_algs);
    }

    /// Set minimum accepted TLS/DTLS protocol version.
    pub fn setMinTlsVersion(self: *Config, version: ProtocolVersion) void {
        c.mbedtls_ssl_conf_min_tls_version(&self.raw, @intFromEnum(version));
    }

    /// Set maximum accepted TLS/DTLS protocol version.
    pub fn setMaxTlsVersion(self: *Config, version: ProtocolVersion) void {
        c.mbedtls_ssl_conf_max_tls_version(&self.raw, @intFromEnum(version));
    }

    /// Configure DTLS Connection ID (CID) incoming length and unexpected-CID policy.
    pub fn setCid(self: *Config, cid_len: usize, ignore_other_cids: bool) Error!void {
        if (comptime !has_dtls_cid) return Error.feature_unavailable;
        const policy: c_int = if (ignore_other_cids)
            c.MBEDTLS_SSL_UNEXPECTED_CID_IGNORE
        else
            c.MBEDTLS_SSL_UNEXPECTED_CID_FAIL;
        try core.mapErr(c.mbedtls_ssl_conf_cid(&self.raw, cid_len, policy));
    }

    /// Set read timeout in milliseconds (used when a `RecvTimeoutFn` BIO callback is attached).
    pub fn setReadTimeout(self: *Config, timeout_ms: u32) void {
        c.mbedtls_ssl_conf_read_timeout(&self.raw, timeout_ms);
    }

    /// Negotiate RFC 6066 maximum fragment length to reduce peer record sizes.
    pub fn setMaxFragLen(self: *Config, mfl: MaxFragLen) Error!void {
        try core.mapErr(c.mbedtls_ssl_conf_max_frag_len(&self.raw, @intFromEnum(mfl)));
    }

    /// Configure ALPN protocol list (NULL-terminated array of C strings).
    pub fn setAlpnProtocols(self: *Config, protos: [*:null]const ?[*:0]const u8) Error!void {
        if (comptime !@hasDecl(c, "MBEDTLS_SSL_ALPN")) {
            return Error.feature_unavailable;
        }
        try core.mapErr(c.mbedtls_ssl_conf_alpn_protocols(&self.raw, @ptrCast(protos)));
    }
};

/// Active TLS connection context (`mbedtls_ssl_context`).
pub const Context = struct {
    raw: c.mbedtls_ssl_context = std.mem.zeroes(c.mbedtls_ssl_context),

    pub fn init() Context {
        var ctx = Context{};
        c.mbedtls_ssl_init(&ctx.raw);
        return ctx;
    }

    pub fn deinit(self: *Context) void {
        c.mbedtls_ssl_free(&self.raw);
    }

    /// Bind this context to a `Config` and allocate per-session buffers from the memory pool.
    pub fn setup(self: *Context, conf: *const Config) Error!void {
        try core.mapErr(c.mbedtls_ssl_setup(&self.raw, &conf.raw));
    }

    /// Reset an existing session so it can be reused for a new connection without reallocating.
    pub fn sessionReset(self: *Context) Error!void {
        try core.mapErr(c.mbedtls_ssl_session_reset(&self.raw));
    }

    /// Set expected peer hostname (used for SNI extension and certificate CN/SAN verification).
    pub fn setHostname(self: *Context, hostname: [:0]const u8) Error!void {
        try core.mapErr(c.mbedtls_ssl_set_hostname(&self.raw, hostname.ptr));
    }

    /// Attach underlying transport BIO callbacks (e.g. lwIP socket send/recv wrappers).
    pub fn setBio(
        self: *Context,
        bio_ctx: ?*anyopaque,
        send_fn: SendFn,
        recv_fn: ?RecvFn,
        recv_timeout_fn: ?RecvTimeoutFn,
    ) void {
        c.mbedtls_ssl_set_bio(&self.raw, bio_ctx, send_fn, recv_fn, recv_timeout_fn);
    }

    /// Attach a zero-allocation `TimingDelay` timer callback (required for DTLS retransmissions).
    pub fn setTimer(self: *Context, delay: *timing.TimingDelay) void {
        c.mbedtls_ssl_set_timer_cb(&self.raw, delay, timing.TimingDelay.setDelayC, timing.TimingDelay.getDelayC);
    }

    /// Set the DTLS path MTU in bytes (e.g. 1472 for Ethernet IPv4/UDP).
    pub fn setMtu(self: *Context, mtu: u16) void {
        if (comptime has_dtls) {
            c.mbedtls_ssl_set_mtu(&self.raw, mtu);
        }
    }

    /// Enable or disable DTLS Connection ID (CID) on this session.
    pub fn setCid(self: *Context, enabled: bool, own_cid: []const u8) Error!void {
        if (comptime !has_dtls_cid) return Error.feature_unavailable;
        const flag: c_int = if (enabled) c.MBEDTLS_SSL_CID_ENABLED else c.MBEDTLS_SSL_CID_DISABLED;
        const ptr: [*c]const u8 = if (own_cid.len == 0) null else own_cid.ptr;
        try core.mapErr(c.mbedtls_ssl_set_cid(&self.raw, flag, ptr, own_cid.len));
    }

    /// Query the peer's negotiated DTLS Connection ID (returns `null` if disabled).
    pub fn getPeerCid(self: *Context, out_buf: *[cid_out_len_max]u8) Error!?[]u8 {
        if (comptime !has_dtls_cid) return Error.feature_unavailable;
        var enabled: c_int = c.MBEDTLS_SSL_CID_DISABLED;
        var peer_len: usize = 0;
        try core.mapErr(c.mbedtls_ssl_get_peer_cid(&self.raw, &enabled, out_buf, &peer_len));
        if (enabled == c.MBEDTLS_SSL_CID_DISABLED) return null;
        return out_buf[0..peer_len];
    }

    /// Perform (or resume) the TLS handshake. Returns `error.want_read` / `error.want_write`
    /// on non-blocking transports.
    pub fn handshake(self: *Context) Error!void {
        try core.mapErr(c.mbedtls_ssl_handshake(&self.raw));
    }

    /// Read decrypted application data into `buf`. Returns slice of bytes read, or empty on EOF.
    pub fn read(self: *Context, buf: []u8) Error![]u8 {
        if (buf.len == 0) return buf[0..0];
        const rc = c.mbedtls_ssl_read(&self.raw, buf.ptr, buf.len);
        if (rc < 0) return core.mapErr(rc);
        return buf[0..@intCast(rc)];
    }

    /// Encrypt and transmit `data`. Returns the number of plaintext bytes written.
    pub fn write(self: *Context, data: []const u8) Error!usize {
        if (data.len == 0) return 0;
        const rc = c.mbedtls_ssl_write(&self.raw, data.ptr, data.len);
        if (rc < 0) return core.mapErr(rc);
        return @intCast(rc);
    }

    /// Send a TLS `close_notify` alert to cleanly close the session.
    pub fn closeNotify(self: *Context) Error!void {
        try core.mapErr(c.mbedtls_ssl_close_notify(&self.raw));
    }

    /// Return the bitmask of X.509 verification flags (`0` means verification succeeded).
    pub fn getVerifyResult(self: *const Context) u32 {
        return c.mbedtls_ssl_get_verify_result(&self.raw);
    }

    /// Return the negotiated protocol version string (e.g. `"TLSv1.3"`).
    pub fn getVersion(self: *const Context) []const u8 {
        const ptr = c.mbedtls_ssl_get_version(&self.raw);
        return if (ptr == null) "" else std.mem.span(ptr);
    }

    /// Return the negotiated ciphersuite name.
    pub fn getCiphersuite(self: *const Context) []const u8 {
        const ptr = c.mbedtls_ssl_get_ciphersuite(&self.raw);
        return if (ptr == null) "" else std.mem.span(ptr);
    }

    /// Return the number of decrypted bytes buffered internally and ready to read immediately.
    pub fn getBytesAvail(self: *const Context) usize {
        return c.mbedtls_ssl_get_bytes_avail(&self.raw);
    }
};
