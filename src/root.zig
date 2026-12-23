pub const ecs = @import("ecs.zig");
pub const ev = @import("events.zig");
pub const st = @import("state.zig");
pub const relationships = @import("relationships.zig");
pub const entity_refs = @import("entity_refs.zig");
pub const jobs = @import("jobs.zig");

pub const MB: usize = ecs.MB;
pub const GB: usize = ecs.GB;
pub const FlagInt = ecs.DefaultFlagInt;
pub const default_max_frame_mem: usize = ecs.default_max_frame_mem;

pub const App = ecs.App;
pub const Entity = ecs.Entity;
pub const StableId = entity_refs.StableId;
pub const EntityRemap = entity_refs.EntityRemap;
pub const RelationshipCardinality = relationships.Cardinality;
pub const Has = ecs.Has;
pub const Meta = ecs.ArchType(ecs.FlagInt).Meta;
pub const Res = App.Res;
pub const ResMut = App.ResMut;
pub const Local = ecs.Local;
pub const Query = App.Query;
pub const Filter = ecs.Filter;
pub const QueryF = App.QueryF;
pub const Alloc = App.Alloc;
pub const And = App.And;
pub const Or = App.Or;
pub const Chain = ecs.Chain;
pub const SetRelation = ecs.SetRelation;
pub const Commands = App.Commands;
pub const CommandFn = App.CommandFn;
pub const CompFlag = ecs.HeapFlagSet(ecs.FlagInt).Flag;
pub const CompInfo = ecs.HeapFlagSet(ecs.FlagInt).Info;
pub const hashType = ecs.hashType;
pub const ResourceRegistry = ecs.ResourceRegistry(ecs.FlagInt);
pub const ConditionFn = App.SystemRegistry.ConditionFn;
pub const SystemFn = App.SystemRegistry.SystemFn;
pub const Error = ecs.EcsError;
pub const Access = ecs.Access(ecs.FlagInt);
pub const World = ecs.WorldAccess;

// Event Extension
pub const EventPlugin = ev.EventStorePlugin;
pub const EventStore = ev.EventStore;
pub const EventReader = ev.EventReader;
pub const EventWriter = ev.EventWriter;

// State Extension
pub const State = st.State;
pub const StateScoped = st.StateScoped;
pub const StatePlugin = st.StatePlugin;
pub const Transition = st.Transition;
pub const InState = st.InState;
pub const OnEnter = st.OnEnter;
pub const OnExit = st.OnExit;
pub const OnTransition = st.OnTransition;

// Jobs Extension
pub const Jobs = jobs.Jobs;
pub const JobsPlugin = jobs.JobsPlugin;
