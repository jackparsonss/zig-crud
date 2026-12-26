const std = @import("std");

const auth = @import("auth.zig");
const ConnPool = @import("ConnPool.zig");
const jwt = @import("jwt.zig");

const Io = std.Io;
const net = Io.net;
const json = std.json;
const Allocator = std.mem.Allocator;

/// Largest request body any endpoint accepts.
const max_body_len = 1024;

/// How much memory a connection's arena keeps between requests. A request
/// that needs more (a long list of big notes) gives the rest back afterwards.
const arena_retain_limit = 64 * 1024;

const json_headers: []const std.http.Header = &.{
    .{ .name = "content-type", .value = "application/json" },
};

const Note = struct {
    id: i32,
    text: []const u8,
};

const App = struct {
    allocator: Allocator,
    pool: *ConnPool,
    io: std.Io,
    jwt_secret: []const u8,
};

const User = struct {
    username: []const u8,
    password: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const env = init.environ_map;

    const jwt_secret = env.get("JWT_SECRET") orelse {
        std.debug.print("JWT_SECRET env variable is required\n", .{});
        return error.MissingJWTSecret;
    };

    if (jwt_secret.len == 0) {
        std.debug.print("JWT_SECRET env variable must be not empty\n", .{});
        return error.MissingJWTSecret;
    }

    const host = env.get("HOST") orelse "127.0.0.1";
    const port = try envInt(u16, env, "PORT", 8080);
    const db_host = env.get("DB_HOST") orelse "127.0.0.1";
    const db_port = try envInt(u16, env, "DB_PORT", 5432);
    const pool_size = try envInt(u16, env, "DB_POOL_SIZE", 64);
    if (pool_size == 0 or pool_size > ConnPool.max_size) {
        std.debug.print("DB_POOL_SIZE must be from 1 to {d}\n", .{ConnPool.max_size});
        return error.InvalidConfig;
    }

    const pool = try ConnPool.init(io, init.gpa, pool_size, .{
        .host = db_host,
        .port = db_port,
    }, .{
        .username = "postgres",
        .password = "postgres",
        .database = "notes",
    });
    defer pool.deinit();

    var app: App = .{
        .allocator = init.gpa,
        .pool = pool,
        .io = io,
        .jwt_secret = jwt_secret,
    };

    const address = try net.IpAddress.parse(host, port);
    // The default backlog is 128. Go uses the kernel's somaxconn and tokio
    // 1024; with 128, a load test opening hundreds of connections at once
    // would see dropped SYNs and one-second retransmits on Zig alone.
    var server = try address.listen(io, .{ .reuse_address = true, .kernel_backlog = 1024 });
    defer server.deinit(io);

    {
        const lease = pool.acquire();
        defer lease.release();
        _ = try lease.conn.exec(@embedFile("sql/create_notes_table.sql"), .{});
        _ = try lease.conn.exec(@embedFile("sql/create_users_table.sql"), .{});
    }

    std.debug.print("Listening on http://{s}:{d}\n", .{ host, port });

    var connections: Io.Group = .init;
    defer connections.cancel(io);

    while (true) {
        const stream = server.accept(io) catch |err| {
            // For example, out of file descriptors. Back off and keep serving
            // the connections already open rather than exiting.
            std.debug.print("failed to accept a connection: {t}\n", .{err});
            io.sleep(.fromMilliseconds(10), .awake) catch {};
            continue;
        };
        connections.concurrent(io, handleConnection, .{ io, stream, &app }) catch |err| {
            std.debug.print("failed to start a connection handler: {t}\n", .{err});
            stream.close(io);
        };
    }
}

fn envInt(comptime T: type, env: *const std.process.Environ.Map, name: []const u8, default: T) !T {
    const text = env.get(name) orelse return default;
    return std.fmt.parseInt(T, text, 10) catch {
        std.debug.print("{s} must be a number, got \"{s}\"\n", .{ name, text });
        return error.InvalidConfig;
    };
}

