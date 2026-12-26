//! HTTP/1.1 framing for the event loop: finding a whole request in the bytes
//! read so far, and writing responses. A blocking server can ask its reader
//! for "the rest of the body"; an event loop can't wait, so it parses
//! whatever has arrived and says whether a request is complete yet. The head
//! itself is parsed by std.http, as in the threaded server.

const std = @import("std");

const Head = std.http.Server.Request.Head;

/// Largest request body any endpoint accepts.
pub const max_body_len = 1024;

pub const Request = struct {
    head: Head,
    /// The request line and headers, for iterating headers.
    head_bytes: []const u8,
    /// At most `max_body_len` bytes: chunked bodies are decoded.
    body: []const u8,
    /// The body was over `max_body_len`. Endpoints that read a body answer
    /// 413; others ignore it.
    body_too_large: bool,
    /// How many of the buffered bytes the request took.
    consumed: usize,
    /// Bytes of a too-large body that haven't arrived yet and must be
    /// skipped before the next request.
    discard: u64,
    /// The connection can't serve another request after this one, because
    /// the rest of the body can't be found or skipped.
    close: bool,
};

pub const Parsed = union(enum) {
    request: Request,
    /// More bytes are needed. If the head is already in, says whether the
    /// client is waiting for "100 Continue" before it sends the body.
    incomplete: struct { expect_continue: bool },
    /// Not HTTP/1.x: close the connection.
    invalid,
};

/// Looks for one whole request at the start of `bytes`. A chunked body is
/// decoded into `body_buffer`. `full` says the connection's buffer can't
/// take more bytes, so a request still incomplete never will be.
pub fn parse(bytes: []const u8, body_buffer: *[max_body_len + 1]u8, full: bool) Parsed {
    var head_parser: std.http.HeadParser = .{};
    const head_len = head_parser.feed(bytes);
    if (head_parser.state != .finished) {
        return if (full) .invalid else .{ .incomplete = .{ .expect_continue = false } };
    }
    const head_bytes = bytes[0..head_len];
    const head = Head.parse(head_bytes) catch return .invalid;

    var request: Request = .{
        .head = head,
        .head_bytes = head_bytes,
        .body = &.{},
        .body_too_large = false,
        .consumed = head_len,
        .discard = 0,
        .close = false,
    };
    const rest = bytes[head_len..];
    const incomplete: Parsed = .{ .incomplete = .{
        .expect_continue = if (head.expect) |expect| std.ascii.eqlIgnoreCase(expect, "100-continue") else false,
    } };

    switch (head.transfer_encoding) {
        .chunked => switch (decodeChunked(rest, body_buffer)) {
            .invalid => return .invalid,
            .incomplete => {
                if (!full) return incomplete;
                // A chunked body bigger than the whole buffer is too large
                // either way, and the connection can't find where it ends.
                request.body_too_large = true;
                request.consumed = bytes.len;
                request.close = true;
            },
            .done => |done| {
                request.consumed += done.consumed;
                if (done.len > max_body_len) {
                    request.body_too_large = true;
                } else {
                    request.body = body_buffer[0..done.len];
                }
            },
        },
        .none => if (head.content_length) |len| {
            if (len > max_body_len) {
                // Not kept: skip it as it arrives.
                const buffered = @min(rest.len, len);
                request.body_too_large = true;
                request.consumed += buffered;
                request.discard = len - buffered;
            } else if (rest.len < len) {
                if (!full) return incomplete;
                request.body_too_large = true;
                request.consumed = bytes.len;
                request.close = true;
            } else {
                request.body = rest[0..@intCast(len)];
                request.consumed += @intCast(len);
            }
        },
    }
    return .{ .request = request };
}

const Chunked = union(enum) {
    /// `len` is the whole body's length, even past what `out` could hold.
    done: struct { consumed: usize, len: usize },
    incomplete,
    invalid,
};

/// Decodes a whole chunked body at the start of `bytes` into `out`, keeping
/// as much as fits.
fn decodeChunked(bytes: []const u8, out: []u8) Chunked {
    var parser: std.http.ChunkParser = .init;
    var pos: usize = 0;
    var len: usize = 0;
    while (true) {
        pos += parser.feed(bytes[pos..]);
        switch (parser.state) {
            .invalid => return .invalid,
            .data => {},
            else => return .incomplete,
        }
        if (parser.chunk_len == 0) {
            // The last chunk. Then come optional trailer fields and an empty
            // line.
            const trailers = bytes[pos..];
            if (std.mem.startsWith(u8, trailers, "\r\n")) {
                return .{ .done = .{ .consumed = pos + 2, .len = len } };
            }
            const end = std.mem.find(u8, trailers, "\r\n\r\n") orelse return .incomplete;
            return .{ .done = .{ .consumed = pos + end + 4, .len = len } };
        }
        const available = @min(bytes.len - pos, parser.chunk_len);
        if (len < out.len) {
            const keep = @min(available, out.len - len);
            @memcpy(out[len..][0..keep], bytes[pos..][0..keep]);
        }
        len +|= available;
        pos += available;
        parser.chunk_len -= available;
        if (parser.chunk_len > 0) return .incomplete;
        parser.state = .data_suffix;
    }
}

