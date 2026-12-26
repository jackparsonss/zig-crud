//! A Postgres connection driven by the event loop.
//!
//! pg.zig opens the connection and logs in. That blocks, but it only happens
//! at startup and on a reconnect. After that this file speaks Postgres's wire
//! protocol itself on the non-blocking socket: every statement is prepared
//! once at login, a query is a single write of Bind, Execute and Sync, and
//! the replies are parsed whenever epoll says they've arrived. Like the
//! other servers' pools, a connection runs one query at a time.

const PgConn = @This();

const std = @import("std");
const pg = @import("pg");

const sys = @import("sys.zig");

const Allocator = std.mem.Allocator;

/// Every connection prepares these at login, named after the enum.
pub const Statement = enum {
    get_note,
    list_notes,
    create_note,
    update_note,
    delete_note,
    get_user,
    create_user,

    fn sql(statement: Statement) []const u8 {
        return switch (statement) {
            inline else => |s| @embedFile("../sql/" ++ @tagName(s) ++ ".sql"),
        };
    }

    /// Parameter types, so parameters can be sent in binary.
    fn paramTypes(statement: Statement) []const u32 {
        return switch (statement) {
            .get_note, .delete_note => &.{int4_oid},
            .list_notes => &.{},
            .create_note, .get_user => &.{text_oid},
            .update_note => &.{ text_oid, int4_oid },
            .create_user => &.{ text_oid, text_oid },
        };
    }
};

const int4_oid = 23;
const text_oid = 25;

pub const Param = union(enum) {
    int4: i32,
    text: []const u8,
};

/// A query and, once Postgres has answered, its result. It belongs to the
/// request that runs it, and rows are copied into that request's arena.
pub const Query = struct {
    /// Bind, Execute and Sync, ready to send.
    message: []const u8 = &.{},
    arena: Allocator = undefined,
    /// The body of each DataRow message. Read columns with `column`.
    rows: std.ArrayList([]const u8) = .empty,
    /// From the command tag: how many rows were inserted, updated or deleted.
    affected: u64 = 0,
    /// Postgres's error message, if the query failed.
    failure: ?[]const u8 = null,

    pub fn init(arena: Allocator, statement: Statement, params: []const Param) !Query {
        return .{ .arena = arena, .message = try encode(arena, statement, params) };
    }
};

/// The socket, which pg.zig still owns: `conn.deinit` closes it.
fd: sys.fd_t,
conn: pg.Conn,
/// Replies from Postgres. Grows if a single message doesn't fit.
in: []u8,
in_start: usize,
in_end: usize,
/// The part of the current query's message the socket hasn't taken yet.
out: []const u8,
/// The query in flight, if any.
query: ?*Query,
/// epoll reported data that hasn't all been read yet.
readable: bool,
/// The connection failed and is waiting to be reopened.
broken: bool,

/// Opens a connection, logs in and prepares every statement. Initializes
/// `self` in place, since pg.Conn shouldn't move once it's open.
pub fn open(
    self: *PgConn,
    io: std.Io,
    gpa: Allocator,
    connect_opts: pg.Conn.Opts,
    auth_opts: pg.Conn.AuthOpts,
) !void {
    // Until everything below has worked.
    self.broken = true;
    self.conn = try pg.Conn.open(io, gpa, connect_opts);
    errdefer self.conn.deinit();
    self.conn.auth(auth_opts) catch |err| {
        if (self.conn.err) |pg_err| std.debug.print("postgres login failed: {s}\n", .{pg_err.message});
        return err;
    };
    // From here on, everything goes through the socket directly. pg.zig
    // stops reading at the ReadyForQuery that ends the login, so nothing of
    // Postgres's may be left in its buffer.
    if (self.conn._reader.pos != self.conn._reader.start) return error.UnexpectedPostgresMessage;

    self.fd = self.conn._stream.stream.socket.handle;
    self.in = try gpa.alloc(u8, 16 * 1024);
    errdefer gpa.free(self.in);
    self.in_start = 0;
    self.in_end = 0;
    self.out = &.{};
    self.query = null;
    self.readable = false;

    try self.prepareAll(gpa);
    try sys.setNonBlocking(self.fd);
    self.broken = false;
}

pub fn close(self: *PgConn, gpa: Allocator) void {
    self.conn.deinit();
    gpa.free(self.in);
    self.broken = true;
    self.query = null;
}

/// Sends `query`. The socket is empty between queries, so the whole message
/// almost always goes out at once; if not, `flush` sends the rest when epoll
/// says there's room.
pub fn start(self: *PgConn, query: *Query) sys.Error!void {
    std.debug.assert(self.query == null);
    self.query = query;
    self.out = query.message;
    try self.flush();
}

pub fn flush(self: *PgConn) sys.Error!void {
    while (self.out.len > 0) {
        const n = sys.send(self.fd, self.out) catch |err| switch (err) {
            error.WouldBlock => return,
            error.Interrupted => continue,
            else => return err,
        };
        self.out = self.out[n..];
    }
}

