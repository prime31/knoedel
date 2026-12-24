//! A job scheduler for work that outlives one frame. A job is a pointer to a struct with a
//! `pub fn run(self: *T, cancel: *const Cancel) void` method. `submit` hands it to the shared `std.Io` pool, so the
//! threads that run knoedel's parallel systems do the work and no second pool is spawned. The frame thread never
//! blocks: it polls with `isDone`, and `drain` applies finished jobs inside a time budget.
//!
//! The pool belongs to the application (`std.Io`). `Config.limit` is the real control: how many jobs may run at once.
//!
//! Cancelation is cooperative. `cancel` sets a flag: a queued job never starts, and a running job stops only where its
//! own loop calls `cancel.isSet()`. The slot, not the caller, owns the flag because the job outlives the submit call.
//!
//! A job must not touch the world. It gets plain pointers, and its result becomes an ECS change in the `drain`
//! handler, which runs on the frame thread and may use `Commands`.

const std = @import("std");
const builtin = @import("builtin");
const ecs = @import("ecs.zig");

const jobs_mod = @This();

/// How many jobs may run at once. Zero asks for one less than the CPU count, the same default the io pool uses, with a
/// floor of one so a single-core machine still makes progress.
pub const Config = struct {
    limit: u16 = 0,
    /// Finishes every job inside its `submit`. A capture run sets it, so the frame a loaded model first draws on is
    /// the same on a fast machine and a slow one.
    blocking: bool = false,
};

/// The cooperative cancel flag of one job. The slot owns it; a job body reads it, the frame thread sets it.
pub const Cancel = struct {
    flag: std.atomic.Value(bool) = .init(false),

    pub fn isSet(self: *const Cancel) bool {
        return self.flag.load(.acquire);
    }

    pub fn set(self: *Cancel) void {
        self.flag.store(true, .release);
    }
};

/// A submitted job. The generation makes a handle to a finished and reused slot detectably stale, so `isDone` never
/// reports a different job's state.
pub const Handle = struct {
    index: u32,
    generation: u32,
};

const Phase = enum(u8) { free, queued, running, done };

const page_size = 64;
const no_index = std.math.maxInt(u32);

/// One job. The frame thread fills it in `submit`, a pool thread runs it, and the frame thread reaps it. Only `phase`
/// and `cancel` cross the thread boundary; every other field belongs to the frame thread.
pub const Slot = struct {
    generation: u32 = 0,
    phase: std.atomic.Value(Phase) = .init(.free),
    cancel: Cancel = .{},
    run: *const fn (*const Cancel, *anyopaque) void = undefined,
    data: *anyopaque = undefined,
    data_name: []const u8 = "",
    future: std.Io.Future(void) = undefined,
    dispatched: bool = false,
    next_free: u32 = no_index,

    /// True after `cancel`, or when the wrapper refused to start the body. A canceled job is still handed to `drain`,
    /// so the caller can clean up whatever it queued for the result.
    pub fn canceled(self: *const Slot) bool {
        return self.cancel.isSet();
    }

    /// The pointer passed to `submit`. The type name is checked so a handler cannot read the wrong job by mistake.
    pub fn payload(self: *Slot, comptime T: type) *T {
        if (!std.mem.eql(u8, self.data_name, @typeName(T))) {
            @panic("jobs: payload type does not match the submitted job");
        }
        return @ptrCast(@alignCast(self.data));
    }
};

