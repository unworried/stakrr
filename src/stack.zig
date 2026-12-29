const BranchRef = @import("git.zig").BranchRef;
const RefName = @import("git.zig").RefName;
const std = @import("std");
const git_mod = @import("git.zig");
const Git = git_mod.Git;
const coordination = @import("coordination.zig");
const layout = @import("layout.zig");
const registry = @import("registry.zig");
const journal = @import("ref_transaction.zig");

/// Domain errors raised by stack operations. Every member needs a
/// user-facing message in main.zig; a test there enforces it.
pub const Error = git_mod.Error || coordination.Error || registry.Error || error{
    AlreadyInitialized,
    NotInitialized,
    BaseEqualsWork,
    InitStackMismatch,
    ReservedBranchNamespace,
    BaseNotFound,
    BaseNotAncestor,
    MergeCommitsUnsupported,
    InvalidManifest,
    UnsupportedManifestVersion,
    InvalidStack,
    InvalidLayerBoundary,
    InvalidLayerPrefix,
    NotOnWorkBranch,
    InvalidLayerName,
    LayerExists,
    LayerCheckedOut,
    LayerIsOtherBase,
    BranchExists,
    BranchInOtherStack,
    StackNameConflict,
    EmptyCut,
    InvalidCutBoundary,
    CutOutsideWork,
    NotOnStackBranch,
    UnknownCut,
    StaleLayers,
};

const model = @import("stack_state.zig");
const store = @import("state_store.zig");
const operations = @import("operation.zig");
const mutation_mod = @import("mutation.zig");
pub const StackState = model.StackState;
pub const Config = struct { base_ref: BranchRef, work_ref: BranchRef, anchor_oid: []const u8 };
pub const Layer = struct {
    ref_name: []const u8,
    oid: []const u8,
    branch_oid: []const u8,
    commits: usize,
    pub fn stale(self: Layer) bool {
        return !std.mem.eql(u8, self.oid, self.branch_oid);
    }
};
/// Strict mutation view. Values belong to this arena until deinit.
pub const Snapshot = struct {
    state: StackState,
    manifest_oid: []const u8,
    config: Config,
    layers: []const Layer,
    work_oid: []const u8,
    unstacked_commits: usize,
    base_moved: bool,
    _arena: std.heap.ArenaAllocator,
    pub fn deinit(self: *Snapshot) void {
        self._arena.deinit();
        self.* = undefined;
    }
};

pub const Issue = struct {
    kind: Kind,
    ref_name: []const u8,
    pub const Kind = enum {
        missing_branch,
        symbolic_ref,
        invalid_ancestry,
        merge_history,
        invalid_boundary,
        pending_publication,
        invalid_manifest,
        unsupported_manifest,
    };
};
/// Read-only evidence. Null means unavailable, never an inferred zero/false.
pub const StackObservation = struct {
    /// the stack's name: its work branch's short name
    stack: []const u8 = "",
    manifest_oid: ?[]const u8 = null,
    state: ?StackState = null,
    base_oid: ?[]const u8 = null,
    work_oid: ?[]const u8 = null,
    base_moved: ?bool = null,
    unstacked_commits: ?usize = null,
    layers: []const ObservedLayer = &.{},
    issues: []const Issue = &.{},
    _arena: std.heap.ArenaAllocator,
    pub const ObservedLayer = struct {
        branch: []const u8,
        recorded_boundary_oid: []const u8,
        branch_oid: ?[]const u8 = null,
        commits: ?usize = null,
        stale: ?bool = null,
    };
    pub fn deinit(self: *StackObservation) void {
        self._arena.deinit();
        self.* = undefined;
    }
};

/// Observe the stack selected for this invocation (see registry.resolve).
pub fn observe(parent: *const Git) !StackObservation {
    try parent.ensureWorkTree();
    var refs = try registry.resolve(parent);
    defer refs.deinit(parent.allocator);
    return observeStack(parent, &refs);
}

