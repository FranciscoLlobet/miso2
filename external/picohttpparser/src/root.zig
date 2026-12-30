//! Allocation-free, RTOS-agnostic Zig wrapper over `picohttpparser`.
//!
//! Derived from the Miso HTTP wrapper (`efm32-freertos-zig/src/http.zig`) and
//! updated for Zig 0.16. All parsing routines operate strictly on caller-owned
//! buffers and return slices borrowing those buffers.

const std = @import("std");

pub const c = @import("c.zig").c;

pub const Header = c.phr_header;
pub const ChunkedDecoderRaw = c.phr_chunked_decoder;

/// Protocol and parser error set.
pub const ParseError = error{
    /// More input bytes are required before parsing can complete (`-2`).
    incomplete,
    /// Malformed HTTP syntax rejected by `picohttpparser` (`-1`).
    parse_failed,
    /// Generic header value parse failure.
    parse_error,
    /// Malformed `Content-Range` header value.
    range_response_parse_error,
    /// Malformed `Content-Length` header value.
    invalid_content_length,
};

/// Return the header name as a Zig slice (empty slice for obs-fold continuation
/// lines where `header.name == null`).
pub inline fn headerName(header: Header) []const u8 {
    if (header.name == null or header.name_len == 0) return &.{};
    return header.name[0..header.name_len];
}

/// Return the header value as a Zig slice.
pub inline fn headerValue(header: Header) []const u8 {
    if (header.value == null or header.value_len == 0) return &.{};
    return header.value[0..header.value_len];
}

/// Result returned by `parseResponse`.
pub const ResponseParseResult = struct {
    /// Total header bytes consumed from the input buffer (start offset of body).
    bytes_consumed: usize,
    /// HTTP/1.x minor version (`0` or `1`).
    minor_version: u8,
    /// Numeric HTTP status code (e.g. `200`, `206`, `404`).
    status: u16,
    /// Reason phrase slice borrowing the input buffer.
    message: []const u8,
    /// Parsed header entries slice borrowing `headers_buf`.
    headers: []const Header,
    /// Any trailing body bytes already present in the input buffer.
    payload: []const u8,
};

/// Parse an HTTP/1.x response from `buf`.
///
/// For incremental parsing across multiple socket reads, pass the full
/// accumulated buffer `buf[0..total_len]` with `prev_len` set to the length
/// already inspected on the previous call (`0` on the first call).
pub fn parseResponse(
    buf: []const u8,
    headers_buf: []Header,
    prev_len: usize,
) ParseError!ResponseParseResult {
    var minor_version: c_int = 0;
    var status: c_int = 0;
    var msg: [*c]const u8 = null;
    var msg_len: usize = 0;
    var num_headers: usize = headers_buf.len;

    const pret = c.phr_parse_response(
        buf.ptr,
        buf.len,
        &minor_version,
        &status,
        &msg,
        &msg_len,
        headers_buf.ptr,
        &num_headers,
        prev_len,
    );

    if (pret == -2) return ParseError.incomplete;
    if (pret < 0) return ParseError.parse_failed;

    const consumed: usize = @intCast(pret);
    const message: []const u8 = if (msg != null and msg_len > 0) msg[0..msg_len] else &.{};

    return .{
        .bytes_consumed = consumed,
        .minor_version = @intCast(minor_version),
        .status = @intCast(status),
        .message = message,
        .headers = headers_buf[0..num_headers],
        .payload = buf[consumed..],
    };
}

/// Result returned by `parseRequest`.
pub const RequestParseResult = struct {
    /// Total header bytes consumed from the input buffer (start offset of body).
    bytes_consumed: usize,
    /// HTTP method slice (e.g. `"GET"`, `"POST"`).
    method: []const u8,
    /// Request target path slice (e.g. `"/firmware.bin"`).
    path: []const u8,
    /// HTTP/1.x minor version (`0` or `1`).
    minor_version: u8,
    /// Parsed header entries slice borrowing `headers_buf`.
    headers: []const Header,
    /// Any trailing body bytes already present in the input buffer.
    payload: []const u8,
};