/// Reads and handles whatever Postgres has sent. Returns the query in
/// flight once its ReadyForQuery arrives.
pub fn onReadable(self: *PgConn, gpa: Allocator) !?*Query {
    self.readable = true;
    while (true) {
        while (try self.nextMessage(gpa)) |message| {
            if (try self.handle(message)) |query| return query;
        }
        if (!try self.fill()) return null;
    }
}

const Message = struct {
    type: u8,
    body: []const u8,
};

fn handle(self: *PgConn, message: Message) !?*Query {
    const query = self.query orelse return switch (message.type) {
        // Notices and setting changes can arrive at any time.
        'N', 'S', 'A' => null,
        // For example, an administrator ended the session.
        'E' => {
            std.debug.print("postgres: {s}\n", .{errorText(message.body)});
            return error.PostgresClosed;
        },
        else => error.UnexpectedPostgresMessage,
    };
    switch (message.type) {
        '2' => {}, // BindComplete
        'D' => try query.rows.append(query.arena, try query.arena.dupe(u8, message.body)),
        'C' => query.affected = affectedRows(message.body),
        // Postgres skips to the Sync, so ReadyForQuery still follows.
        'E' => query.failure = try query.arena.dupe(u8, errorText(message.body)),
        'I', 'N', 'S', 'A' => {}, // EmptyQueryResponse, notices, setting changes
        'Z' => {
            self.query = null;
            return query;
        },
        else => return error.UnexpectedPostgresMessage,
    }
    return null;
}

/// Returns the next whole message in the buffer, or null if more bytes are
/// needed. The body points into the buffer: handle it before reading more.
fn nextMessage(self: *PgConn, gpa: Allocator) !?Message {
    const available = self.in[self.in_start..self.in_end];
    if (available.len < 5) return null;
    const len = std.mem.readInt(u32, available[1..5], .big);
    if (len < 4) return error.UnexpectedPostgresMessage;
    const total = 1 + @as(usize, len);
    if (available.len < total) {
        if (total > self.in.len) {
            // A message bigger than the whole buffer: make room for it.
            const bigger = try gpa.alloc(u8, total);
            @memcpy(bigger[0..available.len], available);
            gpa.free(self.in);
            self.in = bigger;
            self.in_start = 0;
            self.in_end = available.len;
        }
        return null;
    }
    self.in_start += total;
    return .{ .type = available[0], .body = available[5..total] };
}

/// Reads more from the socket. Returns false if there's nothing to read
/// until epoll reports more.
fn fill(self: *PgConn) !bool {
    if (!self.readable) return false;
    if (self.in_start == self.in_end) {
        self.in_start = 0;
        self.in_end = 0;
    } else if (self.in_start > 0) {
        const rest = self.in_end - self.in_start;
        std.mem.copyForwards(u8, self.in[0..rest], self.in[self.in_start..self.in_end]);
        self.in_start = 0;
        self.in_end = rest;
    }
    const space = self.in[self.in_end..];
    while (true) {
        const n = sys.read(self.fd, space) catch |err| switch (err) {
            error.WouldBlock => {
                self.readable = false;
                return false;
            },
            error.Interrupted => continue,
            else => return err,
        };
        if (n == 0) return error.PostgresClosed;
        self.in_end += n;
        // A short read emptied the socket. Edge-triggered epoll reports the
        // next arrival, so there's no need to read again just to see EAGAIN.
        if (n < space.len) self.readable = false;
        return true;
    }
}

/// Prepares every statement, blocking: the socket isn't non-blocking yet.
fn prepareAll(self: *PgConn, gpa: Allocator) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (std.enums.values(Statement)) |statement| {
        // Parse: statement name, SQL, parameter types.
        const start_index = try beginMessage(&out, gpa, 'P');
        try out.appendSlice(gpa, @tagName(statement));
        try out.append(gpa, 0);
        try out.appendSlice(gpa, statement.sql());
        try out.append(gpa, 0);
        const types = statement.paramTypes();
        try appendInt(&out, gpa, u16, @intCast(types.len));
        for (types) |oid| try appendInt(&out, gpa, u32, oid);
        endMessage(&out, start_index);
    }
    try appendSync(&out, gpa);

    var unsent: []const u8 = out.items;
    while (unsent.len > 0) {
        const n = sys.send(self.fd, unsent) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        unsent = unsent[n..];
    }

    var failed = false;
    while (true) {
        const message = while (true) {
            if (try self.nextMessage(gpa)) |m| break m;
            self.readable = true;
            if (!try self.fill()) return error.PostgresClosed;
        };
        switch (message.type) {
            '1', 'N', 'S' => {}, // ParseComplete, notices, settings
            'E' => {
                std.debug.print("preparing statements failed: {s}\n", .{errorText(message.body)});
                failed = true;
            },
            'Z' => break,
            else => return error.UnexpectedPostgresMessage,
        }
    }
    if (failed) return error.PrepareFailed;
}

