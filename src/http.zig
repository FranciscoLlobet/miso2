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
// WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

//! Allocation-free HTTP/1.1 client built on `picohttpparser` and `Connection`.

const std = @import("std");
const picohttp = @import("picohttpparser");

pub const ParsedResponse = picohttp.ParsedResponse;
pub const ContentType = picohttp.ContentType;
pub const RangeResponse = picohttp.RangeResponse;

pub const ByteRange = struct {
    start: usize,
    end: usize,
};

pub const HttpError = error{
    missing_host,
    request_too_large,
    rx_timeout,
    rx_buffer_full,
    tx_failed,
} || picohttp.ParseError;

pub const GetResponse = struct {
    parsed: ParsedResponse,
    /// Response body slice borrowing the client's `rx_buffer`.
    body: []const u8,
    /// True if `Content-Length` exceeded the remaining space in `rx_buffer`.
    truncated: bool,
};

fn uriComponentSlice(component: std.Uri.Component) []const u8 {
    return switch (component) {
        .raw, .percent_encoded => |s| s,
    };
}

/// Format an HTTP/1.1 `GET` or `HEAD` request into `tx_buf`.
pub fn formatRequest(
    tx_buf: []u8,
    method: []const u8,
    uri: *const std.Uri,
    range: ?ByteRange,
    keep_alive: bool,
) HttpError![]const u8 {
    const host_comp = uri.host orelse return HttpError.missing_host;
    const host = uriComponentSlice(host_comp);
    if (host.len == 0) return HttpError.missing_host;

    const raw_path = uriComponentSlice(uri.path);
    const path = if (raw_path.len > 0) raw_path else "/";

    const query_prefix: []const u8 = if (uri.query != null) "?" else "";
    const query_str: []const u8 = if (uri.query) |q| uriComponentSlice(q) else "";

    const port = uri.port orelse 80;
    const conn_hdr: []const u8 = if (keep_alive) "keep-alive" else "close";

    var writer = std.Io.Writer.fixed(tx_buf);
    writer.print("{s} {s}{s}{s} HTTP/1.1\r\n", .{ method, path, query_prefix, query_str }) catch
        return HttpError.request_too_large;
    if (port == 80) {
        writer.print("Host: {s}\r\n", .{host}) catch return HttpError.request_too_large;
    } else {
        writer.print("Host: {s}:{d}\r\n", .{ host, port }) catch return HttpError.request_too_large;
    }
    if (range) |r| {
        writer.print("Range: bytes={d}-{d}\r\n", .{ r.start, r.end }) catch
            return HttpError.request_too_large;
    }
    writer.print("User-Agent: miso2/0.1\r\nConnection: {s}\r\n\r\n", .{conn_hdr}) catch
        return HttpError.request_too_large;

    return writer.buffered();
}