/// Parse an HTTP/1.x request from `buf`.
pub fn parseRequest(
    buf: []const u8,
    headers_buf: []Header,
    prev_len: usize,
) ParseError!RequestParseResult {
    var method_ptr: [*c]const u8 = null;
    var method_len: usize = 0;
    var path_ptr: [*c]const u8 = null;
    var path_len: usize = 0;
    var minor_version: c_int = 0;
    var num_headers: usize = headers_buf.len;

    const pret = c.phr_parse_request(
        buf.ptr,
        buf.len,
        &method_ptr,
        &method_len,
        &path_ptr,
        &path_len,
        &minor_version,
        headers_buf.ptr,
        &num_headers,
        prev_len,
    );

    if (pret == -2) return ParseError.incomplete;
    if (pret < 0) return ParseError.parse_failed;

    const consumed: usize = @intCast(pret);
    const method: []const u8 = if (method_ptr != null and method_len > 0) method_ptr[0..method_len] else &.{};
    const path: []const u8 = if (path_ptr != null and path_len > 0) path_ptr[0..path_len] else &.{};

    return .{
        .bytes_consumed = consumed,
        .method = method,
        .path = path,
        .minor_version = @intCast(minor_version),
        .headers = headers_buf[0..num_headers],
        .payload = buf[consumed..],
    };
}

/// Result returned by `parseHeaders`.
pub const HeadersParseResult = struct {
    bytes_consumed: usize,
    headers: []const Header,
    remainder: []const u8,
};

/// Parse raw HTTP headers without a status/request line.
pub fn parseHeaders(
    buf: []const u8,
    headers_buf: []Header,
    prev_len: usize,
) ParseError!HeadersParseResult {
    var num_headers: usize = headers_buf.len;
    const pret = c.phr_parse_headers(
        buf.ptr,
        buf.len,
        headers_buf.ptr,
        &num_headers,
        prev_len,
    );

    if (pret == -2) return ParseError.incomplete;
    if (pret < 0) return ParseError.parse_failed;

    const consumed: usize = @intCast(pret);
    return .{
        .bytes_consumed = consumed,
        .headers = headers_buf[0..num_headers],
        .remainder = buf[consumed..],
    };
}

/// Stateful in-place HTTP chunked transfer-encoding decoder.
pub const ChunkedDecoder = struct {
    raw: ChunkedDecoderRaw = std.mem.zeroes(ChunkedDecoderRaw),

    pub const DecodeResult = struct {
        /// Decoded payload slice rewritten in-place at the front of `buf`.
        decoded: []u8,
        /// `true` once the terminating `0\r\n` chunk (and optional trailer) finished.
        complete: bool,
        /// Number of trailing undecoded bytes following `decoded` when `complete == true`.
        leftover: usize,
    };

    pub fn init(consume_trailer: bool) ChunkedDecoder {
        var dec: ChunkedDecoder = .{};
        dec.raw.consume_trailer = if (consume_trailer) 1 else 0;
        return dec;
    }

    /// Decode chunked data in place inside `buf`.
    pub fn decode(self: *ChunkedDecoder, buf: []u8) ParseError!DecodeResult {
        var bufsz: usize = buf.len;
        const ret = c.phr_decode_chunked(&self.raw, buf.ptr, &bufsz);
        if (ret == -1) return ParseError.parse_failed;
        if (ret == -2) {
            return .{
                .decoded = buf[0..bufsz],
                .complete = false,
                .leftover = 0,
            };
        }
        return .{
            .decoded = buf[0..bufsz],
            .complete = true,
            .leftover = @intCast(ret),
        };
    }

    pub fn isInData(self: *ChunkedDecoder) bool {
        return c.phr_decode_chunked_is_in_data(&self.raw) != 0;
    }
};

