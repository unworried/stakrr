//! Stack discovery and selection across a repository and its worktrees.
//! Read-only: never locks, recovers or repairs state.
const std = @import("std");
const Git = @import("git.zig").Git;
const types = @import("git_types.zig");
const layout = @import("layout.zig");
const model = @import("stack_state.zig");
const store = @import("state_store.zig");

pub const Error = error{ NoStack, AmbiguousStack, LegacyStateFound, InvalidStackName };

pub const Entry = struct {
    /// the work branch's short name
    name: []const u8,
    /// null when the manifest is unreadable; such a stack claims only its name
    state: ?model.StackState,
};

/// Every stack manifest. Values belong to the index arena until deinit.
pub const Index = struct {
    entries: []const Entry,
    _arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Index) void {
        self._arena.deinit();
        self.* = undefined;
    }

    /// The stack owning `branch` (a full ref) as its work branch or a layer.
    pub fn owner(self: *const Index, branch: []const u8) ?*const Entry {
        if (!std.mem.startsWith(u8, branch, layout.branch_prefix)) return null;
        for (self.entries) |*entry| {
            if (eql(entry.name, branch[layout.branch_prefix.len..]) or isLayer(entry, branch)) return entry;
        }
        return null;
    }

    /// A stack, other than `except`, whose own branch names conflict with
    /// `branch` as an equal name or a path prefix (Git's D/F rule).
    pub fn conflicting(self: *const Index, branch: []const u8, except: ?[]const u8) ?*const Entry {
        for (self.entries) |*entry| {
            if (except) |name| if (eql(entry.name, name)) continue;
            if (std.mem.startsWith(u8, branch, layout.branch_prefix) and
                model.conflict(entry.name, branch[layout.branch_prefix.len..])) return entry;
            const state = entry.state orelse continue;
            for (state.layers) |layer| if (model.conflict(layer.branch.name.bytes, branch)) return entry;
        }
        return null;
    }

    /// Stacks built directly on `branch`.
    pub fn basedOn(self: *const Index, branch: []const u8, out: *std.ArrayList(*const Entry), a: std.mem.Allocator) !void {
        for (self.entries) |*entry| {
            const state = entry.state orelse continue;
            if (eql(state.base_branch.name.bytes, branch)) try out.append(a, entry);
        }
    }
};

pub fn index(parent: *const Git) !Index {
    var arena: std.heap.ArenaAllocator = .init(parent.allocator);
    errdefer arena.deinit();
    const git = parent.withAllocator(arena.allocator());
    const a = git.allocator;
    const listed = try git.listDirectRefs(layout.stacks_prefix);
    const entries = try a.alloc(Entry, listed.refs.len);
    // One `cat-file --batch` for every manifest: its commit, then its blob.
    const specs = try a.alloc([]const u8, 2 * listed.refs.len);
    for (listed.refs, 0..) |*ref, i| {
        specs[2 * i] = try ref.oid.dupeHex(a);
        specs[2 * i + 1] = try std.fmt.allocPrint(a, "{s}:stack.json", .{specs[2 * i]});
    }
    const objects = try git.readObjects(specs);
    const format = try git.objectFormat();
    for (listed.refs, entries, 0..) |*ref, *entry, i| {
        const name = ref.name.bytes[layout.stacks_prefix.len..];
        entry.* = .{ .name = name, .state = null };
        const loaded = store.decodeObjects(a, format, objects.objects[2 * i], objects.objects[2 * i + 1]) catch |err| switch (err) {
            error.InvalidManifest, error.UnsupportedManifestVersion => continue,
            else => return err,
        };
        if (eql(loaded.value.work_branch.short(), name)) entry.state = loaded.value;
    }
    return .{ .entries = entries, ._arena = arena };
}

/// The stack a command acts on, owned by the caller's allocator:
/// 1. `--stack`;
/// 2. HEAD's branch: a stack's work branch (or one with retained history or
///    a pending publication), then a layer, then a branch named in a pending
///    publication, then the base of exactly one stack;
/// 3. the replay workspace or origin checkout of exactly one pending restack;
/// 4. `STAKRR_STACK`;
/// 5. the repository's only stack;
/// 6. HEAD's branch as a stack that is not initialized yet.
pub fn resolve(git: *const Git) !layout.StackRefs {
    const a = git.allocator;
    if (git.stack) |name| return named(a, name);
    const head = try git.head();
    defer if (head) |ref| a.free(ref);
    const branch: ?[]const u8 = if (head) |ref|
        if (types.BranchRef.init(ref)) |_| ref else |_| null
    else
        null;
    var idx: ?Index = null;
    defer if (idx) |*value| value.deinit();
    if (branch) |ref| {
        const short = ref[layout.branch_prefix.len..];
        {
            var refs = try layout.StackRefs.init(a, short);
            errdefer refs.deinit(a);
            if (try hasStackRefs(git, &refs)) return refs;
            refs.deinit(a);
        }
        idx = try index(git);
        if (idx.?.owner(ref)) |entry| return layout.StackRefs.init(a, entry.name);
        // An interrupted publication may already have removed the manifest.
        if (try pendingOwner(git, ref)) |name| {
            defer a.free(name);
            return layout.StackRefs.init(a, name);
        }
        var based: std.ArrayList(*const Entry) = .empty;
        defer based.deinit(a);
        try idx.?.basedOn(ref, &based, a);
        if (based.items.len == 1) return layout.StackRefs.init(a, based.items[0].name);
        if (based.items.len > 1) return error.AmbiguousStack;
    }
    if (try sessionOwner(git)) |name| {
        defer a.free(name);
        return layout.StackRefs.init(a, name);
    }
    if (git.stack_fallback) |name| return named(a, name);
    if (idx == null) idx = try index(git);
    if (idx.?.entries.len == 1) return layout.StackRefs.init(a, idx.?.entries[0].name);
    if (try hasLegacyState(git)) return error.LegacyStateFound;
    if (branch) |ref| return layout.StackRefs.forBranch(a, ref);
    return if (idx.?.entries.len > 1) error.AmbiguousStack else error.NoStack;
}

