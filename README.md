![knoedel](knoedel.svg)

# Knödel-ECS

An entity component system (ECS) written in Zig.
Heavily inspired by the rust ECS `Bevy`.

(Very similar API)

**zig version: 0.17.0**

## Features

- Bevy's awesome plugin and systems API in Zig
- Lock free auto concurrency
- Queries, resources and system locals
- Component hooks and Bevy's 'Required Component' equivalent
- Event and State extension
- Archtype based storage
- Manual control
- Can run inside a dylib (re-add plugins after reload). Enables hot reloading!

## The S in ECS. How does it work?

Every System is a function, composed of arguments that implement a `fromWorld` function and mark what they need as mutable and immutable via an `addAccess` function.
The scheduler will then sort all your systems by access and run in parallel what does not collide (per schedule).

## System sets

System registration adds executable systems to a schedule. Set membership assigns those systems to named groups, and
set ordering adds dependencies between the groups. Sets are scheduling metadata only: members of one set can still run
in parallel when their component and resource access is compatible.

Set labels are compile-time enum values. Different enum types are distinct sets, and a system can join several sets.
Ordering is configured per schedule. A chain orders adjacent sets and does not order systems inside a set.

```zig
const GameSet = enum { input, movement };

try app.addSystemWith(Schedule.update, .{ &read_input, &read_gamepad }, .{
    .sets = .{GameSet.input},
});
try app.addSystemWith(Schedule.update, &move_player, .{
    .sets = .{GameSet.movement},
});
try app.orderSets(Schedule.update, GameSet.input, .before, GameSet.movement);
```

`addSystemWith` also accepts `.condition = &my_condition`. `chainSets` orders a tuple of sets, and `orderSets` accepts
`.before` or `.after`. A conflicting cycle returns `error.SystemDependencyCycle` when the system or order is registered;
the error log names the blocked sets and systems. `clear` drops all set membership and order with the systems, so
register both again after a reload. `clear` also keeps only live address records and each new address replaces the
old record for its system ID, so long hot-reload sessions stay bounded.

## How to run

```zig
pub const kn = @import("knoedel");

const Schedule = enum{
    init,
    pre_update,
    update,
    post_update,
    pre_render,
    render,
    cleanup,
};

pub fn main(init: std.process.Init) !void{

    // Pass `null` for the default 64 MB frame arena, or a custom byte size.
    var app = try kn.App.init(init.gpa, init.io, null);
    defer app.deinit();

    // add your plugins
    try app.addPlugin(@import("game_start.zig"));
    // ...

    // run the init schedule once
    try app.run(Schedule.init);
        app.flushCommands();

    while (true) {
        app.runPar(Schedule.pre_update);
        app.flushCommands();

        app.runPar(Schedule.update);
        app.flushCommands();

        app.runPar(Schedule.post_update);
        app.flushCommands();

        app.runPar(Schedule.pre_render);
        app.flushCommands();

        app.run(Schedule.render);
        app.flushCommands();

        app.runPar(Schedule.cleanup);
        app.flushCommands();

        app.update(); // reset frame arena, progress world ticks.
    }
}
```

## Relationships and entity references

Relationships are typed, unordered edge stores separate from component archetypes. A relation defaults to many targets
per source; declare `pub const cardinality = kn.RelationshipCardinality.one` for an exclusive target. Adding an
exclusive edge replaces the old target. Both endpoints must be live, including their generations. Removing an entity
detaches its incoming and outgoing edges; cascading deletion, rejection, and ordered siblings are not implemented.

```zig
const Targeting = struct {};
const Owner = struct { pub const cardinality = kn.RelationshipCardinality.one; };

try app.addRelation(Owner, child, parent);           // immediate, at a sync point
try app.getCommands().addRelation(Targeting, a, b); // deferred until command flush
if (app.relationStore(Owner)) |owners| {
    const parent_or_null = owners.target(child);
    var children = owners.sources(parent);
    while (children.next()) |entity| {
        _ = entity;
    }
    _ = parent_or_null;
}
```

