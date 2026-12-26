//! A fixed set of Postgres connections, handed out without a lock.
//!
//! Under Io.Threaded every HTTP connection is an OS thread, so 256 load-test
//! connections means 256 threads on a 2-core machine. pg.zig's pool guards
//! its connection list with a mutex and a condition variable, and the server
//! also needed a semaphore in front of it. Once requests backed up, those
//! locks convoyed: each request paid several extra futex sleeps and wake-ups,
//! so the server got slower exactly when it was busiest and never caught up.
//!
//! Here a free connection is one bit in an atomic mask. Taking or returning
//! one is a single atomic operation, and a thread only sleeps when every
//! connection is busy.
const std = @import("std");
const pg = @import("pg");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const ConnPool = @This();

/// One bit per connection in a u64.
pub const max_size = 64;

io: Io,
allocator: Allocator,
connect_opts: pg.Conn.Opts,
auth_opts: pg.Conn.AuthOpts,
conns: []pg.Conn,
/// Bit i is set while conns[i] is free.
free: std.atomic.Value(u64),
/// Threads that found every connection busy and are about to sleep, or
/// asleep. A release only makes a futex call when this isn't zero.
sleepers: std.atomic.Value(u32) = .init(0),
/// Bumped by a release that has sleepers to wake. They sleep on it.
wakeups: std.atomic.Value(u32) = .init(0),

pub fn init(
    io: Io,
    allocator: Allocator,
    size: usize,
    connect_opts: pg.Conn.Opts,
    auth_opts: pg.Conn.AuthOpts,
) !*ConnPool {
    if (size == 0 or size > max_size) return error.InvalidPoolSize;

    const conns = try allocator.alloc(pg.Conn, size);
    errdefer allocator.free(conns);
    var opened: usize = 0;
    errdefer for (conns[0..opened]) |*conn| conn.deinit();
    for (conns) |*conn| {
        conn.* = try open(io, allocator, connect_opts, auth_opts);
        opened += 1;
    }

    const pool = try allocator.create(ConnPool);
    pool.* = .{
        .io = io,
        .allocator = allocator,
        .connect_opts = connect_opts,
        .auth_opts = auth_opts,
        .conns = conns,
        .free = .init(std.math.shr(u64, std.math.maxInt(u64), max_size - size)),
    };
    return pool;
}

pub fn deinit(pool: *ConnPool) void {
    for (pool.conns) |*conn| conn.deinit();
    pool.allocator.free(pool.conns);
    pool.allocator.destroy(pool);
}

fn open(io: Io, allocator: Allocator, connect_opts: pg.Conn.Opts, auth_opts: pg.Conn.AuthOpts) !pg.Conn {
    var conn = try pg.Conn.open(io, allocator, connect_opts);
    errdefer conn.deinit();
    conn.auth(auth_opts) catch |err| {
        if (conn.err) |pg_err| std.debug.print("failed to log in to Postgres: {s}\n", .{pg_err.message});
        return err;
    };
    return conn;
}

/// A connection taken from the pool. Give it back with `release` once its
/// result has been read (after `deinit` on a row or result).
pub const Lease = struct {
    pool: *ConnPool,
    index: u6,
    conn: *pg.Conn,

    pub fn release(lease: Lease) void {
        const pool = lease.pool;
        // A query that failed partway can leave the connection mid-protocol.
        // pg.zig's pool replaces such a connection, and so does this one.
        if (lease.conn._state != .idle) pool.reconnect(lease.conn);

        // Paired with acquire: either the sleeper sees this bit before it
        // sleeps, or this sees the sleeper and wakes it.
        _ = pool.free.fetchOr(bit(lease.index), .seq_cst);
        if (pool.sleepers.load(.seq_cst) != 0) {
            _ = pool.wakeups.fetchAdd(1, .seq_cst);
            pool.io.futexWake(u32, &pool.wakeups.raw, 1);
        }
    }
};

/// Takes a free connection, sleeping until one is released if all are busy.
pub fn acquire(pool: *ConnPool) Lease {
    while (true) {
        var free = pool.free.load(.monotonic);
        while (free != 0) {
            const index: u6 = @intCast(@ctz(free));
            free = pool.free.cmpxchgWeak(free, free & ~bit(index), .acquire, .monotonic) orelse
                return .{ .pool = pool, .index = index, .conn = &pool.conns[index] };
        }

        // Every connection is busy. Register as a sleeper before the last
        // look at the mask, so a release can't slip in between unnoticed.
        _ = pool.sleepers.fetchAdd(1, .seq_cst);
        const wakeups = pool.wakeups.load(.seq_cst);
        if (pool.free.load(.seq_cst) == 0) {
            pool.io.futexWaitUncancelable(u32, &pool.wakeups.raw, wakeups);
        }
        _ = pool.sleepers.fetchSub(1, .monotonic);
    }
}

fn bit(index: u6) u64 {
    return @as(u64, 1) << index;
}

/// Replaces a broken connection in place. If Postgres can't be reached, the
/// broken one stays, its next query fails, and the next release tries again.
fn reconnect(pool: *ConnPool, conn: *pg.Conn) void {
    const fresh = open(pool.io, pool.allocator, pool.connect_opts, pool.auth_opts) catch |err| {
        std.debug.print("failed to reconnect to Postgres: {t}\n", .{err});
        return;
    };
    conn.deinit();
    conn.* = fresh;
}

test "acquire takes the lowest free connection and release returns it" {
    var conns: [3]pg.Conn = undefined;
    var pool: ConnPool = .{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .connect_opts = .{},
        .auth_opts = .{},
        .conns = &conns,
        .free = .init(0b101),
    };
    const a = pool.acquire();
    try std.testing.expectEqual(@as(u6, 0), a.index);
    const b = pool.acquire();
    try std.testing.expectEqual(@as(u6, 2), b.index);
    try std.testing.expectEqual(@as(u64, 0), pool.free.load(.monotonic));

    _ = pool.free.fetchOr(bit(b.index), .seq_cst); // release without touching the undefined conn
    try std.testing.expectEqual(@as(u64, 0b100), pool.free.load(.monotonic));
}

test "a full mask for every size" {
    try std.testing.expectEqual(@as(u64, 0b1), std.math.shr(u64, std.math.maxInt(u64), max_size - 1));
    try std.testing.expectEqual(@as(u64, 0xff), std.math.shr(u64, std.math.maxInt(u64), max_size - 8));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), std.math.shr(u64, std.math.maxInt(u64), max_size - 64));
}
