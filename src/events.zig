//! Events: what a system tells the systems that run after it. A writer appends to one list for the type, and every
//! reader walks that list with a cursor of its own, so an event reaches each reader once however often either of them
//! runs. `App.ageEvents` drops what has been kept for a whole span between two ageings.

const std = @import("std");
const ecs = @import("ecs.zig");

const App = ecs.App;

/// The events of one type, a resource that `App.addEvent` registers.
pub fn EventStore(comptime T: type) type {
    return struct {
        const Self = @This();

        /// The events that are kept, in the order they were sent.
        list: std.ArrayList(T) = .empty,
        /// The running number of `list.items[0]`, counted from the first event that was ever sent.
        first: u64 = 0,
        /// How many at the front of `list` were there at the last ageing, which the next one drops.
        aged: usize = 0,

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            self.list.deinit(gpa);
        }

        pub fn send(self: *Self, gpa: std.mem.Allocator, event: T) !void {
            try self.list.append(gpa, event);
        }

        /// Drops the events that were there at the ageing before and marks the ones that are there now, so an event is
        /// kept through at least one whole span between two ageings, whenever in a span it was sent.
        pub fn age(self: *Self) void {
            const kept = self.list.items.len - self.aged;
            @memmove(self.list.items[0..kept], self.list.items[self.aged..]);
            self.list.shrinkRetainingCapacity(kept);
            self.first += self.aged;
            self.aged = kept;
        }

        /// Drops everything that is kept, read or not, so that no reader gets it: for events about something that is
        /// gone as a whole, such as the scene before a load.
        pub fn clear(self: *Self) void {
            self.first += self.list.items.len;
            self.list.clearRetainingCapacity();
            self.aged = 0;
        }

        /// What `App.addEvent` remembers, as a list of stores of many types can only hold functions.
        pub fn ageIn(app: *App) void {
            if (app.resources.get(Self)) |store| store.age();
        }
    };
}

/// The running number of the next event that a system reads. A system's locals are found by their type, so each event
/// type needs a cursor type of its own, and `Event` makes it one: a struct that does not name `T` is the same type for
/// every `T`.
fn Cursor(comptime T: type) type {
    return struct {
        next: u64 = 0,

        const Event = T;
    };
}

/// Reads each event of type `T` once, whenever the system runs: those a system sent earlier in the same schedule, and
/// those of every run it sat out, as long as they are kept. The cursor is a local of the system. A system that runs
/// for the first time starts with the oldest event that is kept, and so does one that did not run for so long that
/// events it had not read were dropped.
///
/// Two readers of one type in one system share the cursor, so an event goes to whichever of them asks first.
pub fn EventReader(comptime T: type) type {
    return struct {
        const Self = @This();

        store: *const EventStore(T),
        cursor: *Cursor(T),

        pub fn fromLocal(app: *App, locals: *ecs.ResourceRegistry(ecs.DefaultFlagInt)) ecs.EcsError!Self {
            return .{
                .store = try app.getResource(EventStore(T)),
                .cursor = try locals.getOrDefault(app.memtator.world(), Cursor(T)),
            };
        }

        pub fn addAccess(app: *App, access: *ecs.Access(ecs.DefaultFlagInt)) void {
            access.res_read_write.insert(app.resources.resource_flags.getFlag(EventStore(T)));
        }

        /// The next event, by value: a system that also writes the type may grow the list while it reads.
        pub fn next(self: Self) ?T {
            const store = self.store;
            const cursor = self.cursor;
            const end = store.first + store.list.items.len;
            // Behind the oldest that is kept, or ahead of a store that was registered anew.
            if (cursor.next < store.first or cursor.next > end) cursor.next = store.first;
            if (cursor.next == end) return null;
            defer cursor.next += 1;
            return store.list.items[@intCast(cursor.next - store.first)];
        }

        /// Skips what has not been read, for a system that must not act on what happened before now.
        pub fn clear(self: Self) void {
            self.cursor.next = self.store.first + self.store.list.items.len;
        }
    };
}

