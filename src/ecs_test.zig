const std = @import("std");
const e = @import("ecs.zig");

test {
    _ = @import("events.zig");
    _ = @import("jobs.zig");
}

const expect = std.testing.expect;
const Entity = e.Entity;
const ArchType = e.ArchType;
const App = e.App;
const EcsError = e.EcsError;

fn testIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

test "typed relationship indexes and endpoint lifecycle" {
    const One = struct {
        pub const cardinality = @import("relationships.zig").Cardinality.one;
    };
    const Many = struct {};
    const Marker = struct {};
    const app = App;
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    const commands = world.getCommands();
    const a = try commands.spawn(.{Marker{}});
    const b = try commands.spawn(.{Marker{}});
    const c = try commands.spawn(.{Marker{}});
    world.flushCommands();

    try world.addRelation(One, a, b);
    try world.addRelation(One, a, c);
    const one = world.relationStore(One).?;
    try expect(one.target(a).? == c);
    var old_sources = one.sources(b);
    try expect(old_sources.next() == null);
    var sources = one.sources(c);
    try expect(sources.next().? == a and sources.next() == null);

    try commands.addRelation(Many, a, b);
    try commands.addRelation(Many, a, c);
    try commands.addRelation(Many, a, b);
    try expect(world.relationStore(Many) == null);
    world.flushCommands();
    const many = world.relationStore(Many).?;
    try expect(many.contains(a, b) and many.contains(a, c));
    var targets = many.targets(a);
    var count: usize = 0;
    while (targets.next()) |_| count += 1;
    try expect(count == 2);

    try commands.removeRelation(Many, a, b);
    world.flushCommands();
    try expect(!many.contains(a, b) and many.contains(a, c));
    try commands.despawn(c);
    world.flushCommands();
    try expect(one.target(a) == null and !many.contains(a, c));
    const replacement = try commands.spawn(.{Marker{}});
    world.flushCommands();
    try expect(replacement.id() == c.id() and replacement.gen() != c.gen());
    try std.testing.expectError(error.EntityNotFound, world.addRelation(Many, a, c));
    try world.addRelation(Many, a, replacement);
    try commands.despawn(a);
    world.flushCommands();
    var remaining = many.sources(replacement);
    try expect(remaining.next() == null);
}

test "failed relationship replacement leaves the old edge intact" {
    const One = struct {
        pub const cardinality = @import("relationships.zig").Cardinality.one;
    };
    const Store = @import("relationships.zig").Store(One);
    const scenario = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var store: Store = .{};
            defer store.deinit(allocator);
            const a = Entity.new(1);
            const b = Entity.new(2);
            const c = Entity.new(3);
            try store.add(allocator, a, b);
            for (0..5) |i| {
                try store.add(allocator, Entity.new(@intCast(i + 4)), Entity.new(@intCast(i + 20)));
            }
            store.add(allocator, a, c) catch |err| {
                try expect(store.target(a).? == b);
                try expect(store.contains(a, b) and !store.contains(a, c));
                return err;
            };
            try expect(store.target(a).? == c and !store.contains(a, b));
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, scenario.run, .{});
}

test "relationship indexes remain consistent after repeated churn" {
    const One = struct {
        pub const cardinality = @import("relationships.zig").Cardinality.one;
    };
    const Store = @import("relationships.zig").Store(One);
    var store: Store = .{};
    defer store.deinit(std.testing.allocator);
    var expected: [128]Entity = undefined;
    for (0..4096) |i| {
        const source = Entity.new(@intCast(i % expected.len + 1));
        const target = Entity.new(@intCast((i * 13 + i / expected.len) % expected.len + 1));
        try store.add(std.testing.allocator, source, target);
        expected[i % expected.len] = target;
    }
    for (expected, 0..) |target, i| {
        const source = Entity.new(@intCast(i + 1));
        try expect(store.target(source).? == target and store.contains(source, target));
        var matches: usize = 0;
        var sources = store.sources(target);
        while (sources.next()) |found| {
            if (found == source) matches += 1;
        }
        try expect(matches == 1);
    }
    for (0..expected.len) |i| store.removeEntity(Entity.new(@intCast(i + 1)));
    try expect(store.pairs.count() == 0 and store.source_heads.count() == 0 and store.target_heads.count() == 0);
}

test "many-target relationships unlink all indexes including self edges" {
    const Many = struct {};
    const Store = @import("relationships.zig").Store(Many);
    var store: Store = .{};
    defer store.deinit(std.testing.allocator);
    for (1..33) |i| {
        for (1..17) |j| try store.add(std.testing.allocator, Entity.new(@intCast(i)), Entity.new(@intCast(j)));
    }
    for (1..33) |i| {
        for (1..17) |j| {
            if ((i + j) % 2 == 0) try expect(store.remove(Entity.new(@intCast(i)), Entity.new(@intCast(j))));
        }
    }
    for (1..17) |i| {
        const target = Entity.new(@intCast(i));
        var sources = store.sources(target);
        var count: usize = 0;
        while (sources.next()) |source| {
            try expect((source.id() + i) % 2 == 1 and store.contains(source, target));
            count += 1;
        }
        try expect(count == 16);
    }
    try store.add(std.testing.allocator, Entity.new(1), Entity.new(1));
    for (1..33) |i| store.removeEntity(Entity.new(@intCast(i)));
    try expect(store.pairs.count() == 0 and store.source_heads.count() == 0 and store.target_heads.count() == 0);
}

test "stable identities and entity remapping preserve generations" {
    const refs = @import("entity_refs.zig");
    const Marker = struct {};
    const app = App;
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    const commands = world.getCommands();
    const a = try commands.spawn(.{Marker{}});
    const b = try commands.spawn(.{Marker{}});
    world.flushCommands();
    const id: refs.StableId = @fromBackingInt(@intCast(42));
    try world.bindStableId(a, id);
    try world.bindStableId(a, id);
    try expect(world.resolveStableId(id).? == a and world.stableId(a).? == id);
    try std.testing.expectError(error.DuplicateStableId, world.bindStableId(b, id));
    try std.testing.expectError(error.EntityAlreadyHasStableId, world.bindStableId(a, @fromBackingInt(@intCast(43))));

    var remap: refs.EntityRemap = .{};
    defer remap.deinit(std.testing.allocator);
    try remap.put(std.testing.allocator, a, b);
    try std.testing.expectError(error.DuplicateEntityMapping, remap.put(std.testing.allocator, a, a));
    try commands.despawn(a);
    world.flushCommands();
    try expect(world.resolveStableId(id) == null);
    const replacement = try commands.spawn(.{Marker{}});
    world.flushCommands();
    try expect(replacement.id() == a.id() and replacement.gen() != a.gen());
    try expect(try remap.require(a) == b);
    try std.testing.expectError(error.EntityMappingNotFound, remap.require(replacement));
    try std.testing.expectError(error.EntityNotFound, world.bindStableId(a, id));
    try world.bindStableId(replacement, id);
    try expect(world.resolveStableId(id).? == replacement);
}

test "change tracking uses independent consumers and preserves added ticks" {
    const Value = struct { n: u32 };
    const Tag = struct {};
    const Counts = struct { fast: u32 = 0, slow: u32 = 0 };
    const app = App;
    const Changed = app.QueryF(struct { value: *const Value }, .Changed(Value));
    const observers = struct {
        fn fast(q: Changed, counts: app.ResMut(Counts)) EcsError!void {
            var it = q.iter();
            while (it.next()) |_| counts.inner.fast += 1;
        }
        fn slow(q: Changed, counts: app.ResMut(Counts), _: app.Alloc) EcsError!void {
            var it = q.iter();
            while (it.next()) |_| counts.inner.slow += 1;
        }
    };
    const Schedule = enum { fast, slow };
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    try world.addResource(Counts{});
    try world.addSystem(Schedule.fast, &observers.fast);
    try world.addSystem(Schedule.slow, &observers.slow);
    const entity = try world.getCommands().spawn(.{Value{ .n = 1 }});
    world.flushCommands();
    world.run(Schedule.fast);
    world.run(Schedule.fast);
    try expect((try world.resource(Counts)).fast == 1);
    const before = world.world_tick;
    try world.components.addBundle(world.memtator.world(), world.world_tick, entity, .{ Value{ .n = 2 }, Tag{} });
    const Added = app.QueryF(struct { value: *const Value }, .Added(Value));
    var added = try Added.fromWorld(world);
    added.setLastRunTick(before -% 1);
    try expect(added.count() == 0 and !added.contains(entity));
    try std.testing.expectError(error.EntityNotFound, added.get(entity));
    var changed = try Changed.fromWorld(world);
    changed.setLastRunTick(before -% 1);
    try expect(changed.count() == 1 and changed.contains(entity));
    _ = try changed.get(entity);
    const Either = app.QueryF(struct { entity: Entity }, .Or(.Added(Value), .With(Tag)));
    var either = try Either.fromWorld(world);
    either.setLastRunTick(before -% 1);
    try expect(either.count() == 1 and either.contains(entity));
    world.run(Schedule.fast);
    world.run(Schedule.slow);
    world.run(Schedule.slow);
    const counts = try world.resource(Counts);
    try expect(counts.fast == 2 and counts.slow == 1);
    world.components.getSingleAndUpdate(world.world_tick, entity, Value).?.n = 3;
    world.run(Schedule.fast);
    world.run(Schedule.slow);
    try expect(counts.fast == 3 and counts.slow == 2);
}