/// Well-known HTTP response headers (matched case-insensitively per RFC 9110).
pub const ResponseHeader = enum {
    content_type,
    content_length,
    content_range,
    connection,
    content_location,
    content_encoding,
    accept_ranges,
    etag,
    transfer_encoding,
    location,

    const Entry = struct {
        name: []const u8,
        tag: ResponseHeader,
    };

    const entries = [_]Entry{
        .{ .name = "Content-Type", .tag = .content_type },
        .{ .name = "Content-Length", .tag = .content_length },
        .{ .name = "Content-Range", .tag = .content_range },
        .{ .name = "Connection", .tag = .connection },
        .{ .name = "Content-Location", .tag = .content_location },
        .{ .name = "Content-Encoding", .tag = .content_encoding },
        .{ .name = "Accept-Ranges", .tag = .accept_ranges },
        .{ .name = "ETag", .tag = .etag },
        .{ .name = "Transfer-Encoding", .tag = .transfer_encoding },
        .{ .name = "Location", .tag = .location },
    };

    pub fn match(header: Header) ?ResponseHeader {
        const name = headerName(header);
        for (entries) |entry| {
            if (std.ascii.eqlIgnoreCase(name, entry.name)) {
                return entry.tag;
            }
        }
        return null;
    }
};
pub const responseHeaders = ResponseHeader;

/// Parsed `Content-Range` response header value.
///
/// - `206 Partial Content`: `"bytes <start>-<end>/<total>"` or `"bytes <start>-<end>/*"`
/// - `416 Range Not Satisfiable`: `"bytes */<total>"` → returns `null`
pub const RangeResponse = struct {
    start: usize,
    end: usize,
    total: ?usize,

    pub fn match(header: Header) ParseError!?RangeResponse {
        const val = std.mem.trim(u8, headerValue(header), " \t");
        const prefix = "bytes ";
        if (!std.mem.startsWith(u8, val, prefix)) {
            return ParseError.range_response_parse_error;
        }
        const rest = val[prefix.len..];
        if (std.mem.startsWith(u8, rest, "*")) {
            return null;
        }

        const slash_idx = std.mem.indexOfScalar(u8, rest, '/') orelse return ParseError.range_response_parse_error;
        const range_part = rest[0..slash_idx];
        const total_part = rest[slash_idx + 1 ..];

        const dash_idx = std.mem.indexOfScalar(u8, range_part, '-') orelse return ParseError.range_response_parse_error;
        const start = std.fmt.parseInt(usize, range_part[0..dash_idx], 10) catch
            return ParseError.range_response_parse_error;
        const end = std.fmt.parseInt(usize, range_part[dash_idx + 1 ..], 10) catch
            return ParseError.range_response_parse_error;
        if (end < start) return ParseError.range_response_parse_error;

        const total: ?usize = if (std.mem.eql(u8, total_part, "*"))
            null
        else
            std.fmt.parseInt(usize, total_part, 10) catch return ParseError.range_response_parse_error;

        return .{
            .start = start,
            .end = end,
            .total = total,
        };
    }
};
pub const rangeResponse = RangeResponse;

/// Parsed `Accept-Ranges` header value.
pub const AcceptRanges = enum {
    none,
    bytes,

    pub fn match(header: Header) ParseError!AcceptRanges {
        const val = std.mem.trim(u8, headerValue(header), " \t");
        if (std.ascii.eqlIgnoreCase(val, "bytes")) return .bytes;
        if (std.ascii.eqlIgnoreCase(val, "none")) return .none;
        return ParseError.parse_error;
    }
};
pub const acceptRanges = AcceptRanges;

/// Parsed `Connection` header persistence directive.
pub const KeepAlive = enum {
    keep_alive,
    close,

    pub fn match(header: Header) ParseError!KeepAlive {
        const val = std.mem.trim(u8, headerValue(header), " \t");
        if (std.ascii.eqlIgnoreCase(val, "keep-alive")) return .keep_alive;
        if (std.ascii.eqlIgnoreCase(val, "close")) return .close;
        return ParseError.parse_error;
    }
};
pub const keepAlive = KeepAlive;