pub fn observeStack(parent: *const Git, refs: *const layout.StackRefs) !StackObservation {
    try parent.ensureWorkTree();
    var arena: std.heap.ArenaAllocator = .init(parent.allocator);
    errdefer arena.deinit();
    const git = parent.withAllocator(arena.allocator());
    const a = git.allocator;
    var result: StackObservation = .{ .stack = try a.dupe(u8, refs.name), ._arena = undefined };
    var issues: std.ArrayList(Issue) = .empty;
    for ([_][]const u8{ layout.transaction_ref, refs.transaction }) |intent| {
        journal.requirePublished(&git, intent) catch |err| switch (err) {
            error.RefTransactionPending => try issues.append(a, .{ .kind = .pending_publication, .ref_name = try a.dupe(u8, intent) }),
            else => return err,
        };
    }
    const loaded = loadObserved(&git, refs, &result) catch |err| switch (err) {
        error.NotInitialized => {
            if (issues.items.len == 0) return err;
            result.issues = issues.items;
            result._arena = arena;
            return result;
        },
        error.InvalidManifest, error.UnsupportedManifestVersion, error.SymbolicRef => {
            try issues.append(a, .{ .kind = switch (err) {
                error.UnsupportedManifestVersion => .unsupported_manifest,
                error.SymbolicRef => .symbolic_ref,
                else => .invalid_manifest,
            }, .ref_name = try a.dupe(u8, refs.manifest) });
            result.issues = issues.items;
            result._arena = arena;
            return result;
        },
        else => return err,
    };
    // Transfer decoded state into the observation arena.
    const state = loaded.state.value;
    // Nested arena allocations are owned by the outer arena as well.
    result.state = state;
    result.manifest_oid = loaded.oid;
    // base, work, then each layer, read together
    const names = try a.alloc(RefName, state.layers.len + 2);
    names[0] = state.base_branch.name;
    names[1] = state.work_branch.name;
    for (state.layers, names[2..]) |layer, *name| name.* = layer.branch.name;
    const tips = try observedBranches(&git, names, &issues);
    result.base_oid = tips[0];
    result.work_oid = tips[1];
    if (result.base_oid) |oid| result.base_moved = !std.mem.eql(u8, oid, state.anchor_oid.hex());
    const layers = try a.alloc(StackObservation.ObservedLayer, state.layers.len);
    for (state.layers, layers, tips[2..]) |*layer, *out, tip| {
        out.* = .{ .branch = layer.branch.name.bytes, .recorded_boundary_oid = layer.recorded_boundary_oid.hex(), .branch_oid = tip };
        if (out.branch_oid) |oid| out.stale = !std.mem.eql(u8, oid, out.recorded_boundary_oid);
    }
    result.layers = layers;
    if (result.work_oid) |work| {
        const ancestor = git.isAncestor(state.anchor_oid.hex(), work) catch |err| switch (err) {
            error.GitFailed => false,
            else => return err,
        };
        if (!ancestor) {
            try issues.append(a, .{ .kind = .invalid_ancestry, .ref_name = state.work_branch.name.bytes });
        } else {
            const history = try git.history(state.anchor_oid.hex(), work);
            if (!history.linear) {
                try issues.append(a, .{ .kind = .merge_history, .ref_name = state.work_branch.name.bytes });
            } else {
                var depths: std.StringHashMapUnmanaged(usize) = .empty;
                for (history.commits, 1..) |oid, depth| try depths.put(a, oid, depth);
                var previous: usize = 0;
                var valid = true;
                for (layers) |*layer| {
                    const depth = depths.get(layer.recorded_boundary_oid);
                    if (depth == null or depth.? <= previous) {
                        try issues.append(a, .{ .kind = .invalid_boundary, .ref_name = layer.branch });
                        valid = false;
                    } else {
                        if (valid) layer.commits = depth.? - previous;
                        previous = depth.?;
                    }
                }
                if (valid) result.unstacked_commits = history.commits.len - previous;
            }
        }
    }
    result.issues = issues.items;
    result._arena = arena;
    return result;
}
fn loadObserved(git: *const Git, refs: *const layout.StackRefs, result: *StackObservation) !store.Loaded {
    const oid = try store.identity(git, refs);
    result.manifest_oid = oid;
    const state = try store.loadAt(git, oid);
    try store.requireOwner(refs, state.value);
    return .{ .oid = oid, .state = state };
}
/// Each branch's commit, or null with an issue when it is missing, symbolic
/// or not a commit. Values belong to the observation arena.
fn observedBranches(git: *const Git, names: []const RefName, issues: *std.ArrayList(Issue)) ![]?[]const u8 {
    const a = git.allocator;
    const states = try a.alloc(Git.RefState, names.len);
    try git.readRefStates(names, states);
    const direct = try a.alloc(?git_mod.Oid, names.len);
    for (states, direct) |state, *oid| oid.* = if (state == .direct) state.direct else null;
    const commits = try a.alloc(?git_mod.Oid, names.len);
    try git.peelCommits(direct, commits);
    const tips = try a.alloc(?[]const u8, names.len);
    for (names, states, commits, tips) |name, state, commit, *tip| {
        tip.* = if (commit) |oid| try oid.dupeHex(a) else null;
        if (tip.* == null) try issues.append(a, .{
            .kind = if (state == .symbolic) .symbolic_ref else .missing_branch,
            .ref_name = name.bytes,
        });
    }
    return tips;
}