test "change tracking handles tick wrap" {
    const Value = struct { n: u32 };
    const app = App;
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    world.world_tick = std.math.maxInt(u32) - 1;
    const entity = world.nextEntityId();
    try world.components.add(world.memtator.world(), world.world_tick, entity, Value{ .n = 1 });
    const last = world.world_tick;
    world.world_tick +%= 2;
    world.components.getSingleAndUpdate(world.world_tick, entity, Value).?.n = 2;
    const Changed = app.QueryF(struct { value: *const Value }, .Changed(Value));
    var query = try Changed.fromWorld(world);
    query.setLastRunTick(last);
    try expect(query.count() == 1 and query.contains(entity));
}

test "changes after an observer remain visible on its next run" {
    const Value = struct { n: u32 };
    const State = struct { observations: u32 = 0, wrote: bool = false };
    const app = App;
    const Observer = app.QueryF(struct { value: *const Value }, .Changed(Value));
    const Writer = app.Query(struct { value: *Value });
    const systems = struct {
        fn observe(q: Observer, state: app.ResMut(State)) EcsError!void {
            var it = q.iter();
            while (it.next()) |_| state.inner.observations += 1;
        }
        fn write(q: Writer, state: app.ResMut(State)) EcsError!void {
            if (state.inner.wrote) return;
            var it = q.iter();
            while (it.next()) |row| {
                row.value.n += 1;
                it.changed(Value);
            }
            state.inner.wrote = true;
        }
    };
    const Schedule = enum { update };
    for ([_]bool{ false, true }) |parallel| {
        const world = try app.init(std.testing.allocator, testIo(), null);
        defer world.deinit();
        try world.addResource(State{});
        _ = try world.getCommands().spawn(.{Value{ .n = 1 }});
        world.flushCommands();
        try world.addSystem(Schedule.update, &systems.observe);
        try world.addSystem(Schedule.update, &systems.write);
        if (parallel) {
            try world.systems.runPar(Schedule.update, world);
            try world.systems.runPar(Schedule.update, world);
            try world.systems.runPar(Schedule.update, world);
        } else {
            try world.systems.run(Schedule.update, world);
            try world.systems.run(Schedule.update, world);
            try world.systems.run(Schedule.update, world);
        }
        try expect((try world.resource(State)).observations == 2);
    }
}

test "editor component registry queues lifecycle-aware edits" {
    const Marker = struct {};
    const Mode = enum { idle, active };
    const Dependency = struct {};
    const Value = struct {
        n: u32 = 7,
        pub const Required = .{Dependency{}};
    };
    const HookCount = struct { added: u32 = 0, removed: u32 = 0 };
    const app = App;
    const hooks = struct {
        fn added(_: *Value, _: Entity, world: *app) EcsError!void {
            (try world.resource(HookCount)).added += 1;
        }
        fn removed(_: *Value, _: Entity, world: *app) EcsError!void {
            (try world.resource(HookCount)).removed += 1;
        }
    };
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    try world.addResource(HookCount{});
    try world.addOnAddHook(Value, &hooks.added);
    try world.addOnRemoveHook(Value, &hooks.removed);
    try world.registerEditorComponent(Value, "Value", .{ .n = 9 });
    try world.registerEditorComponent(Mode, "Mode", .active);
    try std.testing.expectError(error.DuplicateEditorComponent, world.registerEditorComponent(Value, "Other", .{}));
    const component = world.editorComponents()[0];
    const entity = try world.getCommands().spawn(.{Marker{}});
    world.flushCommands();
    const mode = world.editorComponents()[1];
    try mode.add(world, entity);
    try component.add(world, entity);
    try expect(component.read(world, entity) == null);
    world.flushCommands();
    const value: *const Value = @ptrCast(@alignCast(component.read(world, entity).?));
    try expect(value.n == 9 and (try world.resource(HookCount)).added == 1);
    const mode_value: *const Mode = @ptrCast(@alignCast(mode.read(world, entity).?));
    try expect(mode_value.* == .active);
    try expect(world.components.getSingle(entity, Dependency) != null);
    try std.testing.expectError(error.ComponentAlreadyExists, component.add(world, entity));
    const previous = world.world_tick -% 1;
    const mutable: *Value = @ptrCast(@alignCast(component.write(world, entity).?));
    mutable.n = 11;
    const Changed = app.QueryF(struct { value: *const Value }, .Changed(Value));
    var changed = try Changed.fromWorld(world);
    changed.setLastRunTick(previous);
    try expect(changed.contains(entity));
    try component.remove(world, entity);
    world.flushCommands();
    try expect(component.read(world, entity) == null and (try world.resource(HookCount)).removed == 1);
    try std.testing.expectError(error.ComponentNotFound, component.remove(world, entity));
    try world.getCommands().despawn(entity);
    try component.add(world, entity);
    const queued = world.commands.queue.items;
    try queued[0].run(queued[0].ptr, world);
    try std.testing.expectError(error.EntityNotFound, queued[1].run(queued[1].ptr, world));
    world.commands.queue.clearRetainingCapacity();
    try expect(!world.isValid(entity));
    const next = try world.getCommands().spawn(.{Marker{}});
    world.flushCommands();
    try component.add(world, next);
    world.flushCommands();
    try component.remove(world, next);
    try component.remove(world, next);
    const removals = world.commands.queue.items;
    try removals[0].run(removals[0].ptr, world);
    try std.testing.expectError(error.ComponentNotFound, removals[1].run(removals[1].ptr, world));
    world.commands.queue.clearRetainingCapacity();
}

// -------------------------------------
// tests
test "ecs" {
    const Foo = struct { n: i32 };
    const Bar = struct { n: i32 };
    const Baz = struct { n: i32 };

    const app = App;
    var ecs = try app.init(std.testing.allocator, testIo(), null);
    defer ecs.deinit();

    const alloc = ecs.memtator.world();

    const ent1 = ecs.nextEntityId();
    const ent2 = ecs.nextEntityId();

    try ecs.components.add(alloc, 0, ent1, Foo{ .n = 1 });
    try ecs.components.add(alloc, 0, ent1, Baz{ .n = 11 });
    try ecs.components.add(alloc, 0, ent1, Bar{ .n = 22 });
    try ecs.components.add(alloc, 0, ent2, Foo{ .n = 2 });
    try ecs.components.add(alloc, 0, ent2, Bar{ .n = 22 });

    try ecs.components.remove(alloc, ent2, Bar);
    try ecs.components.remove(alloc, ent2, Foo);

    const q1 = try app.Query(struct { entity: Entity, foo: *const Foo }).fromWorld(ecs);
    var viewIter = q1.iter();
    var count: u32 = 0;

    while (viewIter.next()) |en| {
        try expect(en.foo.n == 1);
        count += 1;
    }

    try expect(count == 1);

    const cmd = ecs.getCommands();
    try cmd.despawn(ent2);

    ecs.update();

    const q2 = try app.Query(struct { b: *const Baz, f: *const Foo }).fromWorld(ecs);
    var bazIter = q2.iter();
    count = 0;
    while (bazIter.next()) |en| {
        try expect(en.b.n == 11);
        count += 1;
    }

    try expect(count == 1);
}

test "commands" {
    const Foo = struct { n: i32 };

    const app = App;
    var ecs = try app.init(std.testing.allocator, testIo(), null);
    defer ecs.deinit();

    const cmd = ecs.getCommands();
    const entity = try cmd.spawn(.{Foo{ .n = 69 }});

    ecs.update();
    try expect(ecs.entities.count == 1);
    try expect(entity.id() == 1);

    const q = try App.Query(struct { entity: Entity, foo: *const Foo }).fromWorld(ecs);
    var view = q.iter();

    var count: u32 = 0;
    while (view.next()) |en| {
        try expect(en.foo.n == 69);
        count += 1;
    }

    try expect(count == 1);
}