fn handleConnection(io: Io, stream: net.Stream, app: *App) void {
    defer stream.close(io);

    const on: c_int = 1;
    std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&on)) catch |err| {
        std.debug.print("failed to set TCP_NODELAY: {s}\n", .{@errorName(err)});
        return;
    };

    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [4096]u8 = undefined;
    var connection_reader = stream.reader(io, &read_buffer);
    var connection_writer = stream.writer(io, &write_buffer);
    var server = std.http.Server.init(&connection_reader.interface, &connection_writer.interface);

    // Everything a request allocates comes from this arena. Resetting it
    // after each request keeps the memory for the next one, so a warmed-up
    // connection serves requests without going back to the allocator.
    var arena: std.heap.ArenaAllocator = .init(app.allocator);
    defer arena.deinit();

    while (server.reader.state == .ready) {
        defer _ = arena.reset(.{ .retain_with_limit = arena_retain_limit });

        var request = server.receiveHead() catch |err| switch (err) {
            // A clean close or a reset between requests: the client is done.
            error.HttpConnectionClosing, error.ReadFailed => return,
            else => {
                std.debug.print("failed to read request: {t}\n", .{err});
                return;
            },
        };

        route(&request, app, arena.allocator()) catch |err| {
            // The target isn't printed: reading a body invalidates it.
            std.debug.print("failed to serve {t} request: {t}\n", .{ request.head.method, err });
            request.respond("{\"error\":\"internal server error\"}", .{
                .status = .internal_server_error,
                .keep_alive = false,
                .extra_headers = json_headers,
            }) catch {};
            return;
        };
    }
}

fn route(request: *std.http.Server.Request, app: *App, arena: Allocator) !void {
    const method = request.head.method;
    const target = request.head.target;
    // Routes match on the path alone, so a query string doesn't change them.
    const path = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len];

    if (std.mem.eql(u8, path, "/user")) {
        return switch (method) {
            .POST => createUser(request, app, arena),
            else => respondJson(
                request,
                .method_not_allowed,
                "{\"error\":\"method not allowed\"}",
            ),
        };
    }

    if (std.mem.eql(u8, path, "/login")) {
        return switch (method) {
            .POST => login(request, app, arena),
            else => respondJson(
                request,
                .method_not_allowed,
                "{\"error\":\"method not allowed\"}",
            ),
        };
    }

    const token = bearerToken(request) orelse
        return respondUnauthorized(request);

    const now = Io.Clock.real.now(app.io).toSeconds();
    const claims = jwt.verifyToken(arena, app.jwt_secret, token, now) catch
        return respondUnauthorized(request);

    if (std.mem.eql(u8, path, "/whoami")) {
        return switch (method) {
            .GET => whoami(request, arena, claims),
            else => respondJson(request, .method_not_allowed, "{\"error\":\"method not allowed\"}"),
        };
    }

    if (std.mem.eql(u8, path, "/notes")) {
        return switch (method) {
            .GET => listNotes(request, app, arena),
            .POST => createNote(request, app, arena),
            else => respondJson(request, .method_not_allowed, "{\"error\":\"method not allowed\"}"),
        };
    }

    if (std.mem.startsWith(u8, path, "/notes/")) {
        const id = parseNoteId(path["/notes/".len..]) orelse {
            return respondJson(request, .bad_request, "{\"error\":\"invalid note id\"}");
        };

        return switch (method) {
            .GET => getNote(request, app, arena, id),
            .PUT => updateNote(request, app, arena, id),
            .DELETE => deleteNote(request, app, id),
            else => respondJson(request, .method_not_allowed, "{\"error\":\"method not allowed\"}"),
        };
    }

    return respondJson(request, .not_found, "{\"error\":\"not found\"}");
}

/// Note ids are plain decimal digits that fit the `integer` column. parseInt
/// alone would also accept a sign and `_` separators.
fn parseNoteId(text: []const u8) ?i32 {
    if (text.len == 0) return null;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(i32, text, 10) catch null;
}

fn createUser(request: *std.http.Server.Request, app: *App, arena: Allocator) !void {
    const credentials = (try readCredentials(request, arena)) orelse return;

    var password_hash_buffer: [auth.password_hash_buffer_size]u8 = undefined;
    const password_hash = try auth.hashPassword(
        app.allocator,
        app.io,
        credentials.password,
        &password_hash_buffer,
    );

    if (!try insertUser(app, credentials.username, password_hash)) {
        return respondJson(
            request,
            .conflict,
            "{\"error\":\"username already exists\"}",
        );
    }

    try respondValue(request, arena, .created, .{ .username = credentials.username });
}

fn login(request: *std.http.Server.Request, app: *App, arena: Allocator) !void {
    const credentials = (try readCredentials(request, arena)) orelse return;

    const password_hash = (try passwordHash(app, arena, credentials.username)) orelse
        return respondInvalidUser(request);

    // The database connection is already back in the pool: Argon2id takes
    // tens of milliseconds and doesn't need it.
    if (!auth.verifyPassword(app.allocator, app.io, password_hash, credentials.password)) {
        return respondInvalidUser(request);
    }

    const now = Io.Clock.real.now(app.io).toSeconds();
    const token = try jwt.issueToken(
        arena,
        app.jwt_secret,
        credentials.username,
        now,
    );

    try respondValue(request, arena, .ok, .{
        .token = token,
        .token_type = "Bearer",
        .expires_in = jwt.token_lifetime_seconds,
    });
}

