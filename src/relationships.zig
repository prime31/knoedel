const std = @import("std");
const Entity = @import("ecs.zig").Entity;

pub const Cardinality = enum { one, many };

const none = std.math.maxInt(usize);
const Pair = struct { source: Entity, target: Entity };
const Node = struct {
    pair: Pair,
    source_prev: usize = none,
    source_next: usize = none,
    target_prev: usize = none,
    target_next: usize = none,
};

/// A separate indexed edge store. Iterators are invalidated by any mutation of this store.
pub fn Store(comptime Relation: type) type {
    const cardinality: Cardinality = if (@hasDecl(Relation, "cardinality")) Relation.cardinality else .many;
    return struct {
        const Self = @This();
        nodes: std.ArrayList(Node) = .empty,
        free: std.ArrayList(usize) = .empty,
        pairs: std.AutoHashMapUnmanaged(Pair, usize) = .empty,
        source_heads: std.AutoHashMapUnmanaged(Entity, usize) = .empty,
        target_heads: std.AutoHashMapUnmanaged(Entity, usize) = .empty,
        pair_removals: usize = 0,
        source_removals: usize = 0,
        target_removals: usize = 0,

        pub const Iterator = struct {
            store: *const Self,
            next_index: usize,
            reverse: bool,

            pub fn next(self: *Iterator) ?Entity {
                if (self.next_index == none) return null;
                const node = self.store.nodes.items[self.next_index];
                self.next_index = if (self.reverse) node.target_next else node.source_next;
                return if (self.reverse) node.pair.source else node.pair.target;
            }
        };

        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            self.nodes.deinit(allocator);
            self.free.deinit(allocator);
            self.pairs.deinit(allocator);
            self.source_heads.deinit(allocator);
            self.target_heads.deinit(allocator);
        }

        pub fn targets(self: *const Self, source: Entity) Iterator {
            return .{ .store = self, .next_index = self.source_heads.get(source) orelse none, .reverse = false };
        }

        pub fn sources(self: *const Self, target_entity: Entity) Iterator {
            return .{ .store = self, .next_index = self.target_heads.get(target_entity) orelse none, .reverse = true };
        }

        pub fn target(self: *const Self, source: Entity) ?Entity {
            if (cardinality != .one) @compileError("target requires a one-to-many relationship");
            const index = self.source_heads.get(source) orelse return null;
            return self.nodes.items[index].pair.target;
        }

        pub fn contains(self: *const Self, source: Entity, target_entity: Entity) bool {
            return self.pairs.contains(.{ .source = source, .target = target_entity });
        }

        pub fn add(self: *Self, allocator: std.mem.Allocator, source: Entity, target_entity: Entity) !void {
            const pair = Pair{ .source = source, .target = target_entity };
            if (self.pairs.contains(pair)) return;

            if (cardinality == .one) {
                if (self.source_heads.get(source)) |index| {
                    try self.pairs.ensureUnusedCapacity(allocator, 1);
                    try self.target_heads.ensureUnusedCapacity(allocator, 1);
                    const old = self.nodes.items[index];
                    self.unlinkTarget(old);
                    _ = self.pairs.remove(old.pair);
                    compact(Pair, &self.pairs, &self.pair_removals);
                    const next = self.target_heads.get(target_entity) orelse none;
                    self.nodes.items[index].pair = pair;
                    self.nodes.items[index].target_prev = none;
                    self.nodes.items[index].target_next = next;
                    if (next != none) self.nodes.items[next].target_prev = index;
                    self.target_heads.putAssumeCapacity(target_entity, index);
                    self.pairs.putAssumeCapacity(pair, index);
                    return;
                }
            }
            try self.nodes.ensureUnusedCapacity(allocator, 1);
            try self.free.ensureTotalCapacity(allocator, self.nodes.items.len + 1);
            try self.pairs.ensureUnusedCapacity(allocator, 1);
            try self.source_heads.ensureUnusedCapacity(allocator, 1);
            try self.target_heads.ensureUnusedCapacity(allocator, 1);

            const index = self.free.pop() orelse blk: {
                const i = self.nodes.items.len;
                self.nodes.appendAssumeCapacity(undefined);
                break :blk i;
            };
            const source_next = self.source_heads.get(source) orelse none;
            const target_next = self.target_heads.get(target_entity) orelse none;
            self.nodes.items[index] = .{ .pair = pair, .source_next = source_next, .target_next = target_next };
            if (source_next != none) self.nodes.items[source_next].source_prev = index;
            if (target_next != none) self.nodes.items[target_next].target_prev = index;
            self.source_heads.putAssumeCapacity(source, index);
            self.target_heads.putAssumeCapacity(target_entity, index);
            self.pairs.putAssumeCapacity(pair, index);
        }

        pub fn remove(self: *Self, source: Entity, target_entity: Entity) bool {
            const index = self.pairs.get(.{ .source = source, .target = target_entity }) orelse return false;
            self.removeIndex(index);
            return true;
        }

        pub fn removeEntity(self: *Self, entity: Entity) void {
            while (self.source_heads.get(entity)) |index| self.removeIndex(index);
            while (self.target_heads.get(entity)) |index| self.removeIndex(index);
        }

        fn removeIndex(self: *Self, index: usize) void {
            const node = self.nodes.items[index];
            if (node.source_prev != none) {
                self.nodes.items[node.source_prev].source_next = node.source_next;
            } else if (node.source_next != none) {
                self.source_heads.getPtr(node.pair.source).?.* = node.source_next;
            } else {
                _ = self.source_heads.remove(node.pair.source);
                compact(Entity, &self.source_heads, &self.source_removals);
            }
            if (node.source_next != none) self.nodes.items[node.source_next].source_prev = node.source_prev;
            self.unlinkTarget(node);
            _ = self.pairs.remove(node.pair);
            compact(Pair, &self.pairs, &self.pair_removals);
            self.free.appendAssumeCapacity(index);
        }

        fn unlinkTarget(self: *Self, node: Node) void {
            if (node.target_prev != none) {
                self.nodes.items[node.target_prev].target_next = node.target_next;
            } else if (node.target_next != none) {
                self.target_heads.getPtr(node.pair.target).?.* = node.target_next;
            } else {
                _ = self.target_heads.remove(node.pair.target);
                compact(Entity, &self.target_heads, &self.target_removals);
            }
            if (node.target_next != none) self.nodes.items[node.target_next].target_prev = node.target_prev;
        }

        fn compact(comptime Key: type, map: *std.AutoHashMapUnmanaged(Key, usize), removals: *usize) void {
            removals.* += 1;
            if (removals.* < @max(64, map.capacity() / 4)) return;
            map.rehash(std.hash_map.AutoContext(Key){});
            removals.* = 0;
        }
    };
}