/// Strict view of the stack selected for this invocation.
pub fn inspect(parent: *const Git) !Snapshot {
    try parent.ensureWorkTree();
    var refs = try registry.resolve(parent);
    defer refs.deinit(parent.allocator);
    return inspectStack(parent, &refs);
}

pub fn inspectStack(parent: *const Git, refs: *const layout.StackRefs) !Snapshot {
    var view = try observeStack(parent, refs);
    errdefer view.deinit();
    for (view.issues) |issue| switch (issue.kind) {
        .pending_publication => return error.RefTransactionPending,
        .invalid_manifest => return error.InvalidManifest,
        .unsupported_manifest => return error.UnsupportedManifestVersion,
        .symbolic_ref => return error.SymbolicRef,
        .merge_history => return error.MergeCommitsUnsupported,
        .invalid_boundary => return error.InvalidLayerBoundary,
        else => return error.InvalidStack,
    };
    const a = view._arena.allocator();
    const state = view.state.?;
    const layers = try a.alloc(Layer, view.layers.len);
    for (view.layers, layers) |layer, *out| out.* = .{ .ref_name = layer.branch, .oid = layer.recorded_boundary_oid, .branch_oid = layer.branch_oid.?, .commits = layer.commits.? };
    return .{ .state = state, .manifest_oid = view.manifest_oid.?, .config = .{ .base_ref = state.base_branch, .work_ref = state.work_branch, .anchor_oid = try a.dupe(u8, state.anchor_oid.hex()) }, .layers = layers, .work_oid = view.work_oid.?, .unstacked_commits = view.unstacked_commits.?, .base_moved = view.base_moved.?, ._arena = view._arena };
}

pub const InitOptions = struct {
    base: []const u8,
    /// layer branch prefix; `stakrr.prefix`, then `stakrr/`, when null
    prefix: ?[]const u8 = null,
};

pub fn initStack(original: *const Git, base_name: []const u8) !void {
    return initStackWith(original, .{ .base = base_name });
}

/// Adopt the current branch as a new stack's rolling work on top of `base`.
pub fn initStackWith(original: *const Git, options: InitOptions) !void {
    var mutation = try mutation_mod.begin(original, .init);
    defer mutation.deinit();
    const git = mutation.repo();
    const a = git.allocator;
    const refs = mutation.stackRefs();
    const existing = try git.readDirectRefAlloc(try RefName.init(refs.manifest));
    defer if (existing) |oid| a.free(oid);
    if (existing != null) return error.AlreadyInitialized;
    const configured = if (options.prefix == null) try git.configGetEffective("stakrr.prefix") else null;
    defer if (configured) |value| a.free(value);
    const prefix = options.prefix orelse configured orelse layout.default_layer_prefix;
    if (!model.validPrefix(prefix)) return error.InvalidLayerPrefix;
    const work = refs.work;
    const base = if (std.mem.startsWith(u8, options.base, layout.branch_prefix)) try a.dupe(u8, options.base) else try std.fmt.allocPrint(a, layout.branch_prefix ++ "{s}", .{options.base});
    defer a.free(base);
    if (std.mem.eql(u8, base, work)) return error.BaseEqualsWork;
    if (model.blocksLayerPrefix(prefix, base) or model.blocksLayerPrefix(prefix, work)) return error.ReservedBranchNamespace;
    const base_ref = try BranchRef.init(base);
    const work_ref = try BranchRef.init(work);
    {
        var stacks = try registry.index(git);
        defer stacks.deinit();
        if (stacks.owner(work)) |_| return error.BranchInOtherStack;
        if (stacks.conflicting(work, refs.name)) |_| return error.StackNameConflict;
    }
    const base_oid = (try git.readDirectRefAlloc(base_ref.name)) orelse return error.BaseNotFound;
    defer a.free(base_oid);
    const work_oid = try git.branchCommitAlloc(work_ref);
    defer a.free(work_oid);
    if (!try git.isAncestor(base_oid, work_oid)) return error.BaseNotAncestor;
    var history = try git.history(base_oid, work_oid);
    defer history.deinit(a);
    if (!history.linear) return error.MergeCommitsUnsupported;
    const oid = try store.create(git, .{ .base_branch = base_ref, .work_branch = work_ref, .layer_prefix = prefix, .anchor_oid = try git.parseOid(base_oid), .layers = &.{} });
    defer a.free(oid);
    try mutation.publish(.{ .message = "stakrr: init", .updates = &.{ try git.verifyRef(base, base_oid), try git.verifyRef(work, work_oid), try git.createRef(refs.manifest, oid) } });
}