/// Reads a `{"username": ..., "password": ...}` body. If it's invalid, sends
/// the error response and returns null.
fn readCredentials(request: *std.http.Server.Request, arena: Allocator) !?User {
    const body = readBody(request, arena) catch |err| switch (err) {
        error.BodyTooLarge => {
            try respondTooLarge(request);
            return null;
        },
        else => return err,
    };

    const credentials = json.parseFromSliceLeaky(User, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        try respondJson(
            request,
            .bad_request,
            "{\"error\":\"invalid credentials payload\"}",
        );
        return null;
    };

    if (credentials.username.len == 0 or credentials.password.len == 0) {
        try respondJson(
            request,
            .bad_request,
            "{\"error\":\"username and password are required\"}",
        );
        return null;
    }
    return credentials;
}

/// Returns the claims of the caller's token. Needs no database.
fn whoami(request: *std.http.Server.Request, arena: Allocator, claims: jwt.Claims) !void {
    try respondValue(request, arena, .ok, .{
        .username = claims.sub,
        .issued_at = claims.iat,
        .expires_at = claims.exp,
    });
}

fn bearerToken(request: *const std.http.Server.Request) ?[]const u8 {
    var token: ?[]const u8 = null;
    var headers = request.iterateHeaders();

    const bearer_len = "Bearer ".len;
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            continue;
        }

        if (token != null) {
            return null;
        }

        if (header.value.len <= bearer_len or
            !std.ascii.eqlIgnoreCase(header.value[0..bearer_len], "Bearer "))
        {
            return null;
        }
        token = header.value[bearer_len..];
    }
    return token;
}

fn respondInvalidUser(request: *std.http.Server.Request) !void {
    try respondJson(
        request,
        .unauthorized,
        "{\"error\":\"invalid username or password\"}",
    );
}

fn respondUnauthorized(request: *std.http.Server.Request) !void {
    try request.respond("{\"error\":\"authentication required\"}", .{
        .status = .unauthorized,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "www-authenticate", .value = "Bearer" },
        },
    });
}

fn respondTooLarge(request: *std.http.Server.Request) !void {
    try respondJson(
        request,
        .payload_too_large,
        "{\"error\":\"request body is too large\"}",
    );
}

fn listNotes(request: *std.http.Server.Request, app: *App, arena: Allocator) !void {
    const notes = try queryNotes(app, arena);
    try respondValue(request, arena, .ok, notes);
}

fn getNote(request: *std.http.Server.Request, app: *App, arena: Allocator, id: i32) !void {
    const note = (try queryNote(app, arena, @embedFile("sql/get_note.sql"), "get_note", .{id})) orelse {
        return respondJson(request, .not_found, "{\"error\":\"note not found\"}");
    };
    try respondValue(request, arena, .ok, note);
}

fn createNote(request: *std.http.Server.Request, app: *App, arena: Allocator) !void {
    const text = (try readNoteText(request, arena)) orelse return;

    const note = (try queryNote(app, arena, @embedFile("sql/create_note.sql"), "create_note", .{text})) orelse
        return error.QueryFailed;
    try respondValue(request, arena, .created, note);
}

fn updateNote(request: *std.http.Server.Request, app: *App, arena: Allocator, id: i32) !void {
    const text = (try readNoteText(request, arena)) orelse return;

    const note = (try queryNote(app, arena, @embedFile("sql/update_note.sql"), "update_note", .{ text, id })) orelse {
        return respondJson(request, .not_found, "{\"error\":\"note not found\"}");
    };
    try respondValue(request, arena, .ok, note);
}

fn deleteNote(request: *std.http.Server.Request, app: *App, id: i32) !void {
    if (!try removeNote(app, id)) {
        return respondJson(request, .not_found, "{\"error\":\"note not found\"}");
    }
    try respondJson(request, .ok, "{\"deleted\":true}");
}

/// Reads a note's raw text body. If it's empty or too large, sends the error
/// response and returns null.
fn readNoteText(request: *std.http.Server.Request, arena: Allocator) !?[]const u8 {
    const text = readBody(request, arena) catch |err| switch (err) {
        error.BodyTooLarge => {
            try respondTooLarge(request);
            return null;
        },
        else => return err,
    };

    if (text.len == 0) {
        try respondJson(request, .bad_request, "{\"error\":\"request body is empty\"}");
        return null;
    }
    return text;
}

