const std = @import("std");
const Entity = @import("ecs.zig").Entity;

/// Caller-assigned persistent identity; generation and scene-file policy belong to the application.
pub const StableId = enum(u128) { _ };

pub const StableEntities = struct {
    by_id: std.AutoHashMapUnmanaged(StableId, Entity) = .empty,
    by_entity: std.AutoHashMapUnmanaged(Entity, StableId) = .empty,

    pub fn bind(self: *StableEntities, allocator: std.mem.Allocator, entity: Entity, id: StableId) !void {
        if (self.by_id.get(id)) |other| {
            if (other != entity) return error.DuplicateStableId;
        }
        if (self.by_entity.get(entity)) |other| {
            if (other != id) return error.EntityAlreadyHasStableId;
            return;
        }
        try self.by_id.ensureUnusedCapacity(allocator, 1);
        try self.by_entity.ensureUnusedCapacity(allocator, 1);
        self.by_id.putAssumeCapacity(id, entity);
        self.by_entity.putAssumeCapacity(entity, id);
    }

    pub fn unbind(self: *StableEntities, entity: Entity) void {
        const entry = self.by_entity.fetchRemove(entity) orelse return;
        _ = self.by_id.remove(entry.value);
    }

    pub fn deinit(self: *StableEntities, allocator: std.mem.Allocator) void {
        self.by_id.deinit(allocator);
        self.by_entity.deinit(allocator);
    }
};

/// A caller-owned table for remapping full generational handles during load or clone.
pub const EntityRemap = struct {
    entries: std.AutoHashMapUnmanaged(Entity, Entity) = .empty,

    pub fn put(self: *EntityRemap, allocator: std.mem.Allocator, source: Entity, destination: Entity) !void {
        if (self.entries.get(source)) |existing| {
            if (existing != destination) return error.DuplicateEntityMapping;
            return;
        }
        try self.entries.put(allocator, source, destination);
    }

    pub fn get(self: *const EntityRemap, source: Entity) ?Entity {
        return self.entries.get(source);
    }

    pub fn require(self: *const EntityRemap, source: Entity) !Entity {
        return self.get(source) orelse error.EntityMappingNotFound;
    }

    pub fn deinit(self: *EntityRemap, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
    }
};