test "system" {
    const Foo = struct { i: u32 };
    const Too = struct { i: u32 };
    const Bar = struct { i: u32 };
    const Liz = struct { i: u32 = 0 };

    const a = App;
    var world = try a.init(std.testing.allocator, testIo(), null);
    defer world.deinit();

    // -------------
    // setup
    const cmd = world.getCommands();

    _ = try cmd.spawn(.{
        Too{ .i = 32 },
        Foo{ .i = 69 },
    });

    try world.addResource(Bar{ .i = 420 });
    world.update();
    // -------------

    const sys = (struct {
        fn sys_test(
            c: a.Commands,
            query: a.Query(struct { foo: *const Foo }),
            bar: a.ResMut(Bar),
            liz: e.Local(Liz),
        ) EcsError!void {
            _ = try c.spawn(.{Foo{ .i = 21 }});
            try expect(liz.inner.i == 0);

            var it = query.iter();
            const en = it.next().?;
            try expect(en.foo.i == 69);
            try expect(bar.inner.i == 420);
        }
    }).sys_test;

    const sys2 = (struct {
        fn sys_test(
            c: a.Commands,
            query: a.Query(struct { foo: *const Foo, too: *Too }),
            bar: a.Res(Bar),
            liz: e.Local(Liz),
        ) EcsError!void {
            _ = try c.spawn(.{Foo{ .i = 22 }});

            var it = query.iter();

            const en = it.next().?;

            // var count: u32 = 0;
            // for (try query.iterSetMut(Too)) |_| {
            //     count += 1;
            // }

            liz.inner.i += 1;
            // std.debug.print("{d}>", .{liz.inner.i});

            // try expect(count == 1);
            try expect(en.foo.i == 69);
            try expect(en.too.i == 32);
            try expect(bar.inner.i == 420);
        }
    }).sys_test;

    const Schedule = enum {
        update,
    };

    try world.addSystem(Schedule.update, &sys);
    try world.addSystem(Schedule.update, &sys2);

    for (0..10) |_| {
        try world.systems.runPar(Schedule.update, world);
        world.update();
    }

    // try expect(world.entityCount() == 21);
}

test "local" {
    const app = App;
    var world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
}

test "scheduler ignores skipped active dependencies" {
    const Counter = struct { calls: u32 = 0 };
    const Ran = struct { count: u32 = 0 };

    const app = App;
    inline for (.{ false, true }) |parallel| {
        var world = try app.init(std.testing.allocator, testIo(), null);
        defer world.deinit();

        try world.addResource(Counter{});
        try world.addResource(Ran{});

        const Schedule = enum { update };

        const condition = (struct {
            fn run(w: *app, _: *e.ResourceRegistry(e.DefaultFlagInt)) EcsError!bool {
                const counter = try w.resource(Counter);
                counter.calls += 1;
                return counter.calls == 2;
            }
        }).run;

        const first = (struct {
            fn run() EcsError!void {}
        }).run;

        const second = (struct {
            fn run(ran: app.ResMut(Ran)) EcsError!void {
                ran.inner.count += 1;
            }
        }).run;

        try world.addSystemEx(Schedule.update, e.Chain(.{ &first, &second }), &condition);
        if (parallel) {
            try world.systems.runPar(Schedule.update, world);
        } else {
            try world.systems.run(Schedule.update, world);
        }

        try expect((try world.resource(Counter)).calls == 2);
        try expect((try world.resource(Ran)).count == 1);
    }
}

test "test_resource" {
    const TestRes = struct {
        a: u32 = 0,
    };

    const MissingRes = struct {};

    const res = TestRes{ .a = 69 };

    const app = App;
    var world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();

    try world.addResource(res);

    const r = try world.resource(TestRes);
    try std.testing.expect(r.a == 69);
    try std.testing.expect(world.resource(MissingRes) == EcsError.ResourceNotFound);
}

test "despawn removes only the requested entity" {
    const Foo = struct { n: u32 };
    const app = App;
    var world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    const cmd = world.getCommands();
    const first = try cmd.spawn(.{Foo{ .n = 1 }});
    const second = try cmd.spawn(.{Foo{ .n = 2 }});
    world.update();
    try cmd.despawn(first);
    world.update();
    try expect(!world.isValid(first));
    try expect(world.isValid(second));
    try expect(world.components.getSingle(second, Foo).?.n == 2);
    try expect(world.entityCount() == 1);
}

test "claimEntityId despawns existing slot generation" {
    const Foo = struct { n: i32 };

    const app = App;
    var world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();

    const cmd = world.getCommands();
    const original = try cmd.spawn(.{Foo{ .n = 1 }});
    world.update();

    var claimed = original;
    claimed.incGen();
    try world.claimEntityId(claimed);
    try cmd.spawnWithEntity(claimed, .{Foo{ .n = 2 }});
    world.update();

    const q = try app.Query(struct { entity: Entity, foo: *const Foo }).fromWorld(world);
    var it = q.iter();
    const row = it.next().?;
    try expect(row.entity == claimed);
    try expect(row.foo.n == 2);
    try expect(it.next() == null);
    try expect(world.entityCount() == 1);
}

test "despawn ignores a stale entity after its slot is reused" {
    const Foo = struct { n: u32 };
    const app = App;
    var world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    const cmd = world.getCommands();
    const original = try cmd.spawn(.{Foo{ .n = 1 }});
    world.update();
    try cmd.despawn(original);
    world.update();
    const replacement = try cmd.spawn(.{Foo{ .n = 2 }});
    world.update();
    try expect(original.id() == replacement.id());
    try expect(original.gen() != replacement.gen());
    try cmd.despawn(original);
    world.update();
    try expect(world.isValid(replacement));
    try expect(world.components.getSingle(replacement, Foo).?.n == 2);
}

test "world.deinit and despawn run OnDespawn hooks" {
    const app = App;
    var world = try app.init(std.testing.allocator, testIo(), null);
    const cmd = world.getCommands();
    // world.deinit is last because of the test

    const Counters = struct {
        pub var appends: usize = 0;
        pub var despawnHook_calls: usize = 0;
    };

    const TestComponent = struct {
        data: std.ArrayList(u8) = .empty,
    };

    const on_despawn = struct {
        fn run(
            comp: *TestComponent,
            _: Entity,
            w: *app,
        ) EcsError!void {
            Counters.despawnHook_calls += 1;
            comp.data.deinit(w.memtator.world());
        }
    }.run;

    const query = app.Query(struct { comp: *TestComponent });
    const sys = struct {
        fn run(alloc: app.Alloc, q: query) !void {
            var it = q.iter();
            while (it.next()) |entry| {
                Counters.appends += 1;
                try entry.comp.data.append(alloc.gpa, 32);
            }
        }
    }.run;

    const Schedule = enum { update };
    try world.addSystem(Schedule.update, &sys);
    try world.addOnDespawnHook(TestComponent, &on_despawn);

    const first = try cmd.spawn(.{TestComponent{}});
    _ = try cmd.spawn(.{TestComponent{}});
    world.update();

    const expected_ents = 2;
    const expected_appends = 2;

    try expect(world.entityCount() == expected_ents);
    world.run(Schedule.update);
    world.update();
    try expect(Counters.appends == expected_appends);

    try cmd.despawn(first);
    world.update();
    try expect(Counters.despawnHook_calls == 1);

    // World.deinit must run onDespawn hooks to prevent memory leak
    world.deinit();

    // Final checks
    try expect(Counters.appends == expected_appends);
    try expect(Counters.despawnHook_calls == 2);
}

test "temporary queries allocate match state from frame arena" {
    const Foo = struct { n: i32 };

    const app = App;
    var world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();

    const cmd = world.getCommands();
    _ = try cmd.spawn(.{Foo{ .n = 1 }});
    world.update();

    const before = world.memtator.stats().world_mem;
    for (0..64) |_| {
        const q = try app.Query(struct { foo: *const Foo }).fromWorld(world);
        try expect(q.count() == 1);
    }
    const after = world.memtator.stats().world_mem;

    try expect(after == before);
}

test "query filters support Or and Or3 shorthand" {
    const Foo = struct { n: i32 };
    const Bar = struct { n: i32 };
    const Baz = struct { n: i32 };

    const app = App;
    var world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();

    const foo_ent = world.nextEntityId();
    const bar_ent = world.nextEntityId();
    const baz_ent = world.nextEntityId();
    try world.components.add(world.memtator.world(), world.world_tick, foo_ent, Foo{ .n = 1 });
    try world.components.add(world.memtator.world(), world.world_tick, bar_ent, Bar{ .n = 2 });
    try world.components.add(world.memtator.world(), world.world_tick, baz_ent, Baz{ .n = 3 });

    const q_or = try app.QueryF(
        struct { entity: Entity },
        .Or(.With(Foo), .With(Bar)),
    ).fromWorld(world);
    try expect(q_or.count() == 2);

    const q_or3 = try app.QueryF(
        struct { entity: Entity },
        .Or3(.With(Foo), .With(Bar), .With(Baz)),
    ).fromWorld(world);
    try expect(q_or3.count() == 3);

    const q_or_ticks = try app.QueryF(
        struct { entity: Entity },
        .Or(.Added(Foo), .Changed(Bar)),
    ).fromWorld(world);
    var or_ticks_it = q_or_ticks.iter();
    var or_ticks_count: u32 = 0;
    while (or_ticks_it.next()) |_| {
        or_ticks_count += 1;
    }
    try expect(or_ticks_count == 2);

    const q_or3_ticks = try app.QueryF(
        struct { entity: Entity },
        .Or3(.Added(Foo), .Changed(Bar), .With(Baz)),
    ).fromWorld(world);
    var or3_ticks_it = q_or3_ticks.iter();
    var or3_ticks_count: u32 = 0;
    while (or3_ticks_it.next()) |_| {
        or3_ticks_count += 1;
    }
    try expect(or3_ticks_count == 3);
}