/// The scheduler as a knoedel resource. `Config` and this struct are added by `JobsPlugin`, and `initSystem` fills in
/// the state, so a system only writes `kn.ResMut(kn.Jobs)` and calls `submit`.
pub const Jobs = struct {
    pub const Config = jobs_mod.Config;
    pub const Cancel = jobs_mod.Cancel;
    pub const Handle = jobs_mod.Handle;
    pub const Slot = jobs_mod.Slot;

    state: ?*Pool = null,

    pub fn init(self: *Jobs, gpa: std.mem.Allocator, io: std.Io, limit: u16) !void {
        if (self.state != null) return;
        const pool = try gpa.create(Pool);
        pool.* = .{ .alloc = gpa, .io = io, .limit = limitOf(limit) };
        self.state = pool;
    }

    /// knoedel calls this with the app allocator when it destroys the resource. `shutdown` may already have run.
    pub fn deinit(self: *Jobs, allocator: std.mem.Allocator) void {
        _ = allocator;
        self.shutdown();
    }

    /// Cancels every live job, waits for the running ones and frees every slot. It does not call a drain handler, so a
    /// caller that owns result memory must free it here or in its own shutdown. Safe to call twice.
    pub fn shutdown(self: *Jobs) void {
        const pool = self.state orelse return;

        // The flag first, so a cooperative body can leave its loop before anybody waits for it.
        for (pool.live.items) |index| pool.slot(index).cancel.set();

        for (pool.live.items) |index| {
            const s = pool.slot(index);
            if (s.dispatched) {
                _ = s.future.cancel(pool.io); // Waits for the body to reach its next cancel point.
                s.dispatched = false;
            } else if (s.phase.load(.acquire) == .queued) {
                s.phase.store(.done, .release);
            }
        }

        for (pool.pages.items) |page| pool.alloc.destroy(page);
        pool.pages.deinit(pool.alloc);
        pool.live.deinit(pool.alloc);
        pool.waiting.deinit(pool.alloc);

        const gpa = pool.alloc;
        self.state = null;
        gpa.destroy(pool);
    }

    /// Hands `job.*` to the pool. The job struct stays where the caller put it, so it must stay alive until `drain`
    /// hands the slot back.
    pub fn submit(self: *Jobs, job: anytype) !jobs_mod.Handle {
        const pool = self.state orelse return error.JobsNotInitialized;

        const Ptr = @TypeOf(job);
        switch (@typeInfo(Ptr)) {
            .pointer => {},
            else => @compileError("jobs.submit takes a pointer to a job struct"),
        }
        const Job = @typeInfo(Ptr).pointer.child;
        if (!@hasDecl(Job, "run")) @compileError("a job needs `pub fn run(self: *Job, cancel: *const Cancel) void`");
        const run_result = @typeInfo(@TypeOf(Job.run)).@"fn".return_type orelse
            @compileError("a job's run method cannot be generic");
        if (run_result != void) @compileError("a job's run method must return void");

        const lease = try pool.acquire();
        const s = lease.slot;
        s.run = runThunk(Job);
        s.data = @ptrCast(job);
        s.data_name = @typeName(Job);
        s.dispatched = false;
        s.phase.store(.queued, .release);

        pool.live.append(pool.alloc, lease.index) catch |err| {
            pool.release(lease.index);
            return err;
        };
        pool.waiting.append(pool.alloc, lease.index) catch |err| {
            _ = pool.live.pop();
            pool.release(lease.index);
            return err;
        };

        pool.pump();
        const handle = jobs_mod.Handle{ .index = lease.index, .generation = s.generation };
        if (pool.blocking) self.wait(handle);
        return handle;
    }

    /// True when the job finished or was canceled, and also for a stale handle, so a caller never waits on a slot that
    /// has already been reused.
    pub fn isDone(self: *const Jobs, handle: jobs_mod.Handle) bool {
        const pool = self.state orelse return true;
        const s = pool.valid(handle) orelse return true;
        return s.phase.load(.acquire) == .done;
    }

    pub fn canceled(self: *const Jobs, handle: jobs_mod.Handle) bool {
        const pool = self.state orelse return false;
        const s = pool.valid(handle) orelse return false;
        return s.canceled();
    }

    /// Sets the cancel flag. A queued job is marked canceled at once, so `isDone` tells the truth before the next pump.
    /// A running job stops only where its own loop checks the flag.
    pub fn cancel(self: *Jobs, handle: jobs_mod.Handle) void {
        const pool = self.state orelse return;
        const s = pool.valid(handle) orelse return;
        s.cancel.set();
        if (s.phase.load(.acquire) == .queued) {
            pool.takeWaiting(handle.index);
            s.phase.store(.done, .release);
        }
    }

    /// Blocks until the job is done. A queued job is started even when the limit is full, because a caller that waits
    /// has asked for completion, not for scheduling. Loading screens and shutdown use this, never a frame system.
    pub fn wait(self: *Jobs, handle: jobs_mod.Handle) void {
        const pool = self.state orelse return;
        const s = pool.valid(handle) orelse return;
        if (s.phase.load(.acquire) == .queued) {
            pool.pump();
            if (s.phase.load(.acquire) == .queued) {
                pool.takeWaiting(handle.index);
                pool.start(s);
            }
        }
        pool.reapFuture(handle.index);
    }

    /// Dispatches waiting jobs and reaps the futures of finished ones, so the io pool can free their bookkeeping. The
    /// slots stay, because the caller still owns the results. Runs once per frame.
    pub fn pump(self: *Jobs) void {
        const pool = self.state orelse return;
        pool.pump();
        for (pool.live.items) |index| {
            if (pool.slot(index).phase.load(.acquire) != .done) continue;
            pool.reapFuture(index);
        }
    }

    /// Hands one named job to `on_done` and frees its slot. False means the job still runs, or the handle is stale
    /// because it was already handed over. A system that owns only some of the pool's jobs uses this, so another
    /// system's results never reach its handler.
    pub fn poll(
        self: *Jobs,
        handle: jobs_mod.Handle,
        ctx: anytype,
        comptime on_done: fn (@TypeOf(ctx), *jobs_mod.Slot) void,
    ) bool {
        const pool = self.state orelse return false;
        const s = pool.valid(handle) orelse return false;
        if (s.phase.load(.acquire) != .done) return false;
        pool.finish(handle.index, ctx, on_done);
        return true;
    }

    /// Hands every finished job to `on_done` in submit order until `budget_ns` runs out, then frees its slot. One job
    /// always runs, so a slow handler cannot starve the queue. Returns how many jobs it handed over.
    pub fn drain(
        self: *Jobs,
        budget_ns: u64,
        ctx: anytype,
        comptime on_done: fn (@TypeOf(ctx), *jobs_mod.Slot) void,
    ) usize {
        const pool = self.state orelse return 0;
        pool.pump();

        const start = std.Io.Clock.Timestamp.now(pool.io, .awake);
        var processed: usize = 0;
        var i: usize = 0;
        while (i < pool.live.items.len) {
            const index = pool.live.items[i];
            if (pool.slot(index).phase.load(.acquire) != .done) {
                i += 1;
                continue;
            }
            if (processed > 0) {
                const elapsed = start.untilNow(pool.io).raw.toNanoseconds();
                if (elapsed >= budget_ns) break;
            }

            pool.finish(index, ctx, on_done);
            processed += 1;
        }
        return processed;
    }
};

