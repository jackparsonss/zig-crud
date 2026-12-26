//! One event loop on one thread.
//!
//! Each worker has its own epoll instance, its own listening socket (with
//! SO_REUSEPORT the kernel spreads new connections across the workers) and
//! its own share of the Postgres connections. Workers share only the pool of
//! threads that check passwords. Nothing in the loop blocks: a request
//! waiting for Postgres or for Argon2 is parked, and the thread serves other
//! connections until epoll reports the answer.

const Worker = @This();

const std = @import("std");
const pg = @import("pg");

const auth = @import("../auth.zig");
const jwt = @import("../jwt.zig");
const http = @import("http.zig");
const PasswordPool = @import("PasswordPool.zig");
const PgConn = @import("PgConn.zig");
const sys = @import("sys.zig");

const linux = std.os.linux;
const json = std.json;
const Allocator = std.mem.Allocator;

/// Settings every worker shares.
pub const Config = struct {
    io: std.Io,
    gpa: Allocator,
    jwt_secret: []const u8,
    pg_connect: pg.Conn.Opts,
    pg_auth: pg.Conn.AuthOpts,
    passwords: *PasswordPool,
};

/// Room for a request's head and body. Bigger requests are refused.
const in_capacity = 8 * 1024;

/// How much memory a connection's arena keeps between requests.
const arena_retain_limit = 64 * 1024;

/// What an epoll event is about, kept in the low bits of its pointer.
const Source = enum(u2) { listener, wake, client, pg };

const Client = struct {
    worker: *Worker,
    fd: sys.fd_t,
    state: State = .idle,
    /// The socket is closed and the struct is freed after this batch of
    /// events, in case a later event in the batch points at it.
    closed: bool = false,
    /// epoll reported data that hasn't all been read yet.
    readable: bool = false,

    /// Bytes read but not handled yet are in[start..end].
    in: [in_capacity]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    /// Body bytes of a too-large request still to skip.
    discard: u64 = 0,
    body_buffer: [http.max_body_len + 1]u8 = undefined,

    /// The response being sent, kept between requests to reuse its memory.
    out: std.ArrayList(u8) = .empty,
    sent: usize = 0,

    /// Everything one request allocates. Reset after each response.
    arena: std.heap.ArenaAllocator,

    // The request in progress.
    method: std.http.Method = .GET,
    version: std.http.Version = .@"HTTP/1.1",
    keep_alive: bool = true,
    continue_sent: bool = false,
    /// What to do when the query or password job finishes.
    step: Step = .none,
    query: PgConn.Query = .{},
    username: []const u8 = "",
    password: []const u8 = "",
    password_hash: []const u8 = "",
    hash_buffer: [auth.password_hash_buffer_size]u8 = undefined,
    job: PasswordPool.Job = .{ .run = runJob },
    /// Set by the password job, on another thread.
    job_hash: ?[]const u8 = null,
    job_verified: bool = false,

    /// Links the client into the queue for a Postgres connection, the list
    /// of finished password jobs, or the list of clients to free.
    next: ?*Client = null,

    const State = enum {
        /// Reading or handling a request.
        idle,
        /// Parked until a query or password job finishes.
        waiting,
        /// The socket couldn't take the whole response yet.
        writing,
    };
};

/// What a parked request does next.
const Step = enum {
    none,
    get_note,
    list_notes,
    create_note,
    update_note,
    delete_note,
    register_hash,
    register_insert,
    login_lookup,
    login_verify,
};

const Note = struct {
    id: i32,
    text: []const u8,
};

const User = struct {
    username: []const u8,
    password: []const u8,
};

config: *const Config,
epoll_fd: sys.fd_t,
listener: sys.fd_t,
/// An eventfd that password jobs on other threads write to when they finish.
wake_fd: sys.fd_t,
clients: std.heap.MemoryPool(Client),
/// Closed clients to free at the end of the batch.
dead: ?*Client,
pg_conns: []PgConn,
/// Postgres connections with no query in flight.
idle_pg: std.ArrayList(*PgConn),
/// Requests waiting for a Postgres connection, oldest first.
queue_head: ?*Client,
queue_tail: ?*Client,
broken_pg: usize,
/// When to try reopening broken Postgres connections, in ms.
retry_at: i64,
/// Finished password jobs, pushed by other threads.
jobs_done: std.atomic.Value(?*Client),