Duplicate edges are no-ops; removals are idempotent. Edge lookup and unordered edits use hash indexes, and traversal
is proportional to the number of matching edges. Edits are amortized constant time; occasional index compaction is
linear. Mutating a relation invalidates its iterators. Deferred failures are logged by the existing command flush;
immediate operations return errors. Immediate relation and registry operations must run between schedules, not
concurrently with readers or structural changes.

`kn.StableId` is a caller-assigned 128-bit identifier. `bindStableId`, `resolveStableId`, `stableId`, and
`unbindStableId` maintain unique live bindings; despawn removes a binding. `kn.EntityRemap` maps full generational
handles during load or clone. The application owns ID generation, persistence, remapping component fields, and
cross-scene policy; these APIs do not change a scene format or automatically serialize references.

## Change tracking and editor components

`Added(T)` and `Changed(T)` track each system's last successful run. A mutable pointer does not mark a change by
itself: call `iterator.changed(T)`, or use `components.getSingleAndUpdate(world.world_tick, entity, T)` when writing
outside an iterator. Directly constructed queries default to the current and previous tick; use `setLastRunTick` to
provide an independent cursor. Tick comparison handles wrapping as long as a consumer runs at least once per
`0x7fffffff` tick advances. Component replacement marks changed without resetting its original added tick.
`world_tick` advances at command flushes and between serial systems or parallel batches; it is not a frame counter.

For editor discovery, register a type with `app.registerEditorComponent(T, "Name", default_value)` and enumerate
`app.editorComponents()`. Each entry supplies queued add/remove operations and type-erased read/write access. `write`
marks the component changed. Defaults must be safe to copy for each new component, and structural edits invalidate
component pointers. The registry does not provide widgets or serialization; applications still own those policies.

## Plugin example

All mentioned components are application-defined.
Bundles are flat; nested bundles are rejected. Despawning removes only the named entity.

```zig
// game_start.zig file
const m = @import("main.zig");
const kn = m.kn;
const Schedule = m.Schedule;
const Gamestate = m.Gamestate;
// ...


pub fn plugin(world: *kn.App) !void {
    // conditional systems. Conditions just functions, you can write your own!
    // there is kn.And(a,b) and kn.Or(a,b) for more complex conditionals.
    try world.addSystemEx(Schedule.update, &spawn_player, kn.OnEnter(Gamestate.prepare));
    // chaining systems will respect order, even on concurrent schedules
    try world.addSystem(Schedule.update, kn.Chain(.{&prepare, &aim, &move}));
}

// declare a resource and add it to the world
const MyRes = struct {
    value: usize = 0,
};

try app.addResource(MyRes{});

// A system can have unlimited args. All must implement `fromWorld(world: *kn.App)`.
// to harden any arg for lock free concurrency, look at the `addAccess` func on `ResMut` for example.
fn spawn_player(
    // access the frame or world arena
    alloc: kn.Alloc, // access to frame/world arena and Io
    // any mutation of the world goes through commands.
    cmd: kn.Commands,
    // Mutable Resource, just like in Bevy, `Res(type)` for read access only.
    game_state: kn.ResMut(kn.State(Gamestate)),
    // Queries can have multiple filters. `With`, `Without`, `Added` and `Changed` provided by core
    // Use `*T` for mutable access, `*const T` for read-only access
    query: kn.QueryF(struct {
        entity: kn.Entity,
        enemy: *Enemy,
        some: *const SomeComp,
    }, .Added(Idle)),
    // you can also query without filters
    short_query: kn.Query(struct { t: *Transform, v: *const Visibility }),
    // system local resources.
    counter: kn.Local(MyRes),
    // event writer and reader, just like in Bevy
) !void{
    // spawn player
    const player_entity = try cmd.spawn({
        Transform{},
        PlayerControlled{},
        Sprite.load("player.png"),
    });

    // mutate some system local state.
    counter.inner.value += 1;

    // add player as target for all enemies
    var it = query.iter();
    while(it.next()) |entry| {
        entry.enemy.target = player_entity;
        std.debug.print("updated entity {d}\n", .{entry.entity.id()});
    }

    var sit = short_query.iter();
    while(sit.next()) |en|{
        std.debug.print("transform: {any}\n", .{en.t.*});
    }

    // enter next state
    try game_state.inner.set(Gamestate.ingame);

    // allocate in the current frame arena, don't bother with deallocation.
    // great for extracting and prepping render data for the current frame.
    _ = try alloc.frame.alloc(u8, 1000);
}
```