fn readBody(request: *std.http.Server.Request, arena: Allocator) ![]u8 {
    if (request.head.content_length) |length| {
        if (length > max_body_len) return error.BodyTooLarge;
    }

    // One byte more than allowed, to tell a full body from a too-large one.
    const body = try arena.alloc(u8, max_body_len + 1);
    var transfer_buffer: [1024]u8 = undefined;
    const reader = try request.readerExpectContinue(&transfer_buffer);
    const length = try reader.readSliceShort(body);
    if (length > max_body_len) {
        // Only a chunked body gets here, since it doesn't declare its length.
        // Drain it so the connection can serve the next request.
        _ = try reader.discardRemaining();
        return error.BodyTooLarge;
    }
    return body[0..length];
}

// Each query function below holds a database connection only while the query
// runs. Rows are copied into the request's arena, so the connection is back in
// the pool before the response is written. The deferred row or result deinit
// runs before the deferred release, so the connection goes back idle.

/// Returns false if the username is taken.
fn insertUser(app: *App, username: []const u8, password_hash: []const u8) !bool {
    const lease = app.pool.acquire();
    defer lease.release();

    const inserted = try lease.conn.execOpts(
        @embedFile("sql/create_user.sql"),
        .{ username, password_hash },
        .{ .cache_name = "create_user" },
    );
    return (inserted orelse 0) > 0;
}

fn passwordHash(app: *App, arena: Allocator, username: []const u8) !?[]const u8 {
    const lease = app.pool.acquire();
    defer lease.release();

    var row = (try lease.conn.rowOpts(
        @embedFile("sql/get_user.sql"),
        .{username},
        .{ .cache_name = "get_user" },
    )) orelse return null;
    defer row.deinit() catch {};

    return try arena.dupe(u8, try row.get([]const u8, 0));
}

/// Runs a query that returns at most one `id, text` row.
fn queryNote(
    app: *App,
    arena: Allocator,
    sql: []const u8,
    cache_name: []const u8,
    values: anytype,
) !?Note {
    const lease = app.pool.acquire();
    defer lease.release();

    var row = (try lease.conn.rowOpts(sql, values, .{ .cache_name = cache_name })) orelse
        return null;
    defer row.deinit() catch {};

    return .{
        .id = try row.get(i32, 0),
        .text = try arena.dupe(u8, try row.get([]const u8, 1)),
    };
}

fn queryNotes(app: *App, arena: Allocator) ![]const Note {
    const lease = app.pool.acquire();
    defer lease.release();

    var result = try lease.conn.queryOpts(@embedFile("sql/list_notes.sql"), .{}, .{ .cache_name = "list_notes" });
    defer result.deinit();

    var notes: std.ArrayList(Note) = .empty;
    while (try result.next()) |row| {
        try notes.append(arena, .{
            .id = try row.get(i32, 0),
            .text = try arena.dupe(u8, try row.get([]const u8, 1)),
        });
    }
    return notes.items;
}

/// Returns false if there was no such note.
fn removeNote(app: *App, id: i32) !bool {
    const lease = app.pool.acquire();
    defer lease.release();

    const affected = try lease.conn.execOpts(@embedFile("sql/delete_note.sql"), .{id}, .{
        .cache_name = "delete_note",
    });
    return (affected orelse 0) > 0;
}

fn respondJson(
    request: *std.http.Server.Request,
    status: std.http.Status,
    body: []const u8,
) !void {
    try request.respond(body, .{
        .status = status,
        .extra_headers = json_headers,
    });
}

/// Serializes `value` as the JSON response body.
fn respondValue(
    request: *std.http.Server.Request,
    arena: Allocator,
    status: std.http.Status,
    value: anytype,
) !void {
    const body = try std.fmt.allocPrint(arena, "{f}", .{json.fmt(value, .{})});
    try respondJson(request, status, body);
}

test parseNoteId {
    try std.testing.expectEqual(@as(?i32, 42), parseNoteId("42"));
    try std.testing.expectEqual(@as(?i32, 2147483647), parseNoteId("2147483647"));
    try std.testing.expectEqual(@as(?i32, null), parseNoteId(""));
    try std.testing.expectEqual(@as(?i32, null), parseNoteId("+1"));
    try std.testing.expectEqual(@as(?i32, null), parseNoteId("-1"));
    try std.testing.expectEqual(@as(?i32, null), parseNoteId("1_0"));
    try std.testing.expectEqual(@as(?i32, null), parseNoteId("2147483648"));
}

test {
    _ = jwt;
    _ = ConnPool;
}