const Lease = struct { index: u32, slot: *Slot };

/// The scheduler's own state. It is heap allocated and never moves, because a job holds a pointer to its slot.
const Pool = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    limit: u32,
    blocking: bool = false,

    /// Jobs in flight, read by a worker when it leaves. Everything else here is frame-thread only.
    running: std.atomic.Value(u32) = .init(0),

    pages: std.ArrayListUnmanaged(*[page_size]Slot) = .empty,
    count: u32 = 0,
    free_head: u32 = no_index,

    /// Slots in submit order, so `drain` delivers results in the order they were asked for.
    live: std.ArrayListUnmanaged(u32) = .empty,
    /// Slots waiting for a free worker.
    waiting: std.ArrayListUnmanaged(u32) = .empty,

    fn slot(self: *Pool, index: u32) *Slot {
        const page: usize = index / page_size;
        const offset: usize = index % page_size;
        return &self.pages.items[page][offset];
    }

    fn acquire(self: *Pool) !Lease {
        var index: u32 = undefined;
        if (self.free_head != no_index) {
            index = self.free_head;
            const s = self.slot(index);
            self.free_head = s.next_free;
            s.next_free = no_index;
        } else {
            if (@as(usize, self.count) == self.pages.items.len * page_size) {
                const page = try self.alloc.create([page_size]Slot);
                errdefer self.alloc.destroy(page);
                page.* = @splat(.{});
                try self.pages.append(self.alloc, page);
            }
            index = self.count;
            self.count += 1;
        }
        return .{ .index = index, .slot = self.slot(index) };
    }

    fn release(self: *Pool, index: u32) void {
        self.takeWaiting(index);
        const s = self.slot(index);
        s.data = undefined;
        s.data_name = "";
        s.dispatched = false;
        s.cancel.flag.store(false, .release);
        s.generation +%= 1;
        s.phase.store(.free, .release);
        s.next_free = self.free_head;
        self.free_head = index;
    }

    fn valid(self: *Pool, handle: Handle) ?*Slot {
        if (handle.index >= self.count) return null;
        const s = self.slot(handle.index);
        if (s.generation != handle.generation) return null;
        return s;
    }

    /// Releases the executor's future after the body returned, and only once.
    fn reapFuture(self: *Pool, index: u32) void {
        const s = self.slot(index);
        if (!s.dispatched) return;
        _ = s.future.await(self.io);
        s.dispatched = false;
    }

    /// Drops a waiting job that `wait` starts itself, so the next `pump` cannot start it a second time.
    fn takeWaiting(self: *Pool, index: u32) void {
        for (self.waiting.items, 0..) |waiting, i| {
            if (waiting != index) continue;
            _ = self.waiting.orderedRemove(i);
            return;
        }
    }

    /// Awaits a finished job's future, hands the slot to `on_done`, and frees the slot. The caller checked `done`.
    fn finish(
        self: *Pool,
        index: u32,
        ctx: anytype,
        comptime on_done: fn (@TypeOf(ctx), *Slot) void,
    ) void {
        const s = self.slot(index);
        self.reapFuture(index);

        var i: usize = 0;
        while (i < self.live.items.len) : (i += 1) {
            if (self.live.items[i] != index) continue;
            _ = self.live.orderedRemove(i);
            break;
        }
        on_done(ctx, s);
        self.release(index);
    }

    /// Starts waiting jobs while a worker slot is free. The waiting list keeps submit order, so a queue drains fairly.
    fn pump(self: *Pool) void {
        var started: usize = 0;
        while (started < self.waiting.items.len and self.running.load(.acquire) < self.limit) {
            const index = self.waiting.items[started];
            started += 1;
            const s = self.slot(index);
            if (s.phase.load(.acquire) != .queued) continue; // `wait` already started it
            if (s.cancel.isSet()) {
                s.phase.store(.done, .release);
                continue;
            }
            self.start(s);
        }
        if (started > 0) {
            const rest = self.waiting.items.len - started;
            std.mem.copyForwards(u32, self.waiting.items[0..rest], self.waiting.items[started..]);
            self.waiting.items.len = rest;
        }
    }

    fn start(self: *Pool, s: *Slot) void {
        _ = self.running.fetchAdd(1, .acq_rel);
        s.phase.store(.running, .monotonic);
        if (builtin.single_threaded) {
            runJob(self, s);
            return;
        }
        s.future = self.io.concurrent(runJob, .{ self, s }) catch {
            // No unit of concurrency left, or a web build: run the body here so the job still makes progress.
            runJob(self, s);
            return;
        };
        s.dispatched = true;
    }
};