## System Conditions and Queries

Any function with this signature can be a system filter:
`*const fn (*World, *LocalRegistry) !bool`
Any struct that implements these functions can be system parameter:
`pub fn fromWorld(world: *World) !Self` or `pub fn fromWorld(world: *World, locals: *ResourceRegistry) !Self`
To mark mutable access in a parallel world and let the system scheduler resolve it for your, implement this:
`pub fn addAccess(access: *Access) void`
Take a look at `ResMut` or any other baseline arg for further information.

```zig
// example: System on a timer using locals
pub fn OnTimer(comptime delta: f32) kn.App.SystemRegistry.ConditionFn {
    return (struct {
        fn on_timer(world: *kn.App, locals: *kn.ResourceRegistry) !bool {
            // `SystemTimer` is a simple state struct with `tick` func
            var timer = locals.get(SystemTimer) orelse blk: {
                try locals.register(world.memtator.world(), SystemTimer{
                    .duration = delta,
                });

                break :blk locals.get(SystemTimer).?;
            };
            const time = try world.resource(Time);
            if (timer.tick(time.delta)) return true;
            return false;
        }
    }).on_timer;
}

pub fn plugin(world: *kn.App) !void {
    // `And`, `Or` are also just functions taking 2 other functions following the signature
    try app.addSystemEx(Schedule.update, &my_system, kn.And(kn.InState(Gamestate.menu), OnTimer(1/60)));
    // use tuples to register multiple systems at once
    try app.addSystem(Schedule.update, .{&asys, &bsys, &csys});
    // chains respect order, tuples in chains run in parallel
    try app.addSystem(Schedule.update, kn.Chain{&asys, .{&b1sys, &b2sys}, &csys});
}

// Here are all filters available in one query.
// !IMPORTANT! `Changed` only works when you mark components as changed. In Zig we can't simply have deref traits implement side effects.
// This can be done on the current iteration via `it.changed(T)`.
fn my_system(
    query: kn.QueryF(struct {
        entity: kn.Entity,
        transform: *Transform,
        sprite: *const Sprite,
    }, .And3(.Changed(Transform), .Without(Hidden), .Added(GlobalTransform))),
    time: kn.Res(Time),
    some_mut_res: kn.ResMut(Something),
)!void{
    // access a resource inner
    std.debug.print("dt: {d}\n", .{time.inner.delta});
    // mutate a resource
    some_mut_res.inner.something = 42;

    // use `*T` for mutable access, `*const T` for read-only
    // `With(Sprite)` is implicit since `sprite` is in the query struct
    var it = query.iter();

    while(it.next()) |entry|{
        // you need to manually mark a component as changed in the current iteration
        it.changed(Transform);
    }
    ...
}
```

# Extensions

Following the provided plugin API you can build any Extension. Just like in Bevy, most features can be build with the plugin system.
The `State` Extension acts as an example and is separated from the core in under ~100 lines. Events are registered
with `app.addEvent`, as the app ages them.

## State Extension

State management with system conditions

```zig
const Gamestate = enum {
    loading,
    menu,
    game,
};

pub fn plugin(world: *kn.App) !void {
    // add your state with the default and schedules where cleanup happens
    try app.addPlugin(kn.StatePlugin(Gamestate.loading, Schedule.cleanup));
    // States over multiple system conditions `OnEnter` `OnExit` and `InState`.
    try app.addSystemEx(Schedule.update, &my_system, OnEnter(Gamestate.menu));
}

pub fn my_system(
    cmd: kn.Commands,
) !void{

    _ = try cmd.spawn(.{
        // auto cleanup entities on state exit
        kn.StateScoped(Gamestate){.state = menu},
        ..
    });

}
```

## Event Extension

Event Reader and Writer, just like in bevy! A system sends an event, and every system that runs after it gets it once:
in the same schedule, in another one, or frames later when it did not run in between.