/// Common HTTP `Content-Type` media types (ignoring optional `; charset=...` parameters).
pub const ContentType = enum(usize) {
    unknown = 0,
    text_html,
    text_plain,
    application_json,
    application_xml,
    application_javascript,
    text_css,
    image_jpeg,
    application_octet_stream,
    application_pdf,
    application_zip,
    multipart_byteranges,

    const strings = [_][]const u8{
        "unknown",
        "text/html",
        "text/plain",
        "application/json",
        "application/xml",
        "application/javascript",
        "text/css",
        "image/jpeg",
        "application/octet-stream",
        "application/pdf",
        "application/zip",
        "multipart/byteranges",
    };

    pub fn match(header: Header) ContentType {
        const raw = headerValue(header);
        const semi = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
        const media = std.mem.trim(u8, raw[0..semi], " \t");
        for (strings[1..], 1..) |ct, idx| {
            if (std.ascii.eqlIgnoreCase(media, ct)) {
                return @enumFromInt(idx);
            }
        }
        return .unknown;
    }

    pub fn getString(id: ContentType) []const u8 {
        return strings[@intFromEnum(id)];
    }
};
pub const contentType = ContentType;

/// Structured view over a parsed HTTP/1.x response and its common headers.
pub const ParsedResponse = struct {
    status_code: u16 = 0,
    minor_version: u8 = 1,
    content_type: ?ContentType = null,
    content_length: ?usize = null,
    range: ?RangeResponse = null,
    accept_ranges: ?AcceptRanges = null,
    keep_alive: ?KeepAlive = null,
    chunked: bool = false,
    location: ?[]const u8 = null,
    payload: ?[]const u8 = null,
    etag: ?[]const u8 = null,

    /// Populate this struct from a `ResponseParseResult` and return the HTTP status code.
    pub fn processHeaders(self: *ParsedResponse, rx: ResponseParseResult) ParseError!u16 {
        self.* = .{
            .status_code = rx.status,
            .minor_version = rx.minor_version,
            .payload = if (rx.payload.len > 0) rx.payload else null,
        };

        for (rx.headers) |header| {
            const tag = ResponseHeader.match(header) orelse continue;
            switch (tag) {
                .content_type => {
                    self.content_type = ContentType.match(header);
                },
                .content_range => {
                    self.range = try RangeResponse.match(header);
                },
                .accept_ranges => {
                    self.accept_ranges = try AcceptRanges.match(header);
                },
                .content_length => {
                    const val = std.mem.trim(u8, headerValue(header), " \t");
                    self.content_length = std.fmt.parseInt(usize, val, 10) catch
                        return ParseError.invalid_content_length;
                },
                .etag => {
                    self.etag = std.mem.trim(u8, headerValue(header), " \t");
                },
                .connection => {
                    self.keep_alive = try KeepAlive.match(header);
                },
                .transfer_encoding => {
                    const val = std.mem.trim(u8, headerValue(header), " \t");
                    if (std.ascii.indexOfIgnoreCase(val, "chunked") != null) {
                        self.chunked = true;
                    }
                },
                .location => {
                    self.location = std.mem.trim(u8, headerValue(header), " \t");
                },
                .content_location, .content_encoding => {},
            }
        }
        return self.status_code;
    }

    pub fn fromParseResult(rx: ResponseParseResult) ParseError!ParsedResponse {
        var parsed: ParsedResponse = .{};
        _ = try parsed.processHeaders(rx);
        return parsed;
    }

    pub fn getEtag(self: *const ParsedResponse) ?[]const u8 {
        return self.etag;
    }
};
pub const parsedResponse = ParsedResponse;

// ============================================================================
// Unit Tests
// ============================================================================

const testing = std.testing;