/// Static-buffer HTTP/1.1 client parameterized over any `Connection`-compatible transport.
pub fn HttpClient(comptime ConnectionType: type) type {
    return struct {
        const Self = @This();

        pub const max_headers = 24;
        pub const tx_buffer_size = 512;
        pub const rx_buffer_size = 2048;

        conn: ConnectionType,
        headers: [max_headers]picohttp.Header,
        tx_buffer: [tx_buffer_size]u8 align(@alignOf(u32)),
        rx_buffer: [rx_buffer_size]u8 align(@alignOf(u32)),

        fn sendAll(self: *Self, data: []const u8) !void {
            var sent: usize = 0;
            while (sent < data.len) {
                const n = try self.conn.send(data[sent..]);
                if (n == 0) return HttpError.tx_failed;
                sent += n;
            }
        }

        fn openUri(self: *Self, uri: *const std.Uri) !void {
            var resolved = uri.*;
            if (resolved.port == null) {
                resolved.port = 80;
            }
            try self.conn.init();
            try self.conn.open(&resolved, null);
        }

        /// Receive headers (and optional body bytes) into `self.rx_buffer`.
        fn receiveResponse(self: *Self, read_body: bool, timeout_s: u32) !GetResponse {
            var rx_count: usize = 0;
            var prev_len: usize = 0;

            const parse_res = while (true) {
                if (rx_count >= self.rx_buffer.len) return HttpError.rx_buffer_full;
                if (!try self.conn.waitRx(timeout_s)) return HttpError.rx_timeout;

                const chunk = try self.conn.recieve(self.rx_buffer[rx_count..]);
                prev_len = rx_count;
                rx_count += chunk.len;

                if (picohttp.parseResponse(self.rx_buffer[0..rx_count], &self.headers, prev_len)) |res| {
                    break res;
                } else |err| switch (err) {
                    error.incomplete => continue,
                    else => return err,
                }
            };

            const parsed = try ParsedResponse.fromParseResult(parse_res);
            const body_start = parse_res.bytes_consumed;

            if (!read_body) {
                return .{
                    .parsed = parsed,
                    .body = &.{},
                    .truncated = false,
                };
            }

            const max_body_capacity = self.rx_buffer.len - body_start;
            const target_body_len: usize = if (parsed.content_length) |cl|
                @min(cl, max_body_capacity)
            else
                max_body_capacity;

            // Read remaining body bytes until Content-Length is met, buffer fills, or peer closes.
            while ((rx_count - body_start) < target_body_len) {
                const ready = self.conn.waitRx(timeout_s) catch break;
                if (!ready) break;

                const chunk = self.conn.recieve(self.rx_buffer[rx_count..]) catch break;
                if (chunk.len == 0) break;
                rx_count += chunk.len;
            }

            const available_body = rx_count - body_start;
            const body_len = if (parsed.content_length) |cl|
                @min(available_body, cl)
            else
                available_body;
            const truncated = if (parsed.content_length) |cl|
                cl > body_len
            else
                rx_count == self.rx_buffer.len;

            return .{
                .parsed = parsed,
                .body = self.rx_buffer[body_start .. body_start + body_len],
                .truncated = truncated,
            };
        }

        /// Perform a one-shot HTTP/1.1 `GET` request against `uri`.
        pub fn get(self: *Self, uri: *const std.Uri, timeout_s: u32) !GetResponse {
            try self.openUri(uri);
            defer self.conn.close() catch {};

            const req = try formatRequest(&self.tx_buffer, "GET", uri, null, false);
            try self.sendAll(req);
            return self.receiveResponse(true, timeout_s);
        }

        /// Perform a one-shot HTTP/1.1 `GET` request for byte range `[start..end]`.
        pub fn getRange(
            self: *Self,
            uri: *const std.Uri,
            start: usize,
            end: usize,
            timeout_s: u32,
        ) !GetResponse {
            try self.openUri(uri);
            defer self.conn.close() catch {};

            const req = try formatRequest(
                &self.tx_buffer,
                "GET",
                uri,
                .{ .start = start, .end = end },
                false,
            );
            try self.sendAll(req);
            return self.receiveResponse(true, timeout_s);
        }

        /// Perform a one-shot HTTP/1.1 `HEAD` request against `uri`.
        pub fn head(self: *Self, uri: *const std.Uri, timeout_s: u32) !ParsedResponse {
            try self.openUri(uri);
            defer self.conn.close() catch {};

            const req = try formatRequest(&self.tx_buffer, "HEAD", uri, null, false);
            try self.sendAll(req);
            const res = try self.receiveResponse(false, timeout_s);
            return res.parsed;
        }
    };
}

// ============================================================================
// Host Unit Tests
// ============================================================================

const testing = std.testing;

const MockConnection = struct {
    opened_port: u16 = 0,
    closed: bool = false,
    sent_buf: [512]u8 = undefined,
    sent_len: usize = 0,
    rx_chunks: []const []const u8 = &.{},
    rx_idx: usize = 0,

    pub fn init(self: *@This()) !void {
        self.closed = false;
        self.sent_len = 0;
        self.rx_idx = 0;
    }

    pub fn open(self: *@This(), uri: *const std.Uri, _: ?u16) !void {
        self.opened_port = uri.port orelse 0;
    }

    pub fn close(self: *@This()) !void {
        self.closed = true;
    }

    pub fn send(self: *@This(), data: []const u8) !usize {
        @memcpy(self.sent_buf[self.sent_len..][0..data.len], data);
        self.sent_len += data.len;
        return data.len;
    }

    pub fn waitRx(self: *@This(), _: u32) !bool {
        return self.rx_idx < self.rx_chunks.len;
    }

    pub fn recieve(self: *@This(), buf: []u8) ![]u8 {
        if (self.rx_idx >= self.rx_chunks.len) return error.recieve_error;
        const src = self.rx_chunks[self.rx_idx];
        self.rx_idx += 1;
        const n = @min(src.len, buf.len);
        @memcpy(buf[0..n], src[0..n]);
        return buf[0..n];
    }
};