test "scene codec exports only registered component codecs" {
    const Foo = struct { n: i32 };
    const Bar = struct { n: i32 };

    const app = App;
    var src = try app.init(std.testing.allocator, testIo(), null);
    defer src.deinit();
    var dst = try app.init(std.testing.allocator, testIo(), null);
    defer dst.deinit();

    const foo_codec = struct {
        fn serialize(foo: *const Foo, w: *std.Io.Writer) !void {
            try w.writeInt(i32, foo.n, .little);
        }

        fn deserialize(foo: *Foo, _: std.mem.Allocator, r: *std.Io.Reader) !void {
            foo.* = .{ .n = try r.takeInt(i32, .little) };
        }
    };

    try src.registerComponentCodec(Foo, "Foo", foo_codec.serialize, foo_codec.deserialize);
    try dst.registerComponentCodec(Foo, "Foo", foo_codec.serialize, foo_codec.deserialize);

    const scene_impl = struct {
        fn write(_: *anyopaque, event: app.SceneWriteEvent, w: *std.Io.Writer) !void {
            switch (event) {
                .begin_scene => try w.writeByte('S'),
                .end_scene => try w.writeByte('s'),
                .begin_entity => |entity| {
                    try w.writeByte('E');
                    try w.writeInt(u64, @backingInt(entity), .little);
                },
                .end_entity => try w.writeByte('e'),
                .begin_component => |header| {
                    try w.writeByte('C');
                    try w.writeInt(u32, header.hash, .little);
                    try w.writeInt(u32, @intCast(header.size), .little);
                },
                .end_component => try w.writeByte('c'),
                .begin_resource => |header| {
                    try w.writeByte('R');
                    try w.writeInt(u32, header.hash, .little);
                    try w.writeInt(u32, @intCast(header.size), .little);
                },
                .end_resource => try w.writeByte('r'),
            }
        }

        fn read(_: *anyopaque, r: *std.Io.Reader) !app.SceneReadEvent {
            return switch (try r.takeByte()) {
                'S' => .begin_scene,
                's' => .end_scene,
                'E' => .{ .begin_entity = @fromBackingInt(try r.takeInt(u64, .little)) },
                'e' => .end_entity,
                'C' => .{ .begin_component = .{
                    .hash = try r.takeInt(u32, .little),
                    .name = "",
                    .size = try r.takeInt(u32, .little),
                } },
                'c' => .end_component,
                'R' => .{ .begin_resource = .{
                    .hash = try r.takeInt(u32, .little),
                    .name = "",
                    .size = try r.takeInt(u32, .little),
                } },
                'r' => .end_resource,
                else => error.MalformedScene,
            };
        }

        fn skip(_: *anyopaque, header: app.ComponentHeader, r: *std.Io.Reader) !void {
            try r.discardAll(header.size);
        }

        fn skipResource(_: *anyopaque, header: app.ResourceHeader, r: *std.Io.Reader) !void {
            try r.discardAll(header.size);
        }
    };

    var scene_state: u8 = 0;
    const scene = app.SceneCodec{
        .ptr = &scene_state,
        .writeEvent = scene_impl.write,
        .readEvent = scene_impl.read,
        .skipComponentPayload = scene_impl.skip,
        .skipResourcePayload = scene_impl.skipResource,
    };

    const entity = src.nextEntityId();
    try src.components.add(src.memtator.world(), 0, entity, Foo{ .n = 42 });
    try src.components.add(src.memtator.world(), 0, entity, Bar{ .n = 99 });

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try src.exportEntity(entity, &aw.writer, scene);

    var reader: std.Io.Reader = .fixed(aw.writer.buffered());
    const imported = Entity.new(77);
    try dst.importEntity(imported, &reader, scene);

    const foo = dst.components.getSingle(imported, Foo).?;
    try expect(foo.n == 42);
    try expect(dst.components.getSingle(imported, Bar) == null);
}

test "scene codec exports entities before registered resources" {
    const Foo = struct { n: i32 };
    const Res = struct { n: i32 };
    const OtherRes = struct { n: i32 };

    const app = App;
    var src = try app.init(std.testing.allocator, testIo(), null);
    defer src.deinit();
    var dst = try app.init(std.testing.allocator, testIo(), null);
    defer dst.deinit();

    const i32_codec = struct {
        fn serializeFoo(foo: *const Foo, w: *std.Io.Writer) !void {
            try w.writeInt(i32, foo.n, .little);
        }

        fn deserializeFoo(foo: *Foo, _: std.mem.Allocator, r: *std.Io.Reader) !void {
            foo.* = .{ .n = try r.takeInt(i32, .little) };
        }

        fn serializeRes(res: *const Res, w: *std.Io.Writer) !void {
            try w.writeInt(i32, res.n, .little);
        }

        fn deserializeRes(res: *Res, _: std.mem.Allocator, r: *std.Io.Reader) !void {
            res.* = .{ .n = try r.takeInt(i32, .little) };
        }
    };

    try src.registerComponentCodec(Foo, "Foo", i32_codec.serializeFoo, i32_codec.deserializeFoo);
    try dst.registerComponentCodec(Foo, "Foo", i32_codec.serializeFoo, i32_codec.deserializeFoo);
    try src.registerResourceCodec(Res, "Res", i32_codec.serializeRes, i32_codec.deserializeRes);
    try dst.registerResourceCodec(Res, "Res", i32_codec.serializeRes, i32_codec.deserializeRes);

    const scene_impl = struct {
        fn write(_: *anyopaque, event: app.SceneWriteEvent, w: *std.Io.Writer) !void {
            switch (event) {
                .begin_scene => try w.writeByte('S'),
                .end_scene => try w.writeByte('s'),
                .begin_entity => |entity| {
                    try w.writeByte('E');
                    try w.writeInt(u64, @backingInt(entity), .little);
                },
                .end_entity => try w.writeByte('e'),
                .begin_component => |header| {
                    try w.writeByte('C');
                    try w.writeInt(u32, header.hash, .little);
                    try w.writeInt(u32, @intCast(header.size), .little);
                },
                .end_component => try w.writeByte('c'),
                .begin_resource => |header| {
                    try w.writeByte('R');
                    try w.writeInt(u32, header.hash, .little);
                    try w.writeInt(u32, @intCast(header.size), .little);
                },
                .end_resource => try w.writeByte('r'),
            }
        }

        fn read(_: *anyopaque, r: *std.Io.Reader) !app.SceneReadEvent {
            return switch (try r.takeByte()) {
                'S' => .begin_scene,
                's' => .end_scene,
                'E' => .{ .begin_entity = @fromBackingInt(try r.takeInt(u64, .little)) },
                'e' => .end_entity,
                'C' => .{ .begin_component = .{
                    .hash = try r.takeInt(u32, .little),
                    .name = "",
                    .size = try r.takeInt(u32, .little),
                } },
                'c' => .end_component,
                'R' => .{ .begin_resource = .{
                    .hash = try r.takeInt(u32, .little),
                    .name = "",
                    .size = try r.takeInt(u32, .little),
                } },
                'r' => .end_resource,
                else => error.MalformedScene,
            };
        }

        fn skipComponent(_: *anyopaque, header: app.ComponentHeader, r: *std.Io.Reader) !void {
            try r.discardAll(header.size);
        }

        fn skipResource(_: *anyopaque, header: app.ResourceHeader, r: *std.Io.Reader) !void {
            try r.discardAll(header.size);
        }
    };

    var scene_state: u8 = 0;
    const scene = app.SceneCodec{
        .ptr = &scene_state,
        .writeEvent = scene_impl.write,
        .readEvent = scene_impl.read,
        .skipComponentPayload = scene_impl.skipComponent,
        .skipResourcePayload = scene_impl.skipResource,
    };

    const entity = src.nextEntityId();
    try src.components.add(src.memtator.world(), 0, entity, Foo{ .n = 7 });
    try src.addResource(Res{ .n = 123 });
    try src.addResource(OtherRes{ .n = 999 });

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try src.exportScene(&aw.writer, scene, Foo);
    const bytes = aw.writer.buffered();

    try expect(bytes[0] == 'S');
    try expect(bytes[1] == 'E');
    try expect(bytes[25] == 'R');
    try expect(bytes[39] == 's');

    var reader: std.Io.Reader = .fixed(bytes);
    try dst.importScene(&reader, scene);

    const foo = dst.components.getSingle(entity, Foo).?;
    try expect(foo.n == 7);

    const res = try dst.resource(Res);
    try expect(res.n == 123);
    try expect(dst.resource(OtherRes) == EcsError.ResourceNotFound);
}