/// carve the next stack layer out of the linear rolling branch
/// head, index, working tree and existing branch refs remain untouched
pub fn cut(
    original_git: *const Git,
    name: []const u8,
    revision: ?[]const u8,
) !void {
    const branch = try cutLayer(original_git, name, revision);
    original_git.allocator.free(branch);
}

/// `cut`, returning the new layer's full branch ref owned by the caller.
pub fn cutLayer(
    original_git: *const Git,
    name: []const u8,
    revision: ?[]const u8,
) ![]u8 {
    var mutation = try mutation_mod.begin(original_git, .stack);
    defer mutation.deinit();
    const git = mutation.repo();
    const allocator = git.allocator;
    const refs = mutation.stackRefs();

    // validate the name before inspecting the stack
    if (name.len == 0 or name[0] == '-' or !validCutName(name))
        return error.InvalidLayerName;

    var snapshot = try inspectStack(git, refs);
    defer snapshot.deinit();

    const new_ref = try model.layerBranch(allocator, snapshot.state.layer_prefix, name);
    defer allocator.free(new_ref);
    _ = BranchRef.init(new_ref) catch return error.InvalidLayerName;
    git.checkRefFormat(new_ref) catch |err| switch (err) {
        error.InvalidRefName => return error.InvalidLayerName,
        else => return err,
    };

    var current_branch = try git.currentBranch();
    defer current_branch.deinit(allocator);
    const current_ref = current_branch.value.name.bytes;

    if (!std.mem.eql(u8, current_ref, snapshot.config.work_ref.name.bytes))
        return error.NotOnWorkBranch;

    for (snapshot.layers) |layer| {
        if (layer.stale()) return error.StaleLayers;
        if (model.conflict(layer.ref_name, new_ref))
            return error.LayerExists;
    }
    if (model.conflict(new_ref, snapshot.config.work_ref.name.bytes) or model.conflict(new_ref, snapshot.config.base_ref.name.bytes))
        return error.LayerExists;
    {
        var stacks = try registry.index(git);
        defer stacks.deinit();
        if (stacks.conflicting(new_ref, refs.name)) |_| return error.BranchInOtherStack;
    }
    if (try registry.pendingConflict(git, new_ref, refs.name)) |owner| {
        allocator.free(owner);
        return error.BranchInOtherStack;
    }
    try requireBranchFree(git, new_ref);

    const target = if (revision) |rev|
        try git.resolveCommitAlloc(rev)
    else
        try allocator.dupe(u8, snapshot.work_oid);
    defer allocator.free(target);

    const last_layer: ?Layer = if (snapshot.layers.len != 0)
        snapshot.layers[snapshot.layers.len - 1]
    else
        null;

    const lower = if (last_layer) |layer|
        layer.oid
    else
        snapshot.config.anchor_oid;

    if (std.mem.eql(u8, lower, target))
        return error.EmptyCut;

    if (!try git.isAncestor(lower, target))
        return error.InvalidCutBoundary;

    if (!try git.isAncestor(target, snapshot.work_oid))
        return error.CutOutsideWork;

    const appended = try allocator.alloc(model.Layer, snapshot.state.layers.len + 1);
    defer allocator.free(appended);
    @memcpy(appended[0..snapshot.state.layers.len], snapshot.state.layers);
    appended[appended.len - 1] = .{ .branch = try BranchRef.init(new_ref), .recorded_boundary_oid = try git.parseOid(target) };
    var next_state = snapshot.state;
    next_state.layers = appended;
    const oid = try store.create(git, next_state);
    defer allocator.free(oid);
    var updates: std.ArrayList(Git.RefUpdate) = .empty;
    defer updates.deinit(allocator);
    try updates.appendSlice(allocator, &.{ try git.updateRef(refs.manifest, snapshot.manifest_oid, oid), try git.verifyRef(snapshot.config.work_ref.name.bytes, snapshot.work_oid), try git.createRef(new_ref, target) });
    for (snapshot.layers) |layer| try updates.append(allocator, try git.verifyRef(layer.ref_name, layer.branch_oid));
    try mutation.publish(.{ .message = "stakrr: cut", .updates = updates.items });
    return original_git.allocator.dupe(u8, new_ref);
}