test "parseResponse parses 206 Partial Content with range, etag, and payload" {
    const raw =
        "HTTP/1.1 206 Partial Content\r\n" ++
        "Content-Type: application/octet-stream\r\n" ++
        "Content-Length: 4\r\n" ++
        "Content-Range: bytes 1024-1027/4096\r\n" ++
        "Accept-Ranges: bytes\r\n" ++
        "ETag: \"abc123\"\r\n" ++
        "Connection: keep-alive\r\n" ++
        "\r\n" ++
        "\xDE\xAD\xBE\xEF";

    var headers: [16]Header = undefined;
    const res = try parseResponse(raw, &headers, 0);
    try testing.expectEqual(@as(u16, 206), res.status);
    try testing.expectEqual(@as(u8, 1), res.minor_version);
    try testing.expectEqualStrings("Partial Content", res.message);
    try testing.expectEqual(@as(usize, 6), res.headers.len);
    try testing.expectEqualSlices(u8, "\xDE\xAD\xBE\xEF", res.payload);

    const parsed = try ParsedResponse.fromParseResult(res);
    try testing.expectEqual(@as(u16, 206), parsed.status_code);
    try testing.expectEqual(ContentType.application_octet_stream, parsed.content_type.?);
    try testing.expectEqual(@as(usize, 4), parsed.content_length.?);
    try testing.expectEqual(AcceptRanges.bytes, parsed.accept_ranges.?);
    try testing.expectEqual(KeepAlive.keep_alive, parsed.keep_alive.?);
    try testing.expectEqualStrings("\"abc123\"", parsed.getEtag().?);
    try testing.expectEqual(@as(usize, 1024), parsed.range.?.start);
    try testing.expectEqual(@as(usize, 1027), parsed.range.?.end);
    try testing.expectEqual(@as(usize, 4096), parsed.range.?.total.?);
    try testing.expectEqualSlices(u8, "\xDE\xAD\xBE\xEF", parsed.payload.?);
}

test "parseResponse supports incremental parsing and case-insensitive headers" {
    const full =
        "HTTP/1.1 200 OK\r\n" ++
        "content-type: application/json; charset=utf-8\r\n" ++
        "content-length: 2\r\n" ++
        "connection: close\r\n" ++
        "\r\n{}";

    var headers: [8]Header = undefined;
    const split = 30;
    try testing.expectError(ParseError.incomplete, parseResponse(full[0..split], &headers, 0));

    const res = try parseResponse(full, &headers, split);
    const parsed = try ParsedResponse.fromParseResult(res);
    try testing.expectEqual(@as(u16, 200), parsed.status_code);
    try testing.expectEqual(ContentType.application_json, parsed.content_type.?);
    try testing.expectEqual(@as(usize, 2), parsed.content_length.?);
    try testing.expectEqual(KeepAlive.close, parsed.keep_alive.?);
    try testing.expectEqualStrings("{}", parsed.payload.?);
}

test "parseResponse rejects malformed status line and handles 416 range" {
    var headers: [8]Header = undefined;
    try testing.expectError(ParseError.parse_failed, parseResponse("NOTHTTP\r\n\r\n", &headers, 0));

    const r416 =
        "HTTP/1.1 416 Range Not Satisfiable\r\n" ++
        "Content-Range: bytes */8192\r\n" ++
        "Content-Length: 0\r\n" ++
        "\r\n";
    const res = try parseResponse(r416, &headers, 0);
    const parsed = try ParsedResponse.fromParseResult(res);
    try testing.expectEqual(@as(u16, 416), parsed.status_code);
    try testing.expect(parsed.range == null);
    try testing.expect(parsed.payload == null);
}

test "parseRequest parses GET request and headers" {
    const req =
        "GET /ota/miso2.signed.bin HTTP/1.1\r\n" ++
        "Host: ota.local\r\n" ++
        "Range: bytes=0-4095\r\n" ++
        "\r\n";

    var headers: [8]Header = undefined;
    const res = try parseRequest(req, &headers, 0);
    try testing.expectEqualStrings("GET", res.method);
    try testing.expectEqualStrings("/ota/miso2.signed.bin", res.path);
    try testing.expectEqual(@as(u8, 1), res.minor_version);
    try testing.expectEqual(@as(usize, 2), res.headers.len);
    try testing.expectEqualStrings("Host", headerName(res.headers[0]));
    try testing.expectEqualStrings("ota.local", headerValue(res.headers[0]));
}

test "ChunkedDecoder decodes multi-chunk HTTP body in place" {
    var buf = "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n".*;
    var dec = ChunkedDecoder.init(true);
    const res = try dec.decode(&buf);
    try testing.expect(res.complete);
    try testing.expectEqual(@as(usize, 0), res.leftover);
    try testing.expectEqualStrings("hello world", res.decoded);
}