test "archetype growth is geometric and preserves aligned data and ticks" {
    const Value = struct { n: u64 align(32) };
    const Tag = struct {};
    const Mode = enum { bundle, single, raw, migration };
    inline for (std.meta.tags(Mode)) |mode| {
        const app = App;
        const world = try app.init(std.testing.allocator, testIo(), null);
        defer world.deinit();
        const gpa = world.memtator.world();
        const flag = world.components.component_flags.getFlag(Value);
        var capacity: usize = 0;
        var allocations: usize = 0;
        for (0..257) |i| {
            const ent = world.nextEntityId();
            const value = Value{ .n = i };
            switch (mode) {
                .bundle => try world.components.addBundle(gpa, 3, ent, .{value}),
                .single => try world.components.add(gpa, 3, ent, value),
                .raw => try world.components.addRaw(gpa, 3, ent, flag, std.mem.asBytes(&value)),
                .migration => {
                    try world.components.add(gpa, 3, ent, value);
                    try world.components.add(gpa, 5, ent, Tag{});
                },
            }
            const arch = &world.components.archtypes.items[world.components.entity_lookup.get(ent).?];
            if (arch.capacity != capacity) {
                capacity = arch.capacity;
                allocations += 1;
            }
        }
        try expect(allocations <= 4);
        const query = try app.Query(struct { ent: Entity, value: *const Value }).fromWorld(world);
        var it = query.iter();
        var count: usize = 0;
        while (it.next()) |row| {
            try std.testing.expectEqual(@as(u64, row.ent.id() - 1), row.value.n);
            try expect(@intFromPtr(row.value) % 32 == 0);
            const arch = &world.components.archtypes.items[world.components.entity_lookup.get(row.ent).?];
            const tick = arch.getTickInfo(arch.entity_lookup.get(row.ent).?, arch.getMeta(flag).?);
            try std.testing.expectEqual(@as(u32, 3), tick.added);
            try std.testing.expectEqual(@as(u32, 3), tick.changed);
            count += 1;
        }
        try std.testing.expectEqual(@as(usize, 257), count);
    }
}

test "full archetype overwrites retain storage and failed growth leaves no row" {
    const Value = struct { n: u32 };
    const Other = struct { n: u32 };
    const app = App;
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    const gpa = world.memtator.world();
    var first: Entity = .placeholder;
    for (0..64) |i| {
        const ent = world.nextEntityId();
        if (i == 0) first = ent;
        try world.components.addBundle(gpa, 1, ent, .{ Value{ .n = 1 }, Other{ .n = 2 } });
    }
    const arch_id = world.components.entity_lookup.get(first).?;
    const arch = &world.components.archtypes.items[arch_id];
    const bytes = arch.bytes.ptr;
    const capacity = arch.capacity;
    try std.testing.expectEqual(capacity, arch.len);
    try world.components.addBundle(gpa, 2, first, .{Value{ .n = 3 }});
    try world.components.add(gpa, 3, first, Value{ .n = 4 });
    try arch.putSingle(gpa, &world.components.component_flags, 4, first, Value{ .n = 5 });
    try expect(arch.bytes.ptr == bytes);
    try std.testing.expectEqual(capacity, arch.capacity);
    try std.testing.expectEqual(arch_id, world.components.entity_lookup.get(first).?);
    try std.testing.expectEqual(@as(usize, 64), world.entityCount());
    try std.testing.expectEqual(@as(u32, 5), world.components.getSingle(first, Value).?.n);
    try std.testing.expectEqual(@as(u32, 2), world.components.getSingle(first, Other).?.n);
    const value_meta = arch.getMetaByHash(e.hashType(Value)).?;
    const value_tick = arch.getTickInfo(arch.entity_lookup.get(first).?, value_meta);
    try expect(value_tick.added == 1 and value_tick.changed == 4);

    // Fail the table allocation after the row lookup succeeds.
    try arch.entity_lookup.ensureUnusedCapacity(gpa, 1);
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const next = world.nextEntityId();
    try std.testing.expectError(error.OutOfMemory, arch.put(failing.allocator(), &world.components.component_flags, 5, next, .{ Value{ .n = 6 }, Other{ .n = 7 } }));
    try expect(!arch.entity_lookup.contains(next));
    try std.testing.expectEqual(@as(usize, 64), arch.len);
    try expect(arch.bytes.ptr == bytes);
    try arch.put(gpa, &world.components.component_flags, 5, next, .{ Value{ .n = 6 }, Other{ .n = 7 } });
    try std.testing.expectEqual(@as(usize, 65), arch.len);
}

test "local queries initialized at tick zero reuse their match allocation" {
    const Value = struct { n: u32 };
    const Tag = struct {};
    const app = App;
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    const gpa = world.memtator.world();
    var locals: e.ResourceRegistry(e.DefaultFlagInt) = .{};
    defer locals.deinit(gpa);
    try world.components.add(gpa, 0, world.nextEntityId(), Value{ .n = 1 });
    const Q = app.Query(struct { value: *const Value });
    const first = try Q.fromLocal(world, &locals);
    const matches = first.state.matched_archtypes.items.ptr;
    for (0..3) |_| {
        const query = try Q.fromLocal(world, &locals);
        try expect(query.state.matched_archtypes.items.ptr == matches);
        try std.testing.expectEqual(@as(usize, 1), query.count());
    }
    world.update();
    const query = try Q.fromLocal(world, &locals);
    try expect(query.state.matched_archtypes.items.ptr == matches);
    try world.components.addBundle(gpa, 1, world.nextEntityId(), .{ Value{ .n = 2 }, Tag{} });
    const refreshed = try Q.fromLocal(world, &locals);
    try std.testing.expectEqual(@as(usize, 2), refreshed.count());
}