pub const Registry = struct {
    const Entry = struct {
        ptr: *anyopaque,
        remove_entity: *const fn (*anyopaque, Entity) void,
        deinit: *const fn (*anyopaque, std.mem.Allocator) void,
    };
    entries: std.StringHashMapUnmanaged(Entry) = .empty,

    pub fn get(self: *const Registry, comptime Relation: type) ?*Store(Relation) {
        const entry = self.entries.get(@typeName(Relation)) orelse return null;
        return @ptrCast(@alignCast(entry.ptr));
    }

    pub fn getOrCreate(self: *Registry, allocator: std.mem.Allocator, comptime Relation: type) !*Store(Relation) {
        if (self.get(Relation)) |store| return store;
        const S = Store(Relation);
        const store = try allocator.create(S);
        errdefer allocator.destroy(store);
        store.* = .{};
        try self.entries.put(allocator, @typeName(Relation), .{
            .ptr = store,
            .remove_entity = (struct {
                fn run(ptr: *anyopaque, entity: Entity) void {
                    const typed: *S = @ptrCast(@alignCast(ptr));
                    typed.removeEntity(entity);
                }
            }).run,
            .deinit = (struct {
                fn run(ptr: *anyopaque, gpa: std.mem.Allocator) void {
                    const typed: *S = @ptrCast(@alignCast(ptr));
                    typed.deinit(gpa);
                    gpa.destroy(typed);
                }
            }).run,
        });
        return store;
    }

    pub fn removeEntity(self: *Registry, entity: Entity) void {
        var iter = self.entries.valueIterator();
        while (iter.next()) |entry| entry.remove_entity(entry.ptr, entity);
    }

    pub fn deinit(self: *Registry, allocator: std.mem.Allocator) void {
        var iter = self.entries.valueIterator();
        while (iter.next()) |entry| entry.deinit(entry.ptr, allocator);
        self.entries.deinit(allocator);
    }
};