/// Sends events of type `T`. Every reader that runs later sees them, in the same schedule too.
pub fn EventWriter(comptime T: type) type {
    return struct {
        const Self = @This();

        store: *EventStore(T),
        gpa: std.mem.Allocator,

        pub fn fromWorld(app: *App) ecs.EcsError!Self {
            return .{ .store = try app.getResource(EventStore(T)), .gpa = app.memtator.world() };
        }

        pub fn addAccess(app: *App, access: *ecs.Access(ecs.DefaultFlagInt)) void {
            const flag = app.resources.resource_flags.getFlag(EventStore(T));
            access.res_read_write.insert(flag);
            access.res_write.insert(flag);
        }

        pub fn send(self: Self, event: T) !void {
            try self.store.send(self.gpa, event);
        }
    };
}

const Ping = struct { n: u32 };
const Schedule = enum { first, second };

const Seen = struct {
    list: std.ArrayList(u32) = .empty,
    sent: u32 = 0,

    pub fn deinit(self: *Seen, gpa: std.mem.Allocator) void {
        self.list.deinit(gpa);
    }
};

fn testApp() !*App {
    const app = try App.init(std.testing.allocator, std.Io.Threaded.global_single_threaded.io(), null);
    errdefer app.deinit();
    try app.addEvent(Ping);
    try app.addResource(Seen{});
    return app;
}

fn sendNext(writer: EventWriter(Ping), seen: App.ResMut(Seen)) !void {
    seen.inner.sent += 1;
    try writer.send(.{ .n = seen.inner.sent });
}

fn sendElsewhere(writer: EventWriter(Ping), seen: App.ResMut(Seen)) !void {
    try sendNext(writer, seen);
}

fn record(reader: EventReader(Ping), seen: App.ResMut(Seen), alloc: App.Alloc) !void {
    while (reader.next()) |event| try seen.inner.list.append(alloc.gpa, event.n);
}

test "a reader gets each event once: in the frame it was sent, and after runs that it sat out" {
    const app = try testApp();
    defer app.deinit();
    try app.addSystem(Schedule.first, ecs.Chain(.{ &sendNext, &record }));
    try app.addSystem(Schedule.second, &sendElsewhere);
    const seen = &(try app.resource(Seen)).list;

    app.run(Schedule.first);
    try std.testing.expectEqualSlices(u32, &.{1}, seen.items);

    // The reader sits out two sends, one of them before an ageing, and a run with nothing new gives nothing.
    app.run(Schedule.second);
    app.ageEvents();
    app.run(Schedule.second);
    app.run(Schedule.first);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, seen.items);
}

test "an event is kept through one whole span between two ageings, and a late reader starts with the oldest" {
    const app = try testApp();
    defer app.deinit();
    try app.addSystem(Schedule.first, &sendNext);
    try app.addSystem(Schedule.second, &record);
    const seen = &(try app.resource(Seen)).list;
    const store = try app.events(Ping);

    app.run(Schedule.first);
    app.ageEvents();
    app.run(Schedule.first);
    try std.testing.expectEqual(@as(usize, 2), store.list.items.len);
    app.ageEvents();
    app.run(Schedule.first);
    app.ageEvents();
    try std.testing.expectEqual(@as(u64, 2), store.first);

    // A first run, with a cursor behind everything that is kept.
    app.run(Schedule.second);
    try std.testing.expectEqualSlices(u32, &.{3}, seen.items);

    // It falls behind again, past what two ageings keep, and goes on with the oldest.
    for (0..4) |_| {
        app.run(Schedule.first);
        app.ageEvents();
    }
    app.run(Schedule.second);
    try std.testing.expectEqualSlices(u32, &.{ 3, 7 }, seen.items);

    // With nothing sent, two ageings empty the store and the numbers stay where they are.
    app.ageEvents();
    app.ageEvents();
    try std.testing.expectEqual(@as(usize, 0), store.list.items.len);
    try std.testing.expectEqual(@as(u64, 7), store.first);
    app.run(Schedule.second);
    try std.testing.expectEqual(@as(usize, 2), seen.items.len);

    // What is cleared reaches nobody, and what is sent after it does.
    app.run(Schedule.first);
    store.clear();
    app.run(Schedule.first);
    app.run(Schedule.second);
    try std.testing.expectEqualSlices(u32, &.{ 3, 7, 9 }, seen.items);
}