test "changed uses query metadata across archetypes and supports unqueried components" {
    const Value = struct { n: u32 };
    const Optional = struct { n: u32 };
    const Outside = struct { n: u32 };
    const Missing = struct { n: u32 };
    const Tag = struct {};
    const app = App;
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    const gpa = world.memtator.world();
    for (0..2) |i| {
        const ent = world.nextEntityId();
        try world.components.addBundle(gpa, 3, ent, .{ Value{ .n = 1 }, Optional{ .n = 2 }, Outside{ .n = 3 } });
        if (i == 1) try world.components.add(gpa, 3, ent, Tag{});
    }
    world.world_tick = 10;
    const Row = struct { ent: Entity, meta: ArchType(e.DefaultFlagInt).Meta, tag: Tag, has_tag: e.Has(Tag), missing: ?*Missing, optional: ?*Optional, value: *Value };
    const query = try app.Query(Row).fromWorld(world);
    var it = query.iter();
    var count: usize = 0;
    while (it.next()) |row| {
        try expect(row.missing == null);
        try expect(row.has_tag.val == (row.ent.id() == 2));
        row.value.n += 1;
        row.optional.?.n += 1;
        it.changed(Value);
        it.changed(Optional);
        it.changed(Outside);
        const arch = &world.components.archtypes.items[world.components.entity_lookup.get(row.ent).?];
        inline for (.{ Value, Optional, Outside }) |C| {
            const tick = arch.getTickInfo(arch.entity_lookup.get(row.ent).?, arch.getMetaByHash(e.hashType(C)).?);
            try std.testing.expectEqual(@as(u32, 3), tick.added);
            try std.testing.expectEqual(@as(u32, 10), tick.changed);
        }
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    it.reset();
    try expect(it.next() != null);
    it.changed(Value);
    const filtered = try app.QueryF(Row, e.Filter.Changed(Value)).fromWorld(world);
    var filtered_it = filtered.iter();
    count = 0;
    while (filtered_it.next()) |_| {
        filtered_it.changed(Optional);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "scheduler compaction preserves dependencies and order across passes" {
    const Log = struct {
        values: std.ArrayList(u8) = .empty,
        pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            self.values.deinit(gpa);
        }
    };
    const app = App;
    const Sys = struct {
        fn first(log: app.ResMut(Log), alloc: app.Alloc) EcsError!void {
            try log.inner.values.append(alloc.gpa, 1);
        }
        fn second(log: app.ResMut(Log), alloc: app.Alloc, _: app.Commands) EcsError!void {
            try log.inner.values.append(alloc.gpa, 2);
        }
        fn third(log: app.ResMut(Log), alloc: app.Alloc, _: e.Local(struct {})) EcsError!void {
            try log.inner.values.append(alloc.gpa, 3);
        }
    };
    inline for (.{ false, true }) |parallel| {
        inline for (.{ false, true }) |chain| {
            const world = try app.init(std.testing.allocator, testIo(), null);
            defer world.deinit();
            try world.addResource(Log{});
            const Schedule = enum { update };
            if (chain) {
                try world.addSystem(Schedule.update, e.Chain(.{ &Sys.first, &Sys.second, &Sys.third }));
            } else {
                try world.addSystem(Schedule.update, .{ &Sys.first, &Sys.second, &Sys.third });
            }
            const schedule = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
            // Put a blocked system first, forcing the sequential scheduler to revisit survivors.
            if (chain) std.mem.swap(@TypeOf(schedule.systems.items[0]), &schedule.systems.items[0], &schedule.systems.items[1]);
            if (parallel) {
                try world.systems.runPar(Schedule.update, world);
                try std.testing.expectEqual(@as(usize, 3), schedule.batch_count);
            } else {
                try world.systems.run(Schedule.update, world);
            }
            try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, (try world.resource(Log)).values.items);
        }
    }
}

test "command queue survives frame resets and drains commands appended during flush" {
    const Value = struct { n: u32 };
    const app = App;
    const Enqueue = struct {
        fn run(_: *anyopaque, world: *app) EcsError!void {
            const cmd = world.getCommands();
            _ = try cmd.spawn(.{Value{ .n = 42 }});
        }
    };
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    const cmd = world.getCommands();
    for (0..64) |_| _ = try cmd.spawn(.{Value{ .n = 1 }});
    var context: u8 = 0;
    try cmd.add(.{ .ptr = &context, .run = Enqueue.run });
    const queue_ptr = world.commands.queue.items.ptr;
    const queue_capacity = world.commands.queue.capacity;
    world.update();
    try std.testing.expectEqual(@as(usize, 65), world.entityCount());
    try std.testing.expectEqual(@as(usize, 0), world.commands.queue.items.len);
    const scratch = try world.memtator.frame().alloc(u8, 8192);
    @memset(scratch, 0xa5);
    for (0..3) |_| {
        const ent = try cmd.spawn(.{Value{ .n = 9 }});
        try expect(world.commands.queue.items.ptr == queue_ptr);
        try std.testing.expectEqual(queue_capacity, world.commands.queue.capacity);
        world.update();
        try std.testing.expectEqual(@as(u32, 9), world.components.getSingle(ent, Value).?.n);
    }
}

test "system sets keep compatible members parallel and separate conflicts" {
    const Marker = struct {};
    const app = App;
    const Schedule = enum { update };
    const GameSet = enum { work };
    const Spawn = struct {
        fn first(cmd: app.Commands) EcsError!void {
            _ = try cmd.spawn(.{Marker{}});
        }
        fn second(cmd: app.Commands) EcsError!void {
            _ = try cmd.spawn(.{Marker{}});
        }
    };

    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    try world.addSystemWith(Schedule.update, .{ &Spawn.first, &Spawn.second }, .{ .sets = .{GameSet.work} });
    try world.systems.runPar(Schedule.update, world);
    const schedule = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
    try std.testing.expectEqual(@as(usize, 1), schedule.batch_count);
    world.flushCommands();
    try std.testing.expectEqual(@as(usize, 2), world.entityCount());

    const Counter = struct { n: u32 = 0 };
    const Work = struct {
        fn write(value: app.ResMut(Counter)) EcsError!void {
            value.inner.n += 1;
        }
        fn read(value: app.Res(Counter)) EcsError!void {
            _ = value.inner.n;
        }
    };
    const ConflictSchedule = enum { update };
    const other = try app.init(std.testing.allocator, testIo(), null);
    defer other.deinit();
    try other.addResource(Counter{});
    try other.addSystemWith(ConflictSchedule.update, .{ &Work.write, &Work.read }, .{ .sets = .{GameSet.work} });
    try other.systems.runPar(ConflictSchedule.update, other);
    const conflict = other.systems.schedule_order.getPtr(.from(ConflictSchedule.update)).?;
    try std.testing.expectEqual(@as(usize, 2), conflict.batch_count);
    try std.testing.expectEqual(@as(u32, 1), (try other.resource(Counter)).n);
}

test "set chains order systems across empty sets, skipped systems and batches" {
    const Trace = struct {
        values: [8]u8 = undefined,
        len: usize = 0,
        fn push(self: *@This(), value: u8) void {
            self.values[self.len] = value;
            self.len += 1;
        }
    };
    const app = App;
    const Schedule = enum { update };
    const GameSet = enum { input, movement, empty, filtered, output };
    const Systems = struct {
        fn inputA(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(1);
        }
        fn inputB(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(2);
        }
        fn movement(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(3);
        }
        fn filtered(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(9);
        }
        fn output(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(4);
        }
    };
    const Conditions = struct {
        fn never(_: *app, _: *e.ResourceRegistry(e.DefaultFlagInt)) EcsError!bool {
            return false;
        }
    };

    inline for (.{ false, true }) |parallel| {
        const world = try app.init(std.testing.allocator, testIo(), null);
        defer world.deinit();
        try world.addResource(Trace{});
        try world.chainSets(Schedule.update, .{ GameSet.input, GameSet.movement, GameSet.empty, GameSet.filtered, GameSet.output });
        try world.addSystemWith(Schedule.update, .{ &Systems.inputA, &Systems.inputB }, .{ .sets = .{GameSet.input} });
        try world.addSystemWith(Schedule.update, &Systems.movement, .{ .sets = .{GameSet.movement} });
        try world.addSystemWith(Schedule.update, &Systems.filtered, .{ .sets = .{GameSet.filtered}, .condition = &Conditions.never });
        try world.addSystemWith(Schedule.update, &Systems.output, .{ .sets = .{GameSet.output} });

        if (parallel) {
            try world.systems.runPar(Schedule.update, world);
        } else {
            try world.systems.run(Schedule.update, world);
        }

        const trace = try world.resource(Trace);
        try std.testing.expectEqual(@as(usize, 4), trace.len);
        const first = trace.values[0];
        const second = trace.values[1];
        try expect((first == 1 and second == 2) or (first == 2 and second == 1));
        try expect(trace.values[2] == 3 and trace.values[3] == 4);
        if (parallel) {
            const schedule = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
            try std.testing.expectEqual(@as(usize, 4), schedule.batch_count);
        }
    }
}

test "set order leaves unrelated systems free and composes with system chains" {
    const Trace = struct {
        values: [8]u8 = undefined,
        len: usize = 0,
        fn push(self: *@This(), value: u8) void {
            self.values[self.len] = value;
            self.len += 1;
        }
    };
    const app = App;
    const Schedule = enum { update };
    const GameSet = enum { a, b };
    const Empty = struct {
        fn a() EcsError!void {}
        fn b() EcsError!void {}
        fn outside() EcsError!void {}
    };

    const free_world = try app.init(std.testing.allocator, testIo(), null);
    defer free_world.deinit();
    try free_world.orderSets(Schedule.update, GameSet.a, .before, GameSet.b);
    try free_world.addSystemWith(Schedule.update, &Empty.a, .{ .sets = .{GameSet.a} });
    try free_world.addSystemWith(Schedule.update, &Empty.b, .{ .sets = .{GameSet.b} });
    try free_world.addSystem(Schedule.update, &Empty.outside);
    try free_world.systems.runPar(Schedule.update, free_world);
    const schedule = free_world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
    try std.testing.expectEqual(@as(usize, 2), schedule.batch_count);
    try std.testing.expectEqual(@as(usize, 0), free_world.systems.systems.get(schedule.systems.items[0].id).?.batch_id);
    try std.testing.expectEqual(@as(usize, 1), free_world.systems.systems.get(schedule.systems.items[1].id).?.batch_id);
    try std.testing.expectEqual(@as(usize, 0), free_world.systems.systems.get(schedule.systems.items[2].id).?.batch_id);

    const Chained = struct {
        fn first(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(1);
        }
        fn second(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(2);
        }
        fn due(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(3);
        }
    };
    inline for (.{ false, true }) |parallel| {
        const world = try app.init(std.testing.allocator, testIo(), null);
        defer world.deinit();
        try world.addResource(Trace{});
        try world.orderSets(Schedule.update, GameSet.b, .after, GameSet.a);
        try world.addSystemWith(Schedule.update, e.Chain(.{ &Chained.first, &Chained.second }), .{ .sets = .{GameSet.a} });
        try world.addSystemWith(Schedule.update, &Chained.due, .{ .sets = .{GameSet.b} });

        if (parallel) {
            try world.systems.runPar(Schedule.update, world);
        } else {
            try world.systems.run(Schedule.update, world);
        }
        const trace = try world.resource(Trace);
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, trace.values[0..trace.len]);
    }
}