fn named(a: std.mem.Allocator, name: []const u8) !layout.StackRefs {
    return layout.StackRefs.init(a, name) catch |err| switch (err) {
        error.InvalidRefName => error.InvalidStackName,
        else => err,
    };
}

/// `<oid>:<file>` of each ref in one Git process; null unless it is a blob.
/// Values belong to the caller's arena.
fn readFiles(git: *const Git, refs: []const Git.ExpectedRef, comptime file: []const u8) ![]?[]const u8 {
    const a = git.allocator;
    const specs = try a.alloc([]const u8, refs.len);
    for (refs, specs) |*ref, *spec| spec.* = try std.fmt.allocPrint(a, "{s}:" ++ file, .{ref.oid.hex()});
    const objects = try git.readObjects(specs);
    const blobs = try a.alloc(?[]const u8, refs.len);
    for (objects.objects, blobs) |object, *blob| {
        blob.* = if (object) |found| if (eql(found.kind, "blob")) found.data else null else null;
    }
    return blobs;
}

/// Whether a stack has a manifest, retained history or a pending publication.
/// A symbolic ref counts as present, so commands reach it and report it.
fn hasStackRefs(git: *const Git, refs: *const layout.StackRefs) !bool {
    var states: [3]Git.RefState = undefined;
    try git.readRefStates(&.{
        try types.RefName.init(refs.manifest),
        try types.RefName.init(refs.oplog),
        try types.RefName.init(refs.transaction),
    }, &states);
    for (states) |state| if (state != .absent) return true;
    return false;
}

/// The stack whose pending publication intent writes `branch`. Verify-only
/// entries (an init's base, a cut's other layers) claim nothing.
fn pendingOwner(git: *const Git, branch: []const u8) !?[]u8 {
    return pendingWriter(git, branch, null, .exact);
}

/// A stack other than `except` whose pending publication intent writes a ref
/// that conflicts with `branch`: creating `branch` now would make that
/// stack's recovery find an unexpected value.
pub fn pendingConflict(git: *const Git, branch: []const u8, except: ?[]const u8) !?[]u8 {
    return pendingWriter(git, branch, except, .conflict);
}

fn pendingWriter(parent: *const Git, branch: []const u8, except: ?[]const u8, match: enum { exact, conflict }) !?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(parent.allocator);
    defer arena.deinit();
    const git = parent.withAllocator(arena.allocator());
    const a = git.allocator;
    const listed = try git.listDirectRefs(layout.transactions_prefix);
    const blobs = try readFiles(&git, listed.refs, "transaction.json");
    for (listed.refs, blobs) |*ref, blob| {
        const raw = blob orelse continue;
        const name = ref.name.bytes[layout.transactions_prefix.len..];
        if (except) |skip| if (eql(name, skip)) continue;
        const Probe = struct { changes: []const struct { name: []const u8, old: ?[]const u8 = null, new: ?[]const u8 = null } };
        const parsed = std.json.parseFromSlice(Probe, a, raw, .{ .ignore_unknown_fields = true }) catch continue;
        for (parsed.value.changes) |change| {
            const hit = switch (match) {
                .exact => eql(change.name, branch),
                .conflict => model.conflict(change.name, branch),
            };
            if (hit and !sameOid(change.old, change.new)) return try parent.allocator.dupe(u8, name);
        }
    }
    return null;
}

/// The stack whose pending restack this worktree started or replays in.
/// Only the owner fields are read, so a damaged session still resolves.
fn sessionOwner(parent: *const Git) !?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(parent.allocator);
    defer arena.deinit();
    const git = parent.withAllocator(arena.allocator());
    const a = git.allocator;
    const listed = try git.listDirectRefs(layout.sessions_prefix);
    if (listed.refs.len == 0) return null;
    const here = try git.gitDir();
    var found: ?[]const u8 = null;
    const blobs = try readFiles(&git, listed.refs, "session.json");
    for (listed.refs, blobs) |*ref, blob| {
        const raw = blob orelse continue;
        const Probe = struct { owner: []const u8, workspace_owner: ?[]const u8 = null };
        const parsed = std.json.parseFromSlice(Probe, a, raw, .{ .ignore_unknown_fields = true }) catch continue;
        const probe = parsed.value;
        const mine = eql(probe.owner, here) or (if (probe.workspace_owner) |w| eql(w, here) else false);
        if (!mine) continue;
        if (found != null) return error.AmbiguousStack;
        found = ref.name.bytes[layout.sessions_prefix.len..];
    }
    return if (found) |name| try parent.allocator.dupe(u8, name) else null;
}

