//! Thin helpers over Linux system calls. The event loop calls the kernel
//! directly: std.Io would park the thread on every read and write, which is
//! exactly what this server avoids.

const std = @import("std");

const linux = std.os.linux;

pub const fd_t = linux.fd_t;

pub const Error = error{
    /// The socket has nothing to read or no room to write. Wait for epoll.
    WouldBlock,
    /// A signal interrupted the call. Try again.
    Interrupted,
    /// The peer is gone: reset, broken pipe and the like.
    Closed,
    /// Anything else. The caller logs it.
    Failed,
};

/// Turns a raw system call return value into a result or an error.
pub fn check(rc: usize) Error!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        .CONNRESET, .PIPE, .TIMEDOUT, .HOSTUNREACH, .NETUNREACH, .CONNABORTED => error.Closed,
        else => error.Failed,
    };
}

/// For setup calls: returns the result, or prints what failed and why.
pub fn setup(rc: usize, what: []const u8) !usize {
    const err = linux.errno(rc);
    if (err == .SUCCESS) return rc;
    std.debug.print("{s} failed: {t}\n", .{ what, err });
    return error.SystemCallFailed;
}

pub fn read(fd: fd_t, buffer: []u8) Error!usize {
    return check(linux.read(fd, buffer.ptr, buffer.len));
}

/// Writes without raising SIGPIPE if the peer has gone away.
pub fn send(fd: fd_t, bytes: []const u8) Error!usize {
    return check(linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0));
}

pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

pub fn setNonBlocking(fd: fd_t) !void {
    const flags = try setup(linux.fcntl(fd, linux.F.GETFL, 0), "fcntl(F_GETFL)");
    const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    _ = try setup(linux.fcntl(fd, linux.F.SETFL, flags | nonblock), "fcntl(F_SETFL)");
}

pub fn setOption(fd: fd_t, level: i32, option: u32, value: c_int) !void {
    _ = try setup(
        linux.setsockopt(fd, level, option, std.mem.asBytes(&value), @sizeOf(c_int)),
        "setsockopt",
    );
}

/// Adds `fd` to an epoll instance, edge-triggered, for reading and writing.
/// Edge-triggered means one registration for the socket's whole life: epoll
/// reports each time new data arrives or room to write opens up, and the
/// code reads until the socket is empty.
pub fn watch(epoll_fd: fd_t, fd: fd_t, data: u64) !void {
    var event: linux.epoll_event = .{
        .events = linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.RDHUP | linux.EPOLL.ET,
        .data = .{ .u64 = data },
    };
    _ = try setup(linux.epoll_ctl(epoll_fd, linux.EPOLL.CTL_ADD, fd, &event), "epoll_ctl");
}