test "multiple set membership runs once and evaluates its condition once" {
    const Trace = struct {
        values: [8]u8 = undefined,
        len: usize = 0,
        fn push(self: *@This(), value: u8) void {
            self.values[self.len] = value;
            self.len += 1;
        }
    };
    const EvalCount = struct { n: u32 = 0 };
    const app = App;
    const Schedule = enum { update };
    const FlowSet = enum { pre, post };
    const GroupSet = enum { a, b };
    const TagSet = enum { shared };
    const Systems = struct {
        fn pre(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(1);
        }
        fn shared(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(2);
        }
        fn post(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(3);
        }
    };
    const Conditions = struct {
        fn check(world: *app, _: *e.ResourceRegistry(e.DefaultFlagInt)) EcsError!bool {
            (try world.resource(EvalCount)).n += 1;
            return true;
        }
    };

    inline for (.{ false, true }) |parallel| {
        const world = try app.init(std.testing.allocator, testIo(), null);
        defer world.deinit();
        try world.addResource(Trace{});
        try world.addResource(EvalCount{});
        try world.orderSets(Schedule.update, FlowSet.pre, .before, GroupSet.a);
        try world.orderSets(Schedule.update, FlowSet.pre, .before, GroupSet.b);
        try world.orderSets(Schedule.update, GroupSet.a, .before, FlowSet.post);
        try world.orderSets(Schedule.update, GroupSet.b, .before, FlowSet.post);
        try world.addSystemWith(Schedule.update, &Systems.pre, .{ .sets = .{FlowSet.pre} });
        try world.addSystemWith(Schedule.update, &Systems.shared, .{
            .sets = .{ GroupSet.a, GroupSet.b, TagSet.shared },
            .condition = &Conditions.check,
        });
        try world.addSystemWith(Schedule.update, &Systems.post, .{ .sets = .{FlowSet.post} });

        if (parallel) {
            try world.systems.runPar(Schedule.update, world);
        } else {
            try world.systems.run(Schedule.update, world);
        }
        const trace = try world.resource(Trace);
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, trace.values[0..trace.len]);
        try std.testing.expectEqual(@as(u32, 1), (try world.resource(EvalCount)).n);
    }
}

test "invalid set configurations fail without partial registration" {
    const app = App;
    const Schedule = enum { update };
    const GameSet = enum { a, b, c };
    const Sys = struct {
        fn one() EcsError!void {}
        fn two() EcsError!void {}
        fn valid() EcsError!void {}
    };
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();

    try std.testing.expectError(
        EcsError.SystemDependencyCycle,
        world.orderSets(Schedule.update, GameSet.a, .before, GameSet.a),
    );
    try expect(world.systems.schedule_order.getPtr(.from(Schedule.update)) == null);

    try world.orderSets(Schedule.update, GameSet.a, .before, GameSet.b);
    try world.orderSets(Schedule.update, GameSet.a, .before, GameSet.b);
    {
        const schedule = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
        try std.testing.expectEqual(@as(usize, 2), schedule.sets.items.len);
        for (schedule.sets.items) |set_entry| {
            if (std.mem.eql(u8, set_entry.debug, "a")) {
                try std.testing.expectEqual(@as(usize, 1), set_entry.successors.items.len);
            }
        }
    }

    try std.testing.expectError(
        EcsError.SystemDependencyCycle,
        world.orderSets(Schedule.update, GameSet.b, .before, GameSet.a),
    );
    try std.testing.expectError(
        EcsError.SystemDependencyCycle,
        world.chainSets(Schedule.update, .{ GameSet.b, GameSet.c, GameSet.a }),
    );
    {
        const schedule = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
        try std.testing.expectEqual(@as(usize, 2), schedule.sets.items.len);
        for (schedule.sets.items) |set_entry| {
            if (std.mem.eql(u8, set_entry.debug, "a")) {
                try std.testing.expectEqual(@as(usize, 1), set_entry.successors.items.len);
            }
            if (std.mem.eql(u8, set_entry.debug, "b")) {
                try std.testing.expectEqual(@as(usize, 0), set_entry.successors.items.len);
            }
        }
    }

    try std.testing.expectError(
        EcsError.SystemDependencyCycle,
        world.addSystemWith(Schedule.update, e.Chain(.{ &Sys.one, &Sys.two }), .{ .sets = .{ GameSet.a, GameSet.b } }),
    );
    try std.testing.expectEqual(@as(usize, 0), world.systems.systems.count());
    {
        const schedule = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
        try std.testing.expectEqual(@as(usize, 0), schedule.systems.items.len);
        try std.testing.expectEqual(@as(usize, 2), schedule.sets.items.len);
    }

    try world.addSystemWith(Schedule.update, &Sys.valid, .{ .sets = .{GameSet.a} });
    try world.systems.runPar(Schedule.update, world);
    const schedule = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
    try std.testing.expectEqual(@as(usize, 1), schedule.systems.items.len);
}

test "clearing schedules removes set metadata and permits reload" {
    const Trace = struct {
        values: [8]u8 = undefined,
        len: usize = 0,
        fn push(self: *@This(), value: u8) void {
            self.values[self.len] = value;
            self.len += 1;
        }
    };
    const app = App;
    const Schedule = enum { update };
    const GameSet = enum { a, b };
    const Systems = struct {
        fn first(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(1);
        }
        fn second(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(2);
        }
    };
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    try world.addResource(Trace{});

    try world.orderSets(Schedule.update, GameSet.a, .before, GameSet.b);
    try world.addSystemWith(Schedule.update, &Systems.first, .{ .sets = .{GameSet.a} });
    try world.addSystemWith(Schedule.update, &Systems.second, .{ .sets = .{GameSet.b} });
    try world.systems.runPar(Schedule.update, world);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, (try world.resource(Trace)).values[0..2]);

    world.systems.clear(world.memtator.world());
    try std.testing.expectEqual(@as(usize, 0), world.systems.systems.count());
    try std.testing.expectEqual(@as(usize, 0), world.systems.schedule_order.count());

    (try world.resource(Trace)).len = 0;
    try world.orderSets(Schedule.update, GameSet.a, .before, GameSet.b);
    try world.addSystemWith(Schedule.update, &Systems.first, .{ .sets = .{GameSet.a} });
    try world.addSystemWith(Schedule.update, &Systems.second, .{ .sets = .{GameSet.b} });
    try world.systems.runPar(Schedule.update, world);
    const trace = try world.resource(Trace);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, trace.values[0..trace.len]);
}

test "empty and single set chains are no-ops and duplicate membership is ignored" {
    const app = App;
    const Schedule = enum { update };
    const GameSet = enum { a };
    const Sys = struct {
        fn run() EcsError!void {}
    };
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();

    try world.chainSets(Schedule.update, .{});
    try world.chainSets(Schedule.update, .{GameSet.a});
    try std.testing.expectEqual(@as(usize, 0), world.systems.schedule_order.count());

    try world.addSystemWith(Schedule.update, &Sys.run, .{ .sets = .{ GameSet.a, GameSet.a } });
    const schedule = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
    try std.testing.expectEqual(@as(usize, 1), schedule.sets.items.len);
    try std.testing.expectEqual(@as(usize, 1), schedule.sets.items[0].members.items.len);
    try world.systems.run(Schedule.update, world);
}

test "same-signature systems keep locals and IDs attached across clear and reorder" {
    const Trace = struct {
        values: [8]u32 = undefined,
        len: usize = 0,
        fn push(self: *@This(), value: u32) void {
            self.values[self.len] = value;
            self.len += 1;
        }
    };
    const State = struct { value: u32 = 0 };
    const app = App;
    const Schedule = enum { update };
    const GameSet = enum { first_set, second_set };
    const Systems = struct {
        fn first(trace: app.ResMut(Trace), local: e.Local(State)) EcsError!void {
            local.inner.value += 1;
            trace.inner.push(local.inner.value);
        }
        fn second(trace: app.ResMut(Trace), local: e.Local(State)) EcsError!void {
            local.inner.value += 10;
            trace.inner.push(local.inner.value);
        }
    };
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    try world.addResource(Trace{});

    try world.addSystemWith(Schedule.update, &Systems.first, .{ .sets = .{GameSet.first_set} });
    try world.addSystemWith(Schedule.update, &Systems.second, .{ .sets = .{GameSet.second_set} });
    const initial = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
    const first_id = initial.systems.items[0].id;
    const second_id = initial.systems.items[1].id;
    try world.systems.runPar(Schedule.update, world);
    try std.testing.expectEqualSlices(u32, &.{ 1, 10 }, (try world.resource(Trace)).values[0..2]);

    world.systems.clear(world.memtator.world());
    (try world.resource(Trace)).len = 0;
    try world.addSystemWith(Schedule.update, &Systems.second, .{ .sets = .{GameSet.first_set} });
    try world.addSystemWith(Schedule.update, &Systems.first, .{ .sets = .{GameSet.first_set} });
    const reloaded = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
    try std.testing.expectEqual(second_id, reloaded.systems.items[0].id);
    try std.testing.expectEqual(first_id, reloaded.systems.items[1].id);
    try world.systems.runPar(Schedule.update, world);
    try std.testing.expectEqualSlices(u32, &.{ 20, 2 }, (try world.resource(Trace)).values[0..2]);
}