```zig
pub const MyEvent = struct{
    target: kn.Entity,
    somevalue: f32,
};

pub fn plugin(app: *kn.App) !void {
    // registers the event type, does nothing when it is registered already
    try app.addEvent(MyEvent);
}

// send a event
pub fn send_event_system(
    writer: kn.EventWriter(MyEvent),
) !void{
    try writer.send(MyEvent{
        .target = .placeholder,
        .somevalue = 420,
    });
}

// You can consume the same event on multiple systems.
pub fn read_event_system(
    reader: kn.EventReader(MyEvent),
) !void{
    while (reader.next()) |event|{
        ...
    }
}

// once a frame, after the schedules ran
app.ageEvents();
```

- All events of a type are in one `EventStore`, in the order they were sent. Each system that reads has a cursor of
  its own in its locals, so a reader gets every event exactly once, whenever it runs. `reader.clear()` skips what it
  has not read. Two readers of one type in the same system share the cursor.
- `app.ageEvents()` drops the events that were already there at the call before. An event is so kept through at least
  one whole span between two calls, and a system that runs once in each span misses none. Call it once a frame, or
  less often when some schedules do not run in every frame. A system that runs for the first time, or that did not
  run for longer than events are kept, goes on with the oldest that is still there.
- A writer has write access to the store and a reader read access, so `runPar` runs readers side by side and a writer
  apart from them.
- Outside of systems `app.events(MyEvent)` gives the store: `send(gpa, event)` with the world allocator, `list.items`
  to look at what is kept, and `clear()` to drop all of it.


## Jobs system

`kn.Jobs` runs work that outlives one frame on the application's shared `std.Io` pool, with bounded concurrency (`kn.Jobs.Config.limit`), cooperative cancellation (`kn.Jobs.Cancel`), non-blocking per-handle polling (`poll`), and budgeted FIFO completion draining (`drain`).

```zig
const LoadChunk = struct {
    pub fn run(self: *LoadChunk, cancel: *const kn.Jobs.Cancel) void {
        if (cancel.isSet()) return;
        _ = self;
    }
};

// Install once with your schedule enum. `.pump_options` and `.shutdown_options` are optional system options, such as
// `.sets`, for placing those two systems in schedule stages.
try app.addPlugin(kn.JobsPlugin(.{
    .init = Schedule.init,
    .pump = Schedule.update,
    .shutdown = Schedule.cleanup,
}));

// Submit from a system and drain finished jobs on the frame thread:
pub fn poll_loads(jobs: kn.ResMut(kn.Jobs)) !void {
    _ = jobs.inner.drain(1_500_000, {}, struct {
        fn onDone(_: void, slot: *kn.Jobs.Slot) void {
            if (slot.canceled()) return;
            _ = slot.payload(LoadChunk);
        }
    }.onDone);
}
```

For within-frame fork/join fan-out, use `alloc: kn.Alloc` (`alloc.io`) with `std.Io.Group`.

## Component Hooks

Attach logic to component events. Perfect for hooking up external libs for example: Box2D physics.
Hooks run in the command flushing process, meaning they run in sync. Keep it simple, don't
add heavy logic.

```zig
pub fn plugin(world: *kn.App) !void {
    try world.addOnAddHook(Body, &body_add_hook);
    try world.addOnRemoveHook(Body, &body_remove_hook);
    try world.addOnDespawnHook(Body, &body_remove_hook);
}

// all hooks share the same function signature.
fn body_remove_hook(comp: *Body, _: kn.Entity, _: *kn.App) !void {
    if (comp.body_id) |id| box2d.b2DestroyBody(id);
}

// you can mutate added components
fn body_add_hook(comp: *Body, _: kn.Entity, world: *kn.App) !void {
    const phys = try world.getResource(Physics);
    comp.body_id = b2CreateBody(phys.world_id, &comp.body_def)
}

```

## Required Components

`Required` is a tuple with components (and defaults) that will be attached to the entity, if not present.

```zig
pub const Sprite = struct{
    pub const Required = .{Transform{}, Visbility{}};

    //...
};
```

## Build step

Use your preferred way (clone/copy/fetch)

```
zig fetch --save git+https://github.com/Lommix/knoedel
```

```zig
const knoedel_dep = b.dependency("knoedel", .{});
//..
your_game.root_module.addImport("knoedel", knoedel_dep.module("knoedel"));
```