/// Cut names follow branch-name rules on their own, before any prefix applies.
fn validCutName(name: []const u8) bool {
    var buf: [512]u8 = undefined;
    const probe = std.fmt.bufPrint(&buf, layout.branch_prefix ++ "x/{s}", .{name}) catch return false;
    _ = BranchRef.init(probe) catch return false;
    return true;
}

/// The prefix is not reserved, so a new layer must not collide with any
/// existing branch, including Git's file/directory rule for ref paths.
fn requireBranchFree(git: *const Git, ref: []const u8) !void {
    // the branch itself and every parent path, read together
    var names: std.ArrayList(RefName) = .empty;
    defer names.deinit(git.allocator);
    try names.append(git.allocator, try RefName.init(ref));
    var start = layout.branch_prefix.len;
    while (std.mem.indexOfScalarPos(u8, ref, start, '/')) |slash| : (start = slash + 1) {
        try names.append(git.allocator, try RefName.init(ref[0..slash]));
    }
    const states = try git.allocator.alloc(Git.RefState, names.items.len);
    defer git.allocator.free(states);
    try git.readRefStates(names.items, states);
    for (states) |state| if (state != .absent) return error.BranchExists;
    const children = try std.fmt.allocPrint(git.allocator, "{s}/", .{ref});
    defer git.allocator.free(children);
    var listed = git.listDirectRefs(children) catch |err| switch (err) {
        error.SymbolicRef => return error.BranchExists,
        else => return err,
    };
    defer listed.deinit(git.allocator);
    if (listed.refs.len != 0) return error.BranchExists;
}