test "same-signature systems keep IDs and locals across reload at new addresses" {
    const Trace = struct {
        values: [8]u32 = undefined,
        len: usize = 0,
        fn push(self: *@This(), value: u32) void {
            self.values[self.len] = value;
            self.len += 1;
        }
    };
    const State = struct { value: u32 = 0 };
    const app = App;
    const Schedule = enum { update };
    const Systems = struct {
        fn first(trace: app.ResMut(Trace), local: e.Local(State)) EcsError!void {
            local.inner.value += 1;
            trace.inner.push(local.inner.value);
        }
        fn second(trace: app.ResMut(Trace), local: e.Local(State)) EcsError!void {
            local.inner.value += 10;
            trace.inner.push(local.inner.value);
        }
        fn firstReloaded(trace: app.ResMut(Trace), local: e.Local(State)) EcsError!void {
            local.inner.value += 1;
            trace.inner.push(local.inner.value);
        }
        fn secondReloaded(trace: app.ResMut(Trace), local: e.Local(State)) EcsError!void {
            local.inner.value += 10;
            trace.inner.push(local.inner.value);
        }
    };
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    try world.addResource(Trace{});

    try world.addSystem(Schedule.update, .{ &Systems.first, &Systems.second });
    const initial = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
    const first_id = initial.systems.items[0].id;
    const second_id = initial.systems.items[1].id;
    const first_addr = @intFromPtr(&Systems.first);
    const second_addr = @intFromPtr(&Systems.second);
    try std.testing.expect(first_id != second_id);
    try std.testing.expectEqual(@as(usize, 2), world.systems.system_ids.count());
    try world.systems.run(Schedule.update, world);
    try std.testing.expectEqualSlices(u32, &.{ 1, 10 }, (try world.resource(Trace)).values[0..2]);

    world.systems.clear(world.memtator.world());
    (try world.resource(Trace)).len = 0;
    const first_reloaded_addr = @intFromPtr(&Systems.firstReloaded);
    const second_reloaded_addr = @intFromPtr(&Systems.secondReloaded);
    try std.testing.expect(first_reloaded_addr != first_addr);
    try std.testing.expect(second_reloaded_addr != second_addr);
    try world.addSystem(Schedule.update, .{ &Systems.firstReloaded, &Systems.secondReloaded });
    const reloaded = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
    try std.testing.expectEqual(first_id, reloaded.systems.items[0].id);
    try std.testing.expectEqual(second_id, reloaded.systems.items[1].id);
    try std.testing.expectEqual(@as(usize, 2), world.systems.system_ids.count());
    try std.testing.expect(world.systems.system_ids.get(first_addr) == null);
    try std.testing.expect(world.systems.system_ids.get(second_addr) == null);
    try world.systems.run(Schedule.update, world);
    try std.testing.expectEqualSlices(u32, &.{ 2, 20 }, (try world.resource(Trace)).values[0..2]);
}

test "stale address records are pruned across reloads and removed systems" {
    const State = struct { value: u32 = 0 };
    const app = App;
    const Schedule = enum { update };
    const Systems = struct {
        fn first(local: e.Local(State)) EcsError!void {
            local.inner.value += 1;
        }
        fn firstNext(local: e.Local(State)) EcsError!void {
            local.inner.value += 2;
        }
        fn firstLast(local: e.Local(State)) EcsError!void {
            local.inner.value += 3;
        }
        fn extra() EcsError!void {}
    };
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    const extra_addr = @intFromPtr(&Systems.extra);

    try world.addSystem(Schedule.update, .{ &Systems.first, &Systems.extra });
    const first_id = world.systems.schedule_order.getPtr(.from(Schedule.update)).?.systems.items[0].id;
    try std.testing.expectEqual(@as(usize, 2), world.systems.system_ids.count());

    world.systems.clear(world.memtator.world());
    const addr_a = @intFromPtr(&Systems.first);
    const addr_b = @intFromPtr(&Systems.firstNext);
    try std.testing.expect(addr_a != addr_b);
    try world.addSystem(Schedule.update, &Systems.firstNext);
    try std.testing.expectEqual(first_id, world.systems.schedule_order.getPtr(.from(Schedule.update)).?.systems.items[0].id);
    try std.testing.expectEqual(@as(usize, 2), world.systems.system_ids.count());
    try std.testing.expect(world.systems.system_ids.get(addr_a) == null);
    try std.testing.expectEqual(first_id, world.systems.system_ids.get(addr_b).?.id);

    world.systems.clear(world.memtator.world());
    try std.testing.expectEqual(@as(usize, 1), world.systems.system_ids.count());
    try std.testing.expect(world.systems.system_ids.get(extra_addr) == null);
    const addr_c = @intFromPtr(&Systems.firstLast);
    try std.testing.expect(addr_b != addr_c);
    try world.addSystem(Schedule.update, &Systems.firstLast);
    try std.testing.expectEqual(first_id, world.systems.schedule_order.getPtr(.from(Schedule.update)).?.systems.items[0].id);
    try std.testing.expectEqual(@as(usize, 1), world.systems.system_ids.count());
    try std.testing.expect(world.systems.system_ids.get(addr_b) == null);
    try std.testing.expectEqual(first_id, world.systems.system_ids.get(addr_c).?.id);
}

test "an address record never reuses an ID for a different signature" {
    const app = App;
    const Schedule = enum { update };
    const Systems = struct {
        fn first() EcsError!void {}
        fn second(_: app.Commands) EcsError!void {}
    };
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();

    const first_addr = @intFromPtr(&Systems.first);
    try world.addSystem(Schedule.update, &Systems.first);
    const first_record = world.systems.system_ids.get(first_addr).?;
    world.systems.clear(world.memtator.world());

    const second_addr = @intFromPtr(&Systems.second);
    try world.systems.system_ids.put(world.memtator.world(), second_addr, .{
        .signature_hash = first_record.signature_hash,
        .id = 0xdeadbeef,
    });
    try world.addSystem(Schedule.update, &Systems.second);
    const schedule = world.systems.schedule_order.getPtr(.from(Schedule.update)).?;
    const second_id = schedule.systems.items[0].id;
    try std.testing.expect(second_id != 0xdeadbeef);
    try std.testing.expect(second_id != first_record.id);
    const second_record = world.systems.system_ids.get(second_addr).?;
    try std.testing.expect(second_record.signature_hash != first_record.signature_hash);
    try std.testing.expectEqual(second_id, second_record.id);
}

test "set order added after registration holds across repeated runs and condition changes" {
    const Trace = struct {
        values: [8]u8 = undefined,
        len: usize = 0,
        fn push(self: *@This(), value: u8) void {
            self.values[self.len] = value;
            self.len += 1;
        }
    };
    const Toggle = struct { enabled: bool = false };
    const app = App;
    const Schedule = enum { update };
    const GameSet = enum { a, b };
    const Systems = struct {
        fn a(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(1);
        }
        fn b(trace: app.ResMut(Trace)) EcsError!void {
            trace.inner.push(2);
        }
    };
    const Conditions = struct {
        fn enabled(world: *app, _: *e.ResourceRegistry(e.DefaultFlagInt)) EcsError!bool {
            return (try world.resource(Toggle)).enabled;
        }
    };
    const world = try app.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    try world.addResource(Trace{});
    try world.addResource(Toggle{});

    try world.addSystemWith(Schedule.update, &Systems.a, .{ .sets = .{GameSet.a}, .condition = &Conditions.enabled });
    try world.addSystemWith(Schedule.update, &Systems.b, .{ .sets = .{GameSet.b} });
    try world.systems.runPar(Schedule.update, world);
    try std.testing.expectEqualSlices(u8, &.{2}, (try world.resource(Trace)).values[0..1]);

    (try world.resource(Toggle)).enabled = true;
    try world.orderSets(Schedule.update, GameSet.a, .before, GameSet.b);
    for (0..2) |_| {
        (try world.resource(Trace)).len = 0;
        try world.systems.runPar(Schedule.update, world);
        const trace = try world.resource(Trace);
        try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, trace.values[0..trace.len]);
    }
}

test "App.init accepts optional max_frame_mem" {
    const custom = try App.init(std.testing.allocator, testIo(), 4096);
    defer custom.deinit();
    try std.testing.expectEqual(@as(usize, 4096), custom.memtator.frame_sector.len);

    const default_world = try App.init(std.testing.allocator, testIo(), null);
    defer default_world.deinit();
    try std.testing.expectEqual(e.default_max_frame_mem, default_world.memtator.frame_sector.len);
}

test "a required component is added only to an entity that lacks it" {
    const Dependency = struct { n: u32 = 1 };
    const Value = struct {
        pub const Required = .{Dependency{}};
    };
    const world = try App.init(std.testing.allocator, testIo(), null);
    defer world.deinit();
    const commands = world.getCommands();
    const inserted = try commands.spawn(.{Dependency{ .n = 42 }});
    const bundled = try commands.spawn(.{Dependency{ .n = 42 }});
    const bare = commands.spawnEmpty();
    try commands.insert(inserted, Value{});
    try commands.insert(bundled, .{Value{}});
    try commands.insert(bare, Value{});
    world.flushCommands();
    try std.testing.expectEqual(@as(u32, 42), world.components.getSingle(inserted, Dependency).?.n);
    try std.testing.expectEqual(@as(u32, 42), world.components.getSingle(bundled, Dependency).?.n);
    try std.testing.expectEqual(@as(u32, 1), world.components.getSingle(bare, Dependency).?.n);
}