test "formatRequest formats default port, custom port, query, and range" {
    var buf: [256]u8 = undefined;

    const uri1 = try std.Uri.parse("http://example.com/");
    const r1 = try formatRequest(&buf, "GET", &uri1, null, false);
    try testing.expectEqualStrings(
        "GET / HTTP/1.1\r\nHost: example.com\r\nUser-Agent: miso2/0.1\r\nConnection: close\r\n\r\n",
        r1,
    );

    const uri2 = try std.Uri.parse("http://192.168.1.10:8000/fw/miso2.bin?v=1");
    const r2 = try formatRequest(&buf, "GET", &uri2, .{ .start = 0, .end = 4095 }, true);
    try testing.expectEqualStrings(
        "GET /fw/miso2.bin?v=1 HTTP/1.1\r\nHost: 192.168.1.10:8000\r\nRange: bytes=0-4095\r\nUser-Agent: miso2/0.1\r\nConnection: keep-alive\r\n\r\n",
        r2,
    );
}

test "HttpClient.get handles fragmented headers and multi-chunk body" {
    var client: HttpClient(MockConnection) = undefined;
    client.conn = .{
        .rx_chunks = &.{
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n",
            "Content-Length: 13\r\nETag: \"v1\"\r\n\r\nHello, ",
            "miso2!",
        },
    };

    const uri = try std.Uri.parse("http://example.com/status");
    const res = try client.get(&uri, 5);

    try testing.expectEqual(@as(u16, 80), client.conn.opened_port);
    try testing.expect(client.conn.closed);
    try testing.expectEqual(@as(u16, 200), res.parsed.status_code);
    try testing.expectEqual(ContentType.text_plain, res.parsed.content_type.?);
    try testing.expectEqual(@as(usize, 13), res.parsed.content_length.?);
    try testing.expectEqualStrings("\"v1\"", res.parsed.getEtag().?);
    try testing.expectEqualStrings("Hello, miso2!", res.body);
    try testing.expect(!res.truncated);
}

test "HttpClient.getRange parses 206 Partial Content response" {
    var client: HttpClient(MockConnection) = undefined;
    client.conn = .{
        .rx_chunks = &.{
            "HTTP/1.1 206 Partial Content\r\n" ++
                "Content-Type: application/octet-stream\r\n" ++
                "Content-Range: bytes 0-3/1024\r\n" ++
                "Content-Length: 4\r\n\r\n" ++
                "\x01\x02\x03\x04",
        },
    };

    const uri = try std.Uri.parse("http://192.168.1.50:8080/miso2.bin");
    const res = try client.getRange(&uri, 0, 3, 5);

    try testing.expectEqual(@as(u16, 8080), client.conn.opened_port);
    try testing.expectEqual(@as(u16, 206), res.parsed.status_code);
    try testing.expectEqual(@as(usize, 0), res.parsed.range.?.start);
    try testing.expectEqual(@as(usize, 3), res.parsed.range.?.end);
    try testing.expectEqual(@as(usize, 1024), res.parsed.range.?.total.?);
    try testing.expectEqualSlices(u8, "\x01\x02\x03\x04", res.body);
}

test "HttpClient.head sends HEAD and parses headers without reading body" {
    var client: HttpClient(MockConnection) = undefined;
    client.conn = .{
        .rx_chunks = &.{
            "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: text/html; charset=utf-8\r\n" ++
                "Content-Length: 4096\r\n" ++
                "Accept-Ranges: bytes\r\n" ++
                "ETag: \"nginx-1\"\r\n" ++
                "Connection: close\r\n\r\n",
        },
    };

    const uri = try std.Uri.parse("http://192.168.1.10/");
    const parsed = try client.head(&uri, 5);

    try testing.expectEqualStrings(
        "HEAD / HTTP/1.1\r\nHost: 192.168.1.10\r\nUser-Agent: miso2/0.1\r\nConnection: close\r\n\r\n",
        client.conn.sent_buf[0..client.conn.sent_len],
    );
    try testing.expect(client.conn.closed);
    try testing.expectEqual(@as(u16, 200), parsed.status_code);
    try testing.expectEqual(@as(usize, 4096), parsed.content_length.?);
    try testing.expectEqual(ContentType.text_html, parsed.content_type.?);
    try testing.expectEqual(picohttp.AcceptRanges.bytes, parsed.accept_ranges.?);
    try testing.expectEqualStrings("\"nginx-1\"", parsed.getEtag().?);
}