/// The pool thread's whole job. The release store publishes the body's writes, and a frame-thread acquire load sees
/// them, so a slot never needs a lock.
fn runJob(pool: *Pool, s: *Slot) void {
    if (!s.cancel.isSet()) {
        s.run(&s.cancel, s.data);
    }
    _ = pool.running.fetchSub(1, .acq_rel);
    s.phase.store(.done, .release);
}

fn runThunk(comptime Job: type) *const fn (*const Cancel, *anyopaque) void {
    return struct {
        fn call(cancel: *const Cancel, data: *anyopaque) void {
            const job: *Job = @ptrCast(@alignCast(data));
            Job.run(job, cancel);
        }
    }.call;
}

fn limitOf(requested: u16) u32 {
    if (requested != 0) return requested;
    const cpus = std.Thread.getCpuCount() catch 2;
    return @intCast(if (cpus > 1) cpus - 1 else 1);
}

const App = ecs.App;

pub fn initSystem(config: App.Res(Config), jobs: App.ResMut(Jobs), alloc: App.Alloc) !void {
    try jobs.inner.init(alloc.gpa, alloc.io, config.inner.limit);
    jobs.inner.state.?.blocking = config.inner.blocking;
}

/// Reaps finished jobs once per update. Results stay in their slots until the caller drains them.
pub fn pumpSystem(jobs: App.ResMut(Jobs)) !void {
    jobs.inner.pump();
}

pub fn shutdownSystem(jobs: App.ResMut(Jobs)) !void {
    jobs.inner.shutdown();
}