/// Sets up the worker. `listener` must already be bound and listening.
pub fn init(w: *Worker, config: *const Config, listener: sys.fd_t, pg_count: usize) !void {
    const gpa = config.gpa;
    w.* = .{
        .config = config,
        .epoll_fd = @intCast(try sys.setup(linux.epoll_create1(linux.EPOLL.CLOEXEC), "epoll_create1")),
        .listener = listener,
        .wake_fd = undefined,
        .clients = .empty,
        .dead = null,
        .pg_conns = try gpa.alloc(PgConn, pg_count),
        .idle_pg = try .initCapacity(gpa, pg_count),
        .queue_head = null,
        .queue_tail = null,
        .broken_pg = 0,
        .retry_at = 0,
        .jobs_done = .init(null),
    };
    w.wake_fd = @intCast(try sys.setup(linux.eventfd(0, linux.EFD.NONBLOCK | linux.EFD.CLOEXEC), "eventfd"));
    try sys.watch(w.epoll_fd, w.listener, tag(.listener, null));
    try sys.watch(w.epoll_fd, w.wake_fd, tag(.wake, null));
    for (w.pg_conns) |*conn| {
        try conn.open(config.io, gpa, config.pg_connect, config.pg_auth);
        try sys.watch(w.epoll_fd, conn.fd, tag(.pg, conn));
        w.idle_pg.appendAssumeCapacity(conn);
    }
}

pub fn run(w: *Worker) void {
    var events: [256]linux.epoll_event = undefined;
    while (true) {
        const timeout: i32 = if (w.broken_pg > 0) 1000 else -1;
        const count = sys.check(linux.epoll_wait(w.epoll_fd, &events, events.len, timeout)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => {
                std.debug.print("epoll_wait failed: {t}\n", .{err});
                return;
            },
        };
        for (events[0..count]) |event| {
            const ptr: usize = @intCast(event.data.u64 & ~@as(u64, 3));
            switch (@as(Source, @fromBackingInt(@intCast(event.data.u64 & 3)))) {
                .listener => w.acceptAll(),
                .wake => w.finishJobs(),
                .client => w.onClient(@ptrFromInt(ptr), event.events),
                .pg => w.onPg(@ptrFromInt(ptr), event.events),
            }
        }
        if (w.broken_pg > 0) w.reconnect();
        w.freeDead();
    }
}

fn tag(source: Source, ptr: ?*anyopaque) u64 {
    return @as(u64, @intFromPtr(ptr)) | @backingInt(source);
}

// --- Connections ---