/// Appends a whole response to `out`. Mirrors std.http.Server's format.
pub fn writeResponse(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    version: std.http.Version,
    status: std.http.Status,
    keep_alive: bool,
    extra_headers: []const u8,
    body: []const u8,
    send_body: bool,
) !void {
    var buffer: [256]u8 = undefined;
    const head = std.fmt.bufPrint(&buffer, "{s} {d} {s}\r\n{s}content-length: {d}\r\ncontent-type: application/json\r\n{s}\r\n", .{
        @tagName(version),
        @backingInt(status),
        status.phrase() orelse "",
        switch (version) {
            .@"HTTP/1.0" => if (keep_alive) "connection: keep-alive\r\n" else "",
            .@"HTTP/1.1" => if (keep_alive) "" else "connection: close\r\n",
        },
        body.len,
        extra_headers,
    }) catch unreachable; // every part is short and fixed
    try out.ensureUnusedCapacity(gpa, head.len + body.len);
    out.appendSliceAssumeCapacity(head);
    if (send_body) out.appendSliceAssumeCapacity(body);
}

fn expectRequest(parsed: Parsed) !Request {
    return switch (parsed) {
        .request => |request| request,
        else => error.TestUnexpectedResult,
    };
}

test "parse waits for the whole body" {
    var body: [max_body_len + 1]u8 = undefined;
    const bytes = "POST /notes HTTP/1.1\r\ncontent-length: 5\r\n\r\nhello";
    try std.testing.expectEqual(Parsed{ .incomplete = .{ .expect_continue = false } }, parse(bytes[0..20], &body, false));
    try std.testing.expectEqual(Parsed{ .incomplete = .{ .expect_continue = false } }, parse(bytes[0 .. bytes.len - 1], &body, false));
    const request = try expectRequest(parse(bytes ++ "GET /", &body, false));
    try std.testing.expectEqualStrings("hello", request.body);
    try std.testing.expectEqual(bytes.len, request.consumed);
}

test "parse decodes chunked bodies" {
    var body: [max_body_len + 1]u8 = undefined;
    const bytes = "POST /notes HTTP/1.1\r\ntransfer-encoding: chunked\r\n\r\n3\r\nhel\r\n2\r\nlo\r\n0\r\n\r\n";
    try std.testing.expectEqual(Parsed{ .incomplete = .{ .expect_continue = false } }, parse(bytes[0 .. bytes.len - 1], &body, false));
    const request = try expectRequest(parse(bytes, &body, false));
    try std.testing.expectEqualStrings("hello", request.body);
    try std.testing.expectEqual(bytes.len, request.consumed);

    const zs: [2000]u8 = @splat('z');
    const big = "POST /notes HTTP/1.1\r\ntransfer-encoding: chunked\r\n\r\n7d0\r\n" ++ zs ++ "\r\n0\r\nx-trailer: 1\r\n\r\n";
    const too_large = try expectRequest(parse(big, &body, false));
    try std.testing.expect(too_large.body_too_large);
    try std.testing.expectEqual(big.len, too_large.consumed);
}

test "parse skips too-large bodies" {
    var body: [max_body_len + 1]u8 = undefined;
    const bytes = "POST /user HTTP/1.1\r\ncontent-length: 2000\r\nexpect: 100-continue\r\n\r\nabc";
    const request = try expectRequest(parse(bytes, &body, false));
    try std.testing.expect(request.body_too_large);
    try std.testing.expectEqual(bytes.len, request.consumed);
    try std.testing.expectEqual(1997, request.discard);

    const waiting = "PUT /notes/1 HTTP/1.1\r\ncontent-length: 4\r\nExpect: 100-Continue\r\n\r\n";
    try std.testing.expectEqual(Parsed{ .incomplete = .{ .expect_continue = true } }, parse(waiting, &body, false));
    try std.testing.expectEqual(Parsed.invalid, parse("GET / HTTP/1.1\r\n", &body, true));
}

test writeResponse {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try writeResponse(&out, std.testing.allocator, .@"HTTP/1.1", .not_found, false, "", "{}", true);
    try std.testing.expectEqualStrings("HTTP/1.1 404 Not Found\r\nconnection: close\r\ncontent-length: 2\r\n" ++
        "content-type: application/json\r\n\r\n{}", out.items);
}