pub fn JobsPlugin(comptime schedules: anytype) type {
    return struct {
        pub fn installResources(app: *App) !void {
            try app.addResource(Config{});
            try app.addResource(Jobs{});
        }

        pub fn installSystems(app: *App) !void {
            try app.addSystem(schedules.init, &initSystem);
            if (comptime @hasField(@TypeOf(schedules), "pump_options")) {
                try app.addSystemWith(schedules.pump, &pumpSystem, schedules.pump_options);
            } else {
                try app.addSystem(schedules.pump, &pumpSystem);
            }
            if (comptime @hasField(@TypeOf(schedules), "shutdown")) {
                if (@typeInfo(@TypeOf(schedules.shutdown)) == .optional) {
                    if (schedules.shutdown) |shutdown_schedule| {
                        if (comptime @hasField(@TypeOf(schedules), "shutdown_options")) {
                            try app.addSystemWith(shutdown_schedule, &shutdownSystem, schedules.shutdown_options);
                        } else {
                            try app.addSystem(shutdown_schedule, &shutdownSystem);
                        }
                    }
                } else if (@TypeOf(schedules.shutdown) != @TypeOf(null)) {
                    if (comptime @hasField(@TypeOf(schedules), "shutdown_options")) {
                        try app.addSystemWith(schedules.shutdown, &shutdownSystem, schedules.shutdown_options);
                    } else {
                        try app.addSystem(schedules.shutdown, &shutdownSystem);
                    }
                }
            }
        }

        pub fn plugin(app: *App) !void {
            try installResources(app);
            try installSystems(app);
        }
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A job that holds the worker until the test opens the gate.
const Gate = struct {
    open: *std.atomic.Value(bool),

    pub fn run(self: *Gate, cancel: *const Cancel) void {
        _ = cancel;
        while (!self.open.load(.acquire)) std.atomic.spinLoopHint();
    }
};

/// A job that bumps its own value, so the payload test can see the body ran.
const Body = struct {
    value: u32 = 0,

    pub fn run(self: *Body, cancel: *const Cancel) void {
        _ = cancel;
        self.value +%= 1;
    }
};

/// A job that waits for its cancel flag and records that it saw it.
const Spin = struct {
    started: std.atomic.Value(bool) = .init(false),
    saw_cancel: std.atomic.Value(bool) = .init(false),

    pub fn run(self: *Spin, cancel: *const Cancel) void {
        self.started.store(true, .release);
        while (!cancel.isSet()) std.atomic.spinLoopHint();
        self.saw_cancel.store(true, .release);
    }
};

/// A job that records the most bodies that ran at the same time.
const Peak = struct {
    live: std.atomic.Value(u32) = .init(0),
    peak: std.atomic.Value(u32) = .init(0),

    pub fn run(self: *Peak, cancel: *const Cancel) void {
        _ = cancel;
        const now = self.live.fetchAdd(1, .acq_rel) + 1;
        var old = self.peak.load(.acquire);
        while (now > old) {
            old = self.peak.cmpxchgWeak(old, now, .acq_rel, .acquire) orelse break;
        }
        var spins: u32 = 0;
        while (spins < 200_000) : (spins += 1) std.atomic.spinLoopHint();
        _ = self.live.fetchSub(1, .acq_rel);
    }
};

fn waitForDone(jobs: *Jobs, handle: Handle) void {
    var spins: u32 = 0;
    while (!jobs.isDone(handle)) : (spins += 1) {
        if (spins > 200_000_000) @panic("job did not finish");
        if (spins % 4096 == 0) jobs.pump();
        std.atomic.spinLoopHint();
    }
}

fn spinUntil(flag: *const std.atomic.Value(bool)) void {
    var spins: u32 = 0;
    while (!flag.load(.acquire)) : (spins += 1) {
        if (spins > 200_000_000) @panic("job did not start");
        std.atomic.spinLoopHint();
    }
}

test "eight jobs from one submit run at the same time on the shared pool" {
    const Barrier = struct {
        hits: *std.atomic.Value(u32),
        total: u32,

        pub fn run(self: *@This(), cancel: *const Cancel) void {
            _ = cancel;
            _ = self.hits.fetchAdd(1, .acq_rel);
            var spins: u32 = 0;
            while (self.hits.load(.acquire) < self.total) : (spins += 1) {
                if (spins > 100_000_000) @panic("the jobs did not run together");
                std.atomic.spinLoopHint();
            }
        }
    };

    const count = 8;
    var hits = std.atomic.Value(u32).init(0);
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, count);
    defer jobs.deinit(testing.allocator);

    var barriers: [count]Barrier = undefined;
    var handles: [count]Handle = undefined;
    for (&barriers, &handles) |*barrier, *handle| {
        barrier.* = .{ .hits = &hits, .total = count };
        handle.* = try jobs.submit(barrier);
    }
    for (handles) |handle| waitForDone(&jobs, handle);
    try testing.expectEqual(@as(u32, count), hits.load(.acquire));
}

test "a running job is not done and a canceled body is reported" {
    var open = std.atomic.Value(bool).init(false);
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, 1);
    defer jobs.deinit(testing.allocator);

    var gate = Gate{ .open = &open };
    const handle = try jobs.submit(&gate);
    try testing.expect(!jobs.isDone(handle));

    open.store(true, .release);
    waitForDone(&jobs, handle);
    try testing.expect(jobs.isDone(handle));
    try testing.expect(!jobs.canceled(handle));

    const counted = struct {
        fn onDone(count: *usize, slot: *Slot) void {
            if (slot.canceled()) count.* += 1;
        }
    };
    var canceled: usize = 0;
    while (jobs.drain(0, &canceled, counted.onDone) > 0) {}
    try testing.expectEqual(@as(usize, 0), canceled);
}