fn acceptAll(w: *Worker) void {
    while (true) {
        const rc = linux.accept4(w.listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
        const fd: sys.fd_t = @intCast(sys.check(rc) catch |err| switch (err) {
            error.WouldBlock => return,
            error.Interrupted, error.Closed => continue,
            error.Failed => {
                // For example, out of file descriptors. The connection waits
                // in the backlog until the next one arrives.
                std.debug.print("failed to accept a connection: {t}\n", .{linux.errno(rc)});
                return;
            },
        });
        w.addClient(fd) catch |err| {
            std.debug.print("failed to set up a connection: {t}\n", .{err});
            sys.close(fd);
        };
    }
}

fn addClient(w: *Worker, fd: sys.fd_t) !void {
    try sys.setOption(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, 1);
    const c = try w.clients.create(w.config.gpa);
    c.* = .{ .worker = w, .fd = fd, .arena = .init(w.config.gpa) };
    sys.watch(w.epoll_fd, fd, tag(.client, c)) catch |err| {
        w.clients.destroy(c);
        return err;
    };
}

fn onClient(w: *Worker, c: *Client, events: u32) void {
    if (c.closed) return;
    if (events & (linux.EPOLL.IN | linux.EPOLL.RDHUP | linux.EPOLL.HUP | linux.EPOLL.ERR) != 0) {
        c.readable = true;
    }
    switch (c.state) {
        .idle => w.serve(c),
        .writing => {
            w.flush(c);
            w.serve(c);
        },
        // The next request, or the hang-up, is read after this one. But a
        // password job that hasn't started isn't worth starting for a client
        // that gave up.
        .waiting => if (events & (linux.EPOLL.RDHUP | linux.EPOLL.HUP | linux.EPOLL.ERR) != 0 and
            (c.step == .register_hash or c.step == .login_verify) and
            w.config.passwords.cancel(&c.job))
        {
            c.state = .idle;
            w.close(c);
        },
    }
}

/// Closes the socket now. The struct is freed after the batch of events.
fn close(w: *Worker, c: *Client) void {
    std.debug.assert(c.state != .waiting);
    if (c.closed) return;
    c.closed = true;
    sys.close(c.fd);
    c.next = w.dead;
    w.dead = c;
}

fn freeDead(w: *Worker) void {
    while (w.dead) |c| {
        w.dead = c.next;
        c.arena.deinit();
        c.out.deinit(w.config.gpa);
        w.clients.destroy(c);
    }
}

/// Reads more of the client's requests. Returns false when there's nothing
/// to read until epoll reports more, or the connection closed.
fn read(w: *Worker, c: *Client) bool {
    if (!c.readable) return false;
    if (c.start == c.end) {
        c.start = 0;
        c.end = 0;
    } else if (c.start > 0) {
        const rest = c.end - c.start;
        std.mem.copyForwards(u8, c.in[0..rest], c.in[c.start..c.end]);
        c.start = 0;
        c.end = rest;
    }
    const space = c.in[c.end..];
    if (space.len == 0) return false;
    while (true) {
        const n = sys.read(c.fd, space) catch |err| switch (err) {
            error.WouldBlock => {
                c.readable = false;
                return false;
            },
            error.Interrupted => continue,
            else => {
                w.close(c);
                return false;
            },
        };
        if (n == 0) {
            // The client is done.
            w.close(c);
            return false;
        }
        c.end += n;
        // A short read emptied the socket. Edge-triggered epoll reports the
        // next arrival, so there's no need to read again just to see EAGAIN.
        if (n < space.len) c.readable = false;
        return true;
    }
}

/// Handles the client's requests until one has to wait: for more bytes, for
/// Postgres or a password job, or for room to send the response.
fn serve(w: *Worker, c: *Client) void {
    while (!c.closed and c.state == .idle) {
        if (c.discard > 0) {
            const skip: usize = @intCast(@min(c.discard, c.end - c.start));
            c.start += skip;
            c.discard -= skip;
            if (c.discard > 0) {
                if (!w.read(c)) return;
                continue;
            }
        }
        const full = c.start == 0 and c.end == c.in.len;
        switch (http.parse(c.in[c.start..c.end], &c.body_buffer, full)) {
            .request => |request| {
                c.start += request.consumed;
                c.discard = request.discard;
                w.handle(c, request);
            },
            .incomplete => |incomplete| {
                if (incomplete.expect_continue and !c.continue_sent) {
                    // Tiny, and the socket is idle: it goes out whole.
                    c.continue_sent = true;
                    const n = sys.send(c.fd, "HTTP/1.1 100 Continue\r\n\r\n") catch 0;
                    if (n != "HTTP/1.1 100 Continue\r\n\r\n".len) return w.close(c);
                }
                if (!w.read(c)) return;
            },
            .invalid => {
                std.debug.print("failed to read request: not valid HTTP/1.1\n", .{});
                return w.close(c);
            },
        }
    }
}

// --- Responses ---

fn respond(w: *Worker, c: *Client, status: std.http.Status, body: []const u8) void {
    w.respondHeaders(c, status, "", body);
}

fn respondHeaders(w: *Worker, c: *Client, status: std.http.Status, extra_headers: []const u8, body: []const u8) void {
    http.writeResponse(&c.out, w.config.gpa, c.version, status, c.keep_alive, extra_headers, body, c.method != .HEAD) catch {
        c.state = .idle;
        return w.close(c);
    };
    c.state = .writing;
    w.flush(c);
}

/// Serializes `value` as the JSON response body.
fn respondValue(w: *Worker, c: *Client, status: std.http.Status, value: anytype) !void {
    const body = try std.fmt.allocPrint(c.arena.allocator(), "{f}", .{json.fmt(value, .{})});
    w.respond(c, status, body);
}

/// Answers 500 and closes the connection, as the threaded server does.
fn fail(w: *Worker, c: *Client, err: anyerror) void {
    std.debug.print("failed to serve {t} request: {t}\n", .{ c.method, err });
    c.keep_alive = false;
    w.respond(c, .internal_server_error, "{\"error\":\"internal server error\"}");
}

fn flush(w: *Worker, c: *Client) void {
    while (c.sent < c.out.items.len) {
        const n = sys.send(c.fd, c.out.items[c.sent..]) catch |err| switch (err) {
            error.WouldBlock => return,
            error.Interrupted => continue,
            else => {
                c.state = .idle;
                return w.close(c);
            },
        };
        c.sent += n;
    }
    c.sent = 0;
    if (c.out.capacity > arena_retain_limit) {
        c.out.clearAndFree(w.config.gpa);
    } else {
        c.out.clearRetainingCapacity();
    }
    _ = c.arena.reset(.{ .retain_with_limit = arena_retain_limit });
    c.state = .idle;
    c.step = .none;
    if (!c.keep_alive) w.close(c);
}

// --- Routing ---

fn handle(w: *Worker, c: *Client, request: http.Request) void {
    c.method = request.head.method;
    c.version = request.head.version;
    c.keep_alive = request.head.keep_alive and !request.close;
    c.continue_sent = false;
    if (request.head.expect) |expect| {
        // The client holds back the body until it hears 100 Continue. A body
        // that isn't wanted never comes, so it can't be skipped either.
        if (request.discard > 0) c.keep_alive = false;
        if (!std.ascii.eqlIgnoreCase(expect, "100-continue")) {
            c.keep_alive = false;
            return w.respond(c, .expectation_failed, "{\"error\":\"expectation failed\"}");
        }
    }
    w.route(c, request) catch |err| w.fail(c, err);
}

fn route(w: *Worker, c: *Client, request: http.Request) !void {
    const method = request.head.method;
    const target = request.head.target;
    // Routes match on the path alone, so a query string doesn't change them.
    const path = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len];

    if (std.mem.eql(u8, path, "/user")) {
        return switch (method) {
            .POST => w.register(c, request),
            else => w.respond(c, .method_not_allowed, "{\"error\":\"method not allowed\"}"),
        };
    }

    if (std.mem.eql(u8, path, "/login")) {
        return switch (method) {
            .POST => w.login(c, request),
            else => w.respond(c, .method_not_allowed, "{\"error\":\"method not allowed\"}"),
        };
    }

    const token = bearerToken(request.head_bytes) orelse return w.respondUnauthorized(c);
    const now = std.Io.Clock.real.now(w.config.io).toSeconds();
    const claims = jwt.verifyToken(c.arena.allocator(), w.config.jwt_secret, token, now) catch
        return w.respondUnauthorized(c);

    if (std.mem.eql(u8, path, "/whoami")) {
        return switch (method) {
            .GET => w.respondValue(c, .ok, .{
                .username = claims.sub,
                .issued_at = claims.iat,
                .expires_at = claims.exp,
            }),
            else => w.respond(c, .method_not_allowed, "{\"error\":\"method not allowed\"}"),
        };
    }

    if (std.mem.eql(u8, path, "/notes")) {
        return switch (method) {
            .GET => w.query(c, .list_notes, .list_notes, &.{}),
            .POST => {
                const text = w.noteText(c, request) orelse return;
                try w.query(c, .create_note, .create_note, &.{.{ .text = text }});
            },
            else => w.respond(c, .method_not_allowed, "{\"error\":\"method not allowed\"}"),
        };
    }

    if (std.mem.startsWith(u8, path, "/notes/")) {
        const id = parseNoteId(path["/notes/".len..]) orelse
            return w.respond(c, .bad_request, "{\"error\":\"invalid note id\"}");

        return switch (method) {
            .GET => w.query(c, .get_note, .get_note, &.{.{ .int4 = id }}),
            .PUT => {
                const text = w.noteText(c, request) orelse return;
                try w.query(c, .update_note, .update_note, &.{ .{ .text = text }, .{ .int4 = id } });
            },
            .DELETE => w.query(c, .delete_note, .delete_note, &.{.{ .int4 = id }}),
            else => w.respond(c, .method_not_allowed, "{\"error\":\"method not allowed\"}"),
        };
    }

    return w.respond(c, .not_found, "{\"error\":\"not found\"}");
}