/// Encodes Bind, Execute and Sync for a prepared statement, with parameters
/// and results in binary, as pgx and tokio-postgres do.
pub fn encode(arena: Allocator, statement: Statement, params: []const Param) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;

    const bind = try beginMessage(&out, arena, 'B');
    try out.append(arena, 0); // the unnamed portal
    try out.appendSlice(arena, @tagName(statement));
    try out.append(arena, 0);
    try appendInt(&out, arena, u16, 1); // one format code for all parameters:
    try appendInt(&out, arena, u16, 1); // binary
    try appendInt(&out, arena, u16, @intCast(params.len));
    for (params) |param| switch (param) {
        .int4 => |value| {
            try appendInt(&out, arena, u32, 4);
            try appendInt(&out, arena, i32, value);
        },
        .text => |value| {
            try appendInt(&out, arena, u32, @intCast(value.len));
            try out.appendSlice(arena, value);
        },
    };
    try appendInt(&out, arena, u16, 1); // one format code for all columns:
    try appendInt(&out, arena, u16, 1); // binary
    endMessage(&out, bind);

    const execute = try beginMessage(&out, arena, 'E');
    try out.append(arena, 0); // the unnamed portal
    try appendInt(&out, arena, u32, 0); // no row limit
    endMessage(&out, execute);

    try appendSync(&out, arena);
    return out.items;
}

/// Returns column `index` of a DataRow body, or null if it's NULL.
pub fn column(row: []const u8, index: usize) !?[]const u8 {
    if (row.len < 2) return error.MalformedRow;
    const count = std.mem.readInt(u16, row[0..2], .big);
    if (index >= count) return error.MalformedRow;
    var pos: usize = 2;
    var i: usize = 0;
    while (true) : (i += 1) {
        if (pos + 4 > row.len) return error.MalformedRow;
        const len = std.mem.readInt(i32, row[pos..][0..4], .big);
        pos += 4;
        if (len < 0) {
            if (i == index) return null;
            continue;
        }
        const end = pos + @as(usize, @intCast(len));
        if (end > row.len) return error.MalformedRow;
        if (i == index) return row[pos..end];
        pos = end;
    }
}

/// Reads a binary int4 column.
pub fn int4(bytes: []const u8) !i32 {
    if (bytes.len != 4) return error.MalformedRow;
    return std.mem.readInt(i32, bytes[0..4], .big);
}

/// The row count at the end of a command tag such as "DELETE 1" or
/// "INSERT 0 1".
fn affectedRows(body: []const u8) u64 {
    const tag = std.mem.sliceTo(body, 0);
    const space = std.mem.findScalarLast(u8, tag, ' ') orelse return 0;
    return std.fmt.parseInt(u64, tag[space + 1 ..], 10) catch 0;
}

/// The human-readable message of an ErrorResponse.
fn errorText(body: []const u8) []const u8 {
    var pos: usize = 0;
    while (pos < body.len and body[pos] != 0) {
        const field = body[pos];
        const value = std.mem.sliceTo(body[pos + 1 ..], 0);
        if (field == 'M') return value;
        pos += 1 + value.len + 1;
    }
    return "unknown error";
}

fn beginMessage(out: *std.ArrayList(u8), gpa: Allocator, message_type: u8) !usize {
    const start_index = out.items.len;
    try out.append(gpa, message_type);
    try out.appendSlice(gpa, &.{ 0, 0, 0, 0 }); // the length, filled in by endMessage
    return start_index;
}

fn endMessage(out: *std.ArrayList(u8), start_index: usize) void {
    const len: u32 = @intCast(out.items.len - start_index - 1);
    std.mem.writeInt(u32, out.items[start_index + 1 ..][0..4], len, .big);
}

fn appendSync(out: *std.ArrayList(u8), gpa: Allocator) !void {
    endMessage(out, try beginMessage(out, gpa, 'S'));
}

fn appendInt(out: *std.ArrayList(u8), gpa: Allocator, comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .big);
    try out.appendSlice(gpa, &bytes);
}

test encode {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const message = try encode(arena_state.allocator(), .get_note, &.{.{ .int4 = 7 }});
    try std.testing.expectEqualSlices(u8, "B\x00\x00\x00\x20\x00get_note\x00" ++
        "\x00\x01\x00\x01" ++ "\x00\x01" ++ "\x00\x00\x00\x04\x00\x00\x00\x07" ++ "\x00\x01\x00\x01" ++
        "E\x00\x00\x00\x09\x00\x00\x00\x00\x00" ++
        "S\x00\x00\x00\x04", message);
}

test column {
    const row = "\x00\x03" ++ "\x00\x00\x00\x04\x00\x00\x00\x2a" ++ "\xff\xff\xff\xff" ++ "\x00\x00\x00\x02hi";
    try std.testing.expectEqual(42, try int4((try column(row, 0)).?));
    try std.testing.expectEqual(null, try column(row, 1));
    try std.testing.expectEqualStrings("hi", (try column(row, 2)).?);
    try std.testing.expectError(error.MalformedRow, column(row, 3));
    try std.testing.expectError(error.MalformedRow, column(row[0..12], 2));
}

test affectedRows {
    try std.testing.expectEqual(1, affectedRows("DELETE 1\x00"));
    try std.testing.expectEqual(0, affectedRows("INSERT 0 0\x00"));
    try std.testing.expectEqual(100, affectedRows("SELECT 100\x00"));
}