test "the drain handler reads the job payload" {
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, 2);
    defer jobs.deinit(testing.allocator);

    var body = Body{ .value = 41 };
    const handle = try jobs.submit(&body);
    waitForDone(&jobs, handle);
    try testing.expectEqual(@as(u32, 42), body.value);

    var seen: u32 = 0;
    const handled = jobs.drain(std.math.maxInt(u64), &seen, struct {
        fn onDone(value: *u32, slot: *Slot) void {
            value.* = slot.payload(Body).value;
        }
    }.onDone);
    try testing.expectEqual(@as(usize, 1), handled);
    try testing.expectEqual(@as(u32, 42), seen);
    try testing.expect(jobs.isDone(handle));
}

test "cancel stops a queued job before its body runs" {
    var open = std.atomic.Value(bool).init(false);
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, 1);
    defer jobs.deinit(testing.allocator);

    var gate = Gate{ .open = &open };
    const gate_handle = try jobs.submit(&gate);

    var body = Body{ .value = 7 };
    const handle = try jobs.submit(&body);
    jobs.cancel(handle);
    try testing.expect(jobs.isDone(handle));
    try testing.expect(jobs.canceled(handle));

    open.store(true, .release);
    waitForDone(&jobs, gate_handle);

    const counted = struct {
        fn onDone(count: *usize, slot: *Slot) void {
            if (slot.canceled()) count.* += 1;
        }
    };
    var canceled: usize = 0;
    while (jobs.drain(0, &canceled, counted.onDone) > 0) {}
    try testing.expectEqual(@as(u32, 7), body.value);
    try testing.expectEqual(@as(usize, 1), canceled);
}

test "cancel reaches a running job at its own check" {
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, 1);
    defer jobs.deinit(testing.allocator);

    var spin = Spin{};
    const handle = try jobs.submit(&spin);
    spinUntil(&spin.started);

    jobs.cancel(handle);
    try testing.expect(jobs.canceled(handle));
    jobs.wait(handle);
    try testing.expect(spin.saw_cancel.load(.acquire));
    try testing.expect(jobs.isDone(handle));
}

test "drain stops at the budget and keeps submit order" {
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, 4);
    defer jobs.deinit(testing.allocator);

    var bodies: [8]Body = undefined;
    var handles: [8]Handle = undefined;
    for (&bodies, &handles, 0..) |*body, *handle, i| {
        body.* = .{ .value = @intCast(i) };
        handle.* = try jobs.submit(body);
    }
    for (handles) |handle| waitForDone(&jobs, handle);

    // A zero budget means one job per call, and `drain` walks the queue in submit order.
    var collected = Collected{};
    var calls: usize = 0;
    while (true) {
        const handled = jobs.drain(0, &collected, Collected.onDone);
        if (handled == 0) break;
        try testing.expectEqual(@as(usize, 1), handled);
        calls += 1;
    }
    try testing.expectEqual(@as(usize, 8), calls);
    try testing.expectEqual(@as(usize, 8), collected.count);
    for (collected.values[0..collected.count], 0..) |value, i| {
        try testing.expectEqual(@as(u32, @intCast(i)) + 1, value);
    }

    // A budget large enough for the whole queue takes everything in one call.
    var more: [3]Body = undefined;
    var more_handles: [3]Handle = undefined;
    for (&more, &more_handles, 0..) |*body, *handle, i| {
        body.* = .{ .value = @intCast(i) };
        handle.* = try jobs.submit(body);
    }
    for (more_handles) |handle| waitForDone(&jobs, handle);

    var all = Collected{};
    try testing.expectEqual(
        @as(usize, 3),
        jobs.drain(std.math.maxInt(u64), &all, Collected.onDone),
    );
    try testing.expectEqual(@as(usize, 3), all.count);
}