fn echoSmall(reader: EventReader(Ping), writer: EventWriter(Ping), seen: App.ResMut(Seen), alloc: App.Alloc) !void {
    while (reader.next()) |event| {
        try seen.inner.list.append(alloc.gpa, event.n);
        // Enough to move the list, which a reader that held a slice of it would not survive.
        if (event.n < 64) for (0..2) |_| try writer.send(.{ .n = event.n * 2 });
    }
}

test "a system reads what it sends itself while the list grows under it" {
    const app = try testApp();
    defer app.deinit();
    try app.addSystem(Schedule.first, &echoSmall);
    try (try app.events(Ping)).send(app.memtator.world(), .{ .n = 1 });

    app.run(Schedule.first);
    const seen = (try app.resource(Seen)).list.items;
    // 1, two 2s, four 4s and so on up to 64.
    try std.testing.expectEqual(@as(usize, 127), seen.len);
    try std.testing.expectEqual(@as(u32, 64), seen[seen.len - 1]);
}

fn recordAgain(reader: EventReader(Ping), seen: App.ResMut(Seen), alloc: App.Alloc) !void {
    while (reader.next()) |event| try seen.inner.list.append(alloc.gpa, event.n + 100);
}

fn recordTwice(a: EventReader(Ping), b: EventReader(Ping), seen: App.ResMut(Seen), alloc: App.Alloc) !void {
    try seen.inner.list.append(alloc.gpa, a.next().?.n + 200);
    while (b.next()) |event| try seen.inner.list.append(alloc.gpa, event.n + 300);
    try std.testing.expect(a.next() == null);
}

test "two systems each get every event, and two readers in one system share them" {
    const app = try testApp();
    defer app.deinit();
    try app.addSystem(Schedule.first, ecs.Chain(.{ &sendNext, &sendElsewhere, &record, &recordAgain, &recordTwice }));

    app.run(Schedule.first);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 101, 102, 201, 302 }, (try app.resource(Seen)).list.items);
}

const Pong = struct { n: u32 };

fn recordBoth(pings: EventReader(Ping), pongs: EventReader(Pong), seen: App.ResMut(Seen), alloc: App.Alloc) !void {
    while (pings.next()) |event| try seen.inner.list.append(alloc.gpa, event.n);
    while (pongs.next()) |event| try seen.inner.list.append(alloc.gpa, event.n);
}

test "readers of two event types in one system have a cursor each" {
    const app = try testApp();
    defer app.deinit();
    try app.addEvent(Pong);
    try app.addSystem(Schedule.first, &recordBoth);
    for ([_]u32{ 1, 2 }) |n| try (try app.events(Ping)).send(app.memtator.world(), .{ .n = n });
    try (try app.events(Pong)).send(app.memtator.world(), .{ .n = 9 });

    app.run(Schedule.first);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 9 }, (try app.resource(Seen)).list.items);
}

fn readOnly(_: EventReader(Ping)) !void {}
fn readToo(_: EventReader(Ping)) !void {}
fn writeOnly(_: EventWriter(Ping)) !void {}

test "readers run side by side and a writer runs apart from them" {
    const app = try testApp();
    defer app.deinit();
    try app.addSystem(Schedule.first, .{ &readOnly, &record });
    try app.addSystem(Schedule.second, .{ &readToo, &writeOnly });

    try app.systems.runPar(Schedule.first, app);
    try app.systems.runPar(Schedule.second, app);
    try std.testing.expectEqual(@as(usize, 1), app.systems.schedule_order.getPtr(.from(Schedule.first)).?.batch_count);
    try std.testing.expectEqual(@as(usize, 2), app.systems.schedule_order.getPtr(.from(Schedule.second)).?.batch_count);
}

test "a second addEvent keeps the store and ages it once" {
    const app = try testApp();
    defer app.deinit();
    const store = try app.events(Ping);
    try store.send(app.memtator.world(), .{ .n = 1 });
    try app.addEvent(Ping);
    try std.testing.expectEqual(store, try app.events(Ping));

    app.ageEvents();
    try std.testing.expectEqual(@as(usize, 1), store.list.items.len);
    app.ageEvents();
    try std.testing.expectEqual(@as(usize, 0), store.list.items.len);
}