/// v0.2 single-stack state that `stakrr migrate` must move first.
pub fn hasLegacyState(git: *const Git) !bool {
    const refs = [_][]const u8{ layout.legacy.state_ref, layout.legacy.session_ref, layout.legacy.oplog_ref };
    const listed = try git.output(&.{ "for-each-ref", "--format=%(refname)", refs[0], refs[1], refs[2] });
    defer git.allocator.free(listed);
    var lines = std.mem.tokenizeScalar(u8, listed, '\n');
    while (lines.next()) |line| {
        for (refs) |ref| if (eql(line, ref)) return true;
    }
    return false;
}

/// One stack as `stakrr stacks` reports it. Values belong to the overview arena.
pub const Summary = struct {
    name: []const u8,
    base: ?[]const u8,
    layer_prefix: ?[]const u8,
    layers: []const []const u8,
    /// worktrees with the work branch or a layer checked out
    worktrees: []const []const u8,
    /// edit session phase, when a restack is pending
    session: ?[]const u8,
    /// publication intent awaiting `stakrr continue`
    pending: bool,
    valid: bool,
};

pub const Overview = struct {
    stacks: []const Summary,
    legacy: bool,
    _arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Overview) void {
        self._arena.deinit();
        self.* = undefined;
    }
};

/// Every stack without walking history: manifests, checkouts and pending work.
pub fn overview(parent: *const Git) !Overview {
    var idx = try index(parent);
    errdefer idx.deinit();
    const git = parent.withAllocator(idx._arena.allocator());
    const a = git.allocator;
    const checkouts = (try @import("coordination.zig").listCheckouts(&git)).items;
    const summaries = try a.alloc(Summary, idx.entries.len);
    // Every stack's session and intent ref, then the sessions' phases, read together.
    const names = try a.alloc(types.RefName, 2 * idx.entries.len);
    for (idx.entries, 0..) |*entry, i| {
        const refs = try layout.StackRefs.init(a, entry.name);
        names[2 * i] = try types.RefName.init(refs.session);
        names[2 * i + 1] = try types.RefName.init(refs.transaction);
    }
    const states = try a.alloc(Git.RefState, names.len);
    try git.readRefStates(names, states);
    var sessions: std.ArrayList(Git.ExpectedRef) = .empty;
    for (idx.entries, 0..) |_, i| if (states[2 * i] == .direct)
        try sessions.append(a, .{ .name = names[2 * i], .oid = states[2 * i].direct });
    const phases = try readFiles(&git, sessions.items, "session.json");
    var next_session: usize = 0;
    for (idx.entries, summaries, 0..) |*entry, *out, i| {
        const layers: []const model.Layer = if (entry.state) |state| state.layers else &.{};
        const layer_names = try a.alloc([]const u8, layers.len);
        for (layers, layer_names) |layer, *name| name.* = layer.branch.name.bytes;
        const work = try std.fmt.allocPrint(a, layout.branch_prefix ++ "{s}", .{entry.name});
        var worktrees: std.ArrayList([]const u8) = .empty;
        for (checkouts) |checkout| {
            const checked = checkout.branch orelse continue;
            if (eql(checked, work) or isLayer(entry, checked)) try worktrees.append(a, checkout.path);
        }
        // A session ref that cannot be read reports as "invalid", never as
        // an error, so one damaged stack does not hide the others.
        const session: ?[]const u8 = switch (states[2 * i]) {
            .absent => null,
            .symbolic => "invalid",
            .direct => blk: {
                const raw = phases[next_session];
                next_session += 1;
                break :blk if (raw) |json| sessionPhase(a, json) else "invalid";
            },
        };
        out.* = .{
            .name = entry.name,
            .base = if (entry.state) |state| state.base_branch.name.bytes else null,
            .layer_prefix = if (entry.state) |state| state.layer_prefix else null,
            .layers = layer_names,
            .worktrees = worktrees.items,
            .session = session,
            .pending = states[2 * i + 1] != .absent,
            .valid = entry.state != null,
        };
    }
    return .{ .stacks = summaries, .legacy = try hasLegacyState(&git), ._arena = idx._arena };
}

fn isLayer(entry: *const Entry, branch: []const u8) bool {
    const state = entry.state orelse return false;
    for (state.layers) |layer| if (eql(layer.branch.name.bytes, branch)) return true;
    return false;
}

fn sessionPhase(a: std.mem.Allocator, json: []const u8) []const u8 {
    const Probe = struct { phase: []const u8 };
    const parsed = std.json.parseFromSlice(Probe, a, json, .{ .ignore_unknown_fields = true }) catch return "invalid";
    return parsed.value.phase;
}

fn sameOid(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return eql(a.?, b.?);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