test "one running job at a time when the limit is one" {
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, 1);
    defer jobs.deinit(testing.allocator);

    var peak = Peak{};
    var handles: [4]Handle = undefined;
    for (&handles) |*handle| handle.* = try jobs.submit(&peak);
    for (handles) |handle| waitForDone(&jobs, handle);

    try testing.expectEqual(@as(u32, 1), peak.peak.load(.acquire));
    try testing.expectEqual(@as(u32, 0), peak.live.load(.acquire));
}

test "shutdown cancels and frees jobs that are still running" {
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, 4);

    var spins: [4]Spin = @splat(.{});
    for (&spins) |*spin| _ = try jobs.submit(spin);
    for (&spins) |*spin| spinUntil(&spin.started);

    jobs.shutdown();
    for (&spins) |*spin| try testing.expect(spin.saw_cancel.load(.acquire));
    try testing.expect(jobs.state == null);
}

test "wait on a queued job starts it once" {
    var open = std.atomic.Value(bool).init(false);
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, 1);
    defer jobs.deinit(testing.allocator);

    var gate = Gate{ .open = &open };
    const gate_handle = try jobs.submit(&gate);

    var body = Body{ .value = 0 };
    const handle = try jobs.submit(&body); // Queued, because the gate holds the only worker.
    jobs.wait(handle);
    try testing.expectEqual(@as(u32, 1), body.value);

    jobs.pump();
    try testing.expectEqual(@as(u32, 1), body.value);

    open.store(true, .release);
    waitForDone(&jobs, gate_handle);

    const counted = struct {
        fn onDone(count: *usize, slot: *Slot) void {
            _ = slot;
            count.* += 1;
        }
    };
    var seen: usize = 0;
    while (jobs.drain(0, &seen, counted.onDone) > 0) {}
    try testing.expectEqual(@as(usize, 2), seen);
}

test "a blocking pool finishes a job inside its submit" {
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, 1);
    defer jobs.deinit(testing.allocator);
    jobs.state.?.blocking = true;

    var body = Body{ .value = 0 };
    const handle = try jobs.submit(&body);
    try testing.expectEqual(@as(u32, 1), body.value);
    try testing.expect(jobs.isDone(handle));
}

test "poll hands over only the named job" {
    var open = std.atomic.Value(bool).init(false);
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, 1);
    defer jobs.deinit(testing.allocator);

    var gate = Gate{ .open = &open };
    const gate_handle = try jobs.submit(&gate);

    var body = Body{ .value = 1 };
    const handle = try jobs.submit(&body);

    var seen: u32 = 0;
    const collect = struct {
        fn onDone(value: *u32, slot: *Slot) void {
            value.* = slot.payload(Body).value;
        }
    };
    try testing.expect(!jobs.poll(handle, &seen, collect.onDone));

    open.store(true, .release);
    waitForDone(&jobs, handle);
    try testing.expect(jobs.poll(handle, &seen, collect.onDone));
    try testing.expectEqual(@as(u32, 2), seen);
    try testing.expect(!jobs.poll(handle, &seen, collect.onDone));

    waitForDone(&jobs, gate_handle);
    var ignored: u8 = 0;
    const noop = struct {
        fn onDone(_: *u8, _: *Slot) void {}
    };
    try testing.expect(jobs.poll(gate_handle, &ignored, noop.onDone));
}