/// Note ids are plain decimal digits that fit the `integer` column. parseInt
/// alone would also accept a sign and `_` separators.
fn parseNoteId(text: []const u8) ?i32 {
    if (text.len == 0) return null;
    for (text) |ch| {
        if (!std.ascii.isDigit(ch)) return null;
    }
    return std.fmt.parseInt(i32, text, 10) catch null;
}

fn bearerToken(head_bytes: []const u8) ?[]const u8 {
    var token: ?[]const u8 = null;
    var headers: std.http.HeaderIterator = .init(head_bytes);
    const bearer_len = "Bearer ".len;
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "authorization")) continue;
        if (token != null) return null;
        if (header.value.len <= bearer_len or
            !std.ascii.eqlIgnoreCase(header.value[0..bearer_len], "Bearer "))
        {
            return null;
        }
        token = header.value[bearer_len..];
    }
    return token;
}

fn respondUnauthorized(w: *Worker, c: *Client) void {
    w.respondHeaders(c, .unauthorized, "www-authenticate: Bearer\r\n", "{\"error\":\"authentication required\"}");
}

fn respondInvalidUser(w: *Worker, c: *Client) void {
    w.respond(c, .unauthorized, "{\"error\":\"invalid username or password\"}");
}

/// Returns a note's raw text body. If it's empty or too large, sends the
/// error response and returns null.
fn noteText(w: *Worker, c: *Client, request: http.Request) ?[]const u8 {
    if (request.body_too_large) {
        w.respond(c, .payload_too_large, "{\"error\":\"request body is too large\"}");
        return null;
    }
    if (request.body.len == 0) {
        w.respond(c, .bad_request, "{\"error\":\"request body is empty\"}");
        return null;
    }
    return request.body;
}

