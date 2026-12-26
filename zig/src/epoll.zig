//! The notes server again, built on epoll instead of a thread per
//! connection. Same API, same JWT and Argon2 code, same SQL; only the I/O
//! model differs.
//!
//! One event loop runs per CPU this process may use (WORKERS overrides it).
//! A loop never blocks: it hands Postgres a query, then serves other
//! connections until epoll says the reply has arrived. So two loops on two
//! cores can carry hundreds of connections, as Go's scheduler and tokio do,
//! where the threaded server needs a thread per connection and the kernel
//! switching between them.

const std = @import("std");
const pg = @import("pg");

const PasswordPool = @import("epoll/PasswordPool.zig");
const PgConn = @import("epoll/PgConn.zig");
const Worker = @import("epoll/Worker.zig");
const sys = @import("epoll/sys.zig");

const linux = std.os.linux;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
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
    // As many loops as CPUs this process may run on, so with taskset -c 0,1
    // it's two, like GOMAXPROCS and tokio's worker count.
    const workers = try envInt(u16, env, "WORKERS", @intCast(try std.Thread.getCpuCount()));
    if (workers == 0 or pool_size < workers) {
        std.debug.print("WORKERS must be at least 1 and at most DB_POOL_SIZE\n", .{});
        return error.InvalidConfig;
    }

    // As many password hashes at once as there are loops, so one per CPU.
    var passwords: PasswordPool = .{ .io = io };
    try passwords.start(workers);

    const config: Worker.Config = .{
        .io = io,
        .gpa = gpa,
        .jwt_secret = jwt_secret,
        .pg_connect = .{ .host = db_host, .port = db_port },
        .pg_auth = .{ .username = "postgres", .password = "postgres", .database = "notes" },
        .passwords = &passwords,
    };

    {
        var conn = try pg.Conn.open(io, gpa, config.pg_connect);
        defer conn.deinit();
        conn.auth(config.pg_auth) catch |err| {
            if (conn.err) |pg_err| std.debug.print("postgres login failed: {s}\n", .{pg_err.message});
            return err;
        };
        _ = try conn.exec(@embedFile("sql/create_notes_table.sql"), .{});
        _ = try conn.exec(@embedFile("sql/create_users_table.sql"), .{});
    }

    const address = try std.Io.net.IpAddress.parse(host, port);
    const loops = try gpa.alloc(Worker, workers);
    for (loops, 0..) |*w, i| {
        // Split the pool: 64 connections over 2 loops is 32 each.
        const share = pool_size / workers + @intFromBool(i < pool_size % workers);
        try w.init(&config, try listen(address), share);
    }

    std.debug.print("{d} event loops, {d} postgres connections each\n", .{ workers, pool_size / workers });
    std.debug.print("Listening on http://{s}:{d}\n", .{ host, port });

    for (loops[1..]) |*w| {
        const thread = try std.Thread.spawn(.{}, Worker.run, .{w});
        thread.detach();
    }
    loops[0].run();
}

fn envInt(comptime T: type, env: *const std.process.Environ.Map, name: []const u8, default: T) !T {
    const text = env.get(name) orelse return default;
    return std.fmt.parseInt(T, text, 10) catch {
        std.debug.print("{s} must be a number, got \"{s}\"\n", .{ name, text });
        return error.InvalidConfig;
    };
}

/// Opens a non-blocking listening socket. Every loop opens its own on the
/// same port; SO_REUSEPORT has the kernel spread connections across them.
fn listen(address: std.Io.net.IpAddress) !sys.fd_t {
    const family: u32 = switch (address) {
        .ip4 => linux.AF.INET,
        .ip6 => linux.AF.INET6,
    };
    const fd: sys.fd_t = @intCast(try sys.setup(
        linux.socket(family, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0),
        "socket",
    ));
    errdefer sys.close(fd);
    try sys.setOption(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, 1);
    try sys.setOption(fd, linux.SOL.SOCKET, linux.SO.REUSEPORT, 1);
    switch (address) {
        .ip4 => |ip| {
            const sa: linux.sockaddr.in = .{
                .port = std.mem.nativeToBig(u16, ip.port),
                .addr = @bitCast(ip.bytes),
            };
            _ = try sys.setup(linux.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))), "bind");
        },
        .ip6 => |ip| {
            const sa: linux.sockaddr.in6 = .{
                .port = std.mem.nativeToBig(u16, ip.port),
                .flowinfo = ip.flow,
                .addr = ip.bytes,
                .scope_id = 0,
            };
            _ = try sys.setup(linux.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))), "bind");
        },
    }
    // Go uses the kernel's somaxconn and tokio 1024.
    _ = try sys.setup(linux.listen(fd, 1024), "listen");
    return fd;
}

test {
    _ = PasswordPool;
    _ = PgConn;
    _ = Worker;
    _ = @import("epoll/http.zig");
}