pub const ResetResult = struct { deleted_layers: usize, kept_layers: usize };
pub const ResetOptions = struct { delete_layers: bool = false };
/// Archive all roots before deleting state. Only the stack's own manifest
/// layers are touched; a corrupt manifest is archived and its branches kept.
pub fn reset(original: *const Git, options: ResetOptions) !ResetResult {
    var arena: std.heap.ArenaAllocator = .init(original.allocator);
    defer arena.deinit();
    const scoped = original.withAllocator(arena.allocator());
    // Deleting layers can remove another stack's base, so it excludes inits.
    var mutation = try mutation_mod.begin(&scoped, if (options.delete_layers) .claim else .stack);
    defer mutation.deinit();
    const git = mutation.repo();
    const refs = mutation.stackRefs();
    const state = (try git.readDirectRefAlloc(try RefName.init(refs.manifest))) orelse {
        if (mutation.recovered) return .{ .deleted_layers = 0, .kept_layers = 0 };
        return error.NotInitialized;
    };
    const decoded: ?StackState = blk: {
        const owned = store.loadAt(git, state) catch |err| switch (err) {
            error.InvalidManifest, error.UnsupportedManifestVersion => break :blk null,
            else => return err,
        };
        store.requireOwner(refs, owned.value) catch break :blk null;
        break :blk owned.value;
    };
    var updates: std.ArrayList(Git.RefUpdate) = .empty;
    var rescue: std.ArrayList([]const u8) = .empty;
    var moves: std.ArrayList(operations.Move) = .empty;
    try updates.append(git.allocator, try git.deleteRef(refs.manifest, state));
    try rescue.append(git.allocator, state);
    // Only deleting layers needs to know which other stacks build on them.
    var stacks: ?registry.Index = if (options.delete_layers) try registry.index(git) else null;
    defer if (stacks) |*value| value.deinit();
    const layers: []const model.Layer = if (decoded) |value| value.layers else &.{};
    const names = try git.allocator.alloc(RefName, layers.len);
    for (layers, names) |layer, *name| name.* = layer.branch.name;
    const tips = try git.allocator.alloc(Git.RefState, layers.len);
    try git.readRefStates(names, tips);
    var present: usize = 0;
    for (layers, tips) |layer, tip| {
        const oid = switch (tip) {
            .absent => continue,
            .direct => |oid| oid,
            // re-read alone, for the same diagnostics as before
            .symbolic => (try git.readDirectRef(layer.branch.name)) orelse continue,
        };
        present += 1;
        try rescue.append(git.allocator, try oid.dupeHex(git.allocator));
        const others = if (stacks) |*value| value else continue;
        var based = others.basedOn(layer.branch.name.bytes);
        while (based.next()) |entry| if (!std.mem.eql(u8, entry.name, refs.name)) return error.LayerIsOtherBase;
        try updates.append(git.allocator, (Git.ExpectedRef{ .name = layer.branch.name, .oid = oid }).delete());
        try moves.append(git.allocator, .{ .name = layer.branch.name.bytes, .before = try oid.dupeHex(git.allocator), .after = null });
    }
    const old = try git.readDirectRefAlloc(try RefName.init(refs.oplog));
    const archive = try operations.create(git, .{ .kind = .reset, .before_manifest = state, .after_manifest = null, .moves = moves.items, .rescue = rescue.items, .previous = old }, null);
    try updates.append(git.allocator, try operations.update(git, refs.oplog, old, archive));
    try mutation.publish(.{ .message = "stakrr: reset", .updates = updates.items });
    return .{ .deleted_layers = if (options.delete_layers) present else 0, .kept_layers = if (options.delete_layers) 0 else present };
}

pub const Direction = enum { up, down };

/// Navigation positions: base, ordered layers, rolling work.
fn navigationRef(snapshot: *const Snapshot, index: usize) []const u8 {
    if (index == 0) return snapshot.config.base_ref.name.bytes;
    if (index == snapshot.layers.len + 1)
        return snapshot.config.work_ref.name.bytes;
    return snapshot.layers[index - 1].ref_name;
}

/// Returns false when already at the requested end of the stack.
pub fn navigate(original_git: *const Git, direction: Direction) !bool {
    var mutation = try mutation_mod.begin(original_git, .stack);
    defer mutation.deinit();
    const git = mutation.repo();
    var snapshot = try inspectStack(git, mutation.stackRefs());
    defer snapshot.deinit();

    var current_branch = try git.currentBranch();
    defer current_branch.deinit(git.allocator);
    const current = current_branch.value.name.bytes;

    const top = snapshot.layers.len + 1;
    const index = for (0..(top + 1)) |i| {
        if (std.mem.eql(u8, current, navigationRef(&snapshot, i)))
            break i;
    } else return error.NotOnStackBranch;

    const target_index = switch (direction) {
        .up => if (index == top) return false else index + 1,
        .down => if (index == 0) return false else index - 1,
    };

    try mutation.switchBranch(try BranchRef.init(navigationRef(&snapshot, target_index)));
    return true;
}

/// Switch to a layer's branch by its cut name or short branch name. Commits
/// made there are picked up by the next restack.
pub fn go(original_git: *const Git, name: []const u8) !void {
    var mutation = try mutation_mod.begin(original_git, .stack);
    defer mutation.deinit();
    const git = mutation.repo();
    var snapshot = try inspectStack(git, mutation.stackRefs());
    defer snapshot.deinit();
    const index = findLayer(snapshot.state, snapshot.layers, name) orelse return error.UnknownCut;
    return mutation.switchBranch(try BranchRef.init(snapshot.layers[index].ref_name));
}

/// The layer whose cut name or short branch name is `name`.
pub fn findLayer(state: StackState, layers: []const Layer, name: []const u8) ?usize {
    for (layers, 0..) |layer, i| {
        if (state.layerName(layer.ref_name)) |short| if (std.mem.eql(u8, short, name)) return i;
    }
    for (layers, 0..) |layer, i| {
        if (std.mem.eql(u8, layout.shortBranch(layer.ref_name), name)) return i;
    }
    return null;
}