/// Reads a `{"username": ..., "password": ...}` body into the client. If
/// it's invalid, sends the error response and returns false.
fn readCredentials(w: *Worker, c: *Client, request: http.Request) bool {
    if (request.body_too_large) {
        w.respond(c, .payload_too_large, "{\"error\":\"request body is too large\"}");
        return false;
    }
    // alloc_always: a password job reads these on another thread, so they
    // mustn't point into the input buffer.
    const user = json.parseFromSliceLeaky(User, c.arena.allocator(), request.body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch {
        w.respond(c, .bad_request, "{\"error\":\"invalid credentials payload\"}");
        return false;
    };
    if (user.username.len == 0 or user.password.len == 0) {
        w.respond(c, .bad_request, "{\"error\":\"username and password are required\"}");
        return false;
    }
    c.username = user.username;
    c.password = user.password;
    return true;
}

fn register(w: *Worker, c: *Client, request: http.Request) void {
    if (!w.readCredentials(c, request)) return;
    w.startJob(c, .register_hash);
}

fn login(w: *Worker, c: *Client, request: http.Request) !void {
    if (!w.readCredentials(c, request)) return;
    try w.query(c, .login_lookup, .get_user, &.{.{ .text = c.username }});
}

// --- Postgres ---

/// Parks the request until `statement` has run. `step` says what to do with
/// the result.
fn query(w: *Worker, c: *Client, step: Step, statement: PgConn.Statement, params: []const PgConn.Param) !void {
    if (w.broken_pg == w.pg_conns.len) return error.DatabaseUnavailable;
    c.query = try .init(c.arena.allocator(), statement, params);
    c.step = step;
    c.state = .waiting;
    if (w.idle_pg.pop()) |conn| {
        w.startQuery(conn, c);
    } else {
        // Every connection is busy: wait in line, as with the other pools.
        c.next = null;
        if (w.queue_tail) |tail| tail.next = c else w.queue_head = c;
        w.queue_tail = c;
    }
}

fn startQuery(w: *Worker, conn: *PgConn, c: *Client) void {
    conn.start(&c.query) catch |err| w.breakPg(conn, err);
}

fn onPg(w: *Worker, conn: *PgConn, events: u32) void {
    if (conn.broken) return;
    if (events & linux.EPOLL.OUT != 0) {
        conn.flush() catch |err| return w.breakPg(conn, err);
    }
    if (events & (linux.EPOLL.IN | linux.EPOLL.RDHUP | linux.EPOLL.HUP | linux.EPOLL.ERR) == 0) return;
    const done = conn.onReadable(w.config.gpa) catch |err| return w.breakPg(conn, err);
    if (done) |q| {
        // Give Postgres its next query before answering this one, so it
        // works while this thread writes the response.
        w.releasePg(conn);
        const c: *Client = @fieldParentPtr("query", q);
        w.queryDone(c);
    }
}

fn releasePg(w: *Worker, conn: *PgConn) void {
    if (w.queue_head) |next| {
        w.queue_head = next.next;
        if (w.queue_head == null) w.queue_tail = null;
        next.next = null;
        w.startQuery(conn, next);
    } else {
        w.idle_pg.appendAssumeCapacity(conn);
    }
}

fn queryDone(w: *Worker, c: *Client) void {
    c.state = .idle;
    w.afterQuery(c) catch |err| w.fail(c, err);
    w.serve(c);
}

fn afterQuery(w: *Worker, c: *Client) !void {
    const q = &c.query;
    if (q.failure) |message| {
        std.debug.print("query failed: {s}\n", .{message});
        return error.QueryFailed;
    }
    switch (c.step) {
        .get_note, .update_note => {
            if (q.rows.items.len == 0) return w.respond(c, .not_found, "{\"error\":\"note not found\"}");
            try w.respondValue(c, .ok, try readNote(q.rows.items[0]));
        },
        .create_note => {
            if (q.rows.items.len == 0) return error.QueryFailed;
            try w.respondValue(c, .created, try readNote(q.rows.items[0]));
        },
        .list_notes => {
            const notes = try c.arena.allocator().alloc(Note, q.rows.items.len);
            for (notes, q.rows.items) |*note, row| note.* = try readNote(row);
            try w.respondValue(c, .ok, notes);
        },
        .delete_note => {
            if (q.affected == 0) return w.respond(c, .not_found, "{\"error\":\"note not found\"}");
            w.respond(c, .ok, "{\"deleted\":true}");
        },
        .login_lookup => {
            if (q.rows.items.len == 0) return w.respondInvalidUser(c);
            c.password_hash = (try PgConn.column(q.rows.items[0], 0)) orelse return error.QueryFailed;
            // The database connection is already back in the pool: Argon2id
            // takes tens of milliseconds and doesn't need it.
            w.startJob(c, .login_verify);
        },
        .register_insert => {
            if (q.affected == 0) return w.respond(c, .conflict, "{\"error\":\"username already exists\"}");
            try w.respondValue(c, .created, .{ .username = c.username });
        },
        .none, .register_hash, .login_verify => unreachable,
    }
}

fn readNote(row: []const u8) !Note {
    return .{
        .id = try PgConn.int4((try PgConn.column(row, 0)) orelse return error.QueryFailed),
        .text = (try PgConn.column(row, 1)) orelse return error.QueryFailed,
    };
}

/// Takes a broken connection out of service and fails its query. It's
/// reopened at the end of the batch.
fn breakPg(w: *Worker, conn: *PgConn, err: anyerror) void {
    if (conn.broken) return;
    std.debug.print("postgres connection failed: {t}\n", .{err});
    const in_flight = conn.query;
    if (in_flight == null) {
        // An idle connection: take it out of the idle list.
        const index = std.mem.findScalar(*PgConn, w.idle_pg.items, conn).?;
        _ = w.idle_pg.swapRemove(index);
    }
    conn.close(w.config.gpa);
    w.broken_pg += 1;
    w.retry_at = 0;
    if (in_flight) |q| {
        const c: *Client = @fieldParentPtr("query", q);
        c.state = .idle;
        w.fail(c, err);
        w.serve(c);
    }
    if (w.broken_pg == w.pg_conns.len) {
        // Nothing left to run the queued queries on.
        while (w.queue_head) |c| {
            w.queue_head = c.next;
            c.next = null;
            c.state = .idle;
            w.fail(c, error.DatabaseUnavailable);
            w.serve(c);
        }
        w.queue_tail = null;
    }
}

/// Reopens broken Postgres connections, at most once a second. This blocks
/// the loop for the login, but only after a failure.
fn reconnect(w: *Worker) void {
    const now = std.Io.Clock.awake.now(w.config.io).toMilliseconds();
    if (now < w.retry_at) return;
    for (w.pg_conns) |*conn| {
        if (!conn.broken) continue;
        conn.open(w.config.io, w.config.gpa, w.config.pg_connect, w.config.pg_auth) catch |err| {
            std.debug.print("failed to reopen a postgres connection: {t}\n", .{err});
            break;
        };
        sys.watch(w.epoll_fd, conn.fd, tag(.pg, conn)) catch |err| {
            conn.close(w.config.gpa);
            std.debug.print("failed to watch a postgres connection: {t}\n", .{err});
            break;
        };
        w.broken_pg -= 1;
        w.releasePg(conn);
    }
    w.retry_at = now + 1000;
}

// --- Password jobs ---

/// Runs Argon2id on another thread, as Go's goroutines and tokio's
/// spawn_blocking do: it takes tens of milliseconds of CPU, which would
/// hold up every other connection on this loop.
fn startJob(w: *Worker, c: *Client, step: Step) void {
    c.step = step;
    c.state = .waiting;
    w.config.passwords.add(&c.job);
}

/// Runs on one of the password pool's threads.
fn runJob(job: *PasswordPool.Job) void {
    const c: *Client = @fieldParentPtr("job", job);
    const w = c.worker;
    const gpa = w.config.gpa;
    const io = w.config.io;
    switch (c.step) {
        .register_hash => c.job_hash = auth.hashPassword(gpa, io, c.password, &c.hash_buffer) catch null,
        .login_verify => c.job_verified = auth.verifyPassword(gpa, io, c.password_hash, c.password),
        else => unreachable,
    }
    // Hand the client back to the loop and wake it.
    var head = w.jobs_done.load(.monotonic);
    while (true) {
        c.next = head;
        head = w.jobs_done.cmpxchgWeak(head, c, .release, .monotonic) orelse break;
    }
    const one: u64 = 1;
    _ = linux.write(w.wake_fd, std.mem.asBytes(&one), @sizeOf(u64));
}

fn finishJobs(w: *Worker) void {
    var count: u64 = undefined;
    _ = linux.read(w.wake_fd, std.mem.asBytes(&count), @sizeOf(u64));
    var list = w.jobs_done.swap(null, .acquire);
    while (list) |c| {
        list = c.next;
        c.next = null;
        c.state = .idle;
        w.afterJob(c) catch |err| w.fail(c, err);
        w.serve(c);
    }
}

fn afterJob(w: *Worker, c: *Client) !void {
    switch (c.step) {
        .register_hash => {
            const hash = c.job_hash orelse return error.HashFailed;
            try w.query(c, .register_insert, .create_user, &.{ .{ .text = c.username }, .{ .text = hash } });
        },
        .login_verify => {
            if (!c.job_verified) return w.respondInvalidUser(c);
            const now = std.Io.Clock.real.now(w.config.io).toSeconds();
            const token = try jwt.issueToken(c.arena.allocator(), w.config.jwt_secret, c.username, now);
            try w.respondValue(c, .ok, .{
                .token = token,
                .token_type = "Bearer",
                .expires_in = jwt.token_lifetime_seconds,
            });
        },
        else => unreachable,
    }
}

test parseNoteId {
    try std.testing.expectEqual(@as(?i32, 42), parseNoteId("42"));
    try std.testing.expectEqual(@as(?i32, null), parseNoteId("+1"));
    try std.testing.expectEqual(@as(?i32, null), parseNoteId("2147483648"));
}

test bearerToken {
    try std.testing.expectEqualStrings("abc", bearerToken("GET / HTTP/1.1\r\nAuthorization: bearer abc\r\n\r\n").?);
    try std.testing.expectEqual(null, bearerToken("GET / HTTP/1.1\r\nauthorization: Basic abc\r\n\r\n"));
    try std.testing.expectEqual(null, bearerToken("GET / HTTP/1.1\r\nauthorization: Bearer a\r\nauthorization: Bearer a\r\n\r\n"));
}
