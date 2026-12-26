//! A fixed number of threads that run Argon2 jobs for the event loops.
//!
//! One hash takes about 19 MiB and tens of milliseconds of CPU, so running
//! more of them at once than there are cores finishes none of them sooner;
//! it only adds memory and context switches. The rest wait here, oldest
//! first, and a job whose client hangs up before its turn is cancelled.
//! Without both limits, logins arriving faster than they can be checked pile
//! up until the server runs out of memory.

const PasswordPool = @This();

const std = @import("std");

const List = std.DoublyLinkedList;

pub const Job = struct {
    /// Runs on one of the pool's threads.
    run: *const fn (job: *Job) void,
    node: List.Node = .{},
    /// Waiting for a thread. Guarded by the pool's mutex.
    queued: bool = false,
};

io: std.Io,
mutex: std.Io.Mutex = .init,
job_added: std.Io.Condition = .init,
queue: List = .{},

/// Starts the threads. The pool must stay where it is from then on.
pub fn start(pool: *PasswordPool, threads: usize) !void {
    for (0..threads) |_| {
        const thread = try std.Thread.spawn(.{}, work, .{pool});
        thread.detach();
    }
}

pub fn add(pool: *PasswordPool, job: *Job) void {
    {
        pool.mutex.lockUncancelable(pool.io);
        defer pool.mutex.unlock(pool.io);
        job.queued = true;
        pool.queue.append(&job.node);
    }
    pool.job_added.signal(pool.io);
}

/// Takes a job out of the queue. Returns false if it's too late: a thread
/// has started it, or it has already finished.
pub fn cancel(pool: *PasswordPool, job: *Job) bool {
    pool.mutex.lockUncancelable(pool.io);
    defer pool.mutex.unlock(pool.io);
    if (!job.queued) return false;
    job.queued = false;
    pool.queue.remove(&job.node);
    return true;
}

fn work(pool: *PasswordPool) void {
    while (true) {
        const job = pool.next();
        job.run(job);
    }
}

fn next(pool: *PasswordPool) *Job {
    pool.mutex.lockUncancelable(pool.io);
    defer pool.mutex.unlock(pool.io);
    while (true) {
        if (pool.queue.popFirst()) |node| {
            const job: *Job = @fieldParentPtr("node", node);
            job.queued = false;
            return job;
        }
        pool.job_added.waitUncancelable(pool.io, &pool.mutex);
    }
}

test "jobs run oldest first, and only a waiting job can be cancelled" {
    const noop = struct {
        fn run(_: *Job) void {}
    }.run;
    var pool: PasswordPool = .{ .io = std.testing.io };
    var a: Job = .{ .run = noop };
    var b: Job = .{ .run = noop };
    var c: Job = .{ .run = noop };
    pool.add(&a);
    pool.add(&b);
    pool.add(&c);

    try std.testing.expect(pool.cancel(&b));
    try std.testing.expect(!pool.cancel(&b));
    try std.testing.expectEqual(&a, pool.next());
    try std.testing.expect(!pool.cancel(&a));
    try std.testing.expectEqual(&c, pool.next());
}