test "cancel while saturated reaps cleanly and allows resubmission" {
    var open = std.atomic.Value(bool).init(false);
    var jobs = Jobs{};
    try jobs.init(testing.allocator, testing.io, 1);
    defer jobs.deinit(testing.allocator);

    var gate = Gate{ .open = &open };
    const gate_handle = try jobs.submit(&gate);

    var canceled_body = Body{ .value = 10 };
    const canceled_handle = try jobs.submit(&canceled_body);
    jobs.cancel(canceled_handle);
    try testing.expect(jobs.isDone(canceled_handle));
    try testing.expectEqual(@as(usize, 0), jobs.state.?.waiting.items.len);

    var collected = Collected{};
    try testing.expect(jobs.poll(canceled_handle, &collected, Collected.onDone));
    try testing.expectEqual(@as(usize, 1), collected.canceled);
    try testing.expectEqual(@as(u32, 10), canceled_body.value);

    var next_body = Body{ .value = 41 };
    const next_handle = try jobs.submit(&next_body);
    try testing.expect(!jobs.isDone(next_handle));

    open.store(true, .release);
    waitForDone(&jobs, gate_handle);
    waitForDone(&jobs, next_handle);

    var drained: usize = 0;
    const handler = struct {
        fn onDone(c: *Collected, slot: *Slot) void {
            if (std.mem.eql(u8, slot.data_name, @typeName(Body))) {
                Collected.onDone(c, slot);
            }
        }
    };
    while (jobs.drain(std.math.maxInt(u64), &collected, handler.onDone) > 0) {
        drained += 1;
    }
    try testing.expect(drained >= 1);
    try testing.expectEqual(@as(usize, 1), collected.count);
    try testing.expectEqual(@as(u32, 42), collected.values[0]);
}

test "JobsPlugin installs resources, runs systems, and shuts down" {
    const kn = @import("root.zig");
    const Schedule = enum { init, update, shutdown };
    const Plugin = kn.JobsPlugin(.{
        .init = Schedule.init,
        .pump = Schedule.update,
        .shutdown = Schedule.shutdown,
    });

    const app = try kn.App.init(testing.allocator, testing.io, null);
    defer app.deinit();
    try app.addPlugin(Plugin);

    const jobs = try app.resource(kn.Jobs);
    try testing.expect(jobs.state == null);
    try testing.expectEqual(@as(u16, 0), (try app.resource(kn.Jobs.Config)).limit);

    app.run(Schedule.init);
    try testing.expect(jobs.state != null);

    var body = Body{ .value = 4 };
    const handle = try jobs.submit(&body);

    var steps: u32 = 0;
    while (!jobs.isDone(handle)) : (steps += 1) {
        if (steps > 10_000) @panic("job did not finish");
        app.run(Schedule.update);
    }

    var seen: u32 = 0;
    _ = jobs.drain(std.math.maxInt(u64), &seen, struct {
        fn onDone(value: *u32, slot: *Slot) void {
            value.* = slot.payload(Body).value;
        }
    }.onDone);
    try testing.expectEqual(@as(u32, 5), seen);

    app.run(Schedule.shutdown);
    try testing.expect(jobs.state == null);
}

test "JobsPlugin forwards pump and shutdown system options" {
    const kn = @import("root.zig");
    const Schedule = enum { init, update, shutdown };
    const Stage = enum { pump, shutdown };
    const Plugin = kn.JobsPlugin(.{
        .init = Schedule.init,
        .pump = Schedule.update,
        .shutdown = Schedule.shutdown,
        .pump_options = .{ .sets = .{Stage.pump} },
        .shutdown_options = .{ .sets = .{Stage.shutdown} },
    });

    const app = try kn.App.init(testing.allocator, testing.io, null);
    defer app.deinit();
    try app.addPlugin(Plugin);
    app.run(Schedule.init);
    const jobs = try app.resource(kn.Jobs);
    try testing.expect(jobs.state != null);

    var memberships: usize = 0;
    var schedules = app.systems.schedule_order.iterator();
    while (schedules.next()) |entry| {
        for (entry.value_ptr.systems.items) |item| {
            for (item.sets.items) |set_index| {
                if (entry.value_ptr.sets.items[set_index].id.type_id == kn.hashType(Stage)) memberships += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 2), memberships);

    app.run(Schedule.shutdown);
    try testing.expect(jobs.state == null);
}

const Collected = struct {
    values: [8]u32 = @splat(0),
    count: usize = 0,
    canceled: usize = 0,

    fn onDone(self: *Collected, slot: *Slot) void {
        if (slot.canceled()) {
            self.canceled += 1;
            return;
        }
        if (self.count == self.values.len) return;
        self.values[self.count] = slot.payload(Body).value;
        self.count += 1;
    }
};
