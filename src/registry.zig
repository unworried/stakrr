//! Stack discovery and selection across a repository and its worktrees.
//! Read-only: never locks, recovers or repairs state.
const std = @import("std");
const Git = @import("git.zig").Git;
const types = @import("git_types.zig");
const layout = @import("layout.zig");
const model = @import("stack_state.zig");

pub const Error = error{ NoStack, AmbiguousStack, LegacyStateFound, InvalidStackName };

pub const Entry = struct {
    /// the work branch's short name
    name: []const u8,
    manifest_oid: []const u8,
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
            if (eql(entry.name, branch[layout.branch_prefix.len..])) return entry;
            const state = entry.state orelse continue;
            for (state.layers) |layer| if (eql(layer.branch.name.bytes, branch)) return entry;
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

    pub fn find(self: *const Index, name: []const u8) ?*const Entry {
        for (self.entries) |*entry| if (eql(entry.name, name)) return entry;
        return null;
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
        entry.* = .{ .name = name, .manifest_oid = specs[2 * i], .state = null };
        const commit = objects.objects[2 * i] orelse continue;
        const blob = objects.objects[2 * i + 1] orelse continue;
        if (!eql(commit.kind, "commit") or !eql(blob.kind, "blob")) continue;
        const loaded = model.decode(a, format, blob.data) catch |err| switch (err) {
            error.InvalidManifest, error.UnsupportedManifestVersion => continue,
            else => return err,
        };
        // Owned by the index arena; never deinit separately.
        const work = loaded.value.work_branch.name.bytes;
        if (eql(work[layout.branch_prefix.len..], name)) entry.state = loaded.value;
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
        if (try hasStackRef(git, layout.stacks_prefix, short) or try hasStackRef(git, layout.oplogs_prefix, short) or
            try hasStackRef(git, layout.transactions_prefix, short))
            return layout.StackRefs.init(a, short);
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

fn exists(git: *const Git, name: []const u8) !bool {
    return try git.readDirectRef(try types.RefName.init(name)) != null;
}

/// A symbolic ref counts as present, so commands reach it and report it.
fn hasStackRef(git: *const Git, comptime prefix: []const u8, name: []const u8) !bool {
    const ref = try std.fmt.allocPrint(git.allocator, prefix ++ "{s}", .{name});
    defer git.allocator.free(ref);
    return exists(git, ref) catch |err| switch (err) {
        error.SymbolicRef => true,
        else => err,
    };
}

/// The stack whose pending publication intent writes `branch`. Verify-only
/// entries (an init's base, a cut's other layers) claim nothing.
fn pendingOwner(parent: *const Git, branch: []const u8) !?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(parent.allocator);
    defer arena.deinit();
    const git = parent.withAllocator(arena.allocator());
    const a = git.allocator;
    const listed = try git.listDirectRefs(layout.transactions_prefix);
    for (listed.refs) |*ref| {
        const path = try std.fmt.allocPrint(a, "{s}:transaction.json", .{ref.oid.hex()});
        const raw = git.outputRaw(&.{ "cat-file", "blob", path }) catch |err| switch (err) {
            error.GitFailed => continue,
            else => return err,
        };
        const Probe = struct { changes: []const struct { name: []const u8, old: ?[]const u8 = null, new: ?[]const u8 = null } };
        const parsed = std.json.parseFromSlice(Probe, a, raw, .{ .ignore_unknown_fields = true }) catch continue;
        for (parsed.value.changes) |change| if (eql(change.name, branch) and !sameOid(change.old, change.new))
            return try parent.allocator.dupe(u8, ref.name.bytes[layout.transactions_prefix.len..]);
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
    const here = try git.path(&.{ "rev-parse", "--absolute-git-dir" });
    var found: ?[]const u8 = null;
    for (listed.refs) |*ref| {
        const path = try std.fmt.allocPrint(a, "{s}:session.json", .{ref.oid.hex()});
        const raw = git.outputRaw(&.{ "cat-file", "blob", path }) catch |err| switch (err) {
            error.GitFailed => continue,
            else => return err,
        };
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
    const listed = try git.output(&.{ "for-each-ref", "--format=%(refname)", layout.legacy.state_ref, layout.legacy.session_ref });
    defer git.allocator.free(listed);
    var lines = std.mem.tokenizeScalar(u8, listed, '\n');
    while (lines.next()) |line| {
        if (eql(line, layout.legacy.state_ref) or eql(line, layout.legacy.session_ref)) return true;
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
    const checkouts = try @import("coordination.zig").listCheckouts(&git);
    const summaries = try a.alloc(Summary, idx.entries.len);
    for (idx.entries, summaries) |*entry, *out| {
        const refs = try layout.StackRefs.init(a, entry.name);
        var layers: std.ArrayList([]const u8) = .empty;
        var worktrees: std.ArrayList([]const u8) = .empty;
        for (checkouts) |checkout| {
            const checked = checkout.branch orelse continue;
            if (eql(checked, refs.work) or isLayer(entry, checked)) try worktrees.append(a, checkout.path);
        }
        if (entry.state) |state| for (state.layers) |layer| try layers.append(a, layer.branch.name.bytes);
        out.* = .{
            .name = entry.name,
            .base = if (entry.state) |state| state.base_branch.name.bytes else null,
            .layer_prefix = if (entry.state) |state| state.layer_prefix else null,
            .layers = layers.items,
            .worktrees = worktrees.items,
            .session = try sessionPhase(&git, refs.session),
            .pending = exists(&git, refs.transaction) catch |err| switch (err) {
                error.SymbolicRef => true,
                else => return err,
            },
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

/// A session ref that cannot be read reports as "invalid", never as an error,
/// so one damaged stack does not hide the others.
fn sessionPhase(git: *const Git, session_ref: []const u8) !?[]const u8 {
    const oid = (git.readDirectRefAlloc(try types.RefName.init(session_ref)) catch |err| switch (err) {
        error.SymbolicRef => return "invalid",
        else => return err,
    }) orelse return null;
    const path = try std.fmt.allocPrint(git.allocator, "{s}:session.json", .{oid});
    const raw = git.outputRaw(&.{ "cat-file", "blob", path }) catch |err| switch (err) {
        error.GitFailed => return "invalid",
        else => return err,
    };
    const Probe = struct { phase: []const u8 };
    const parsed = std.json.parseFromSlice(Probe, git.allocator, raw, .{ .ignore_unknown_fields = true }) catch return "invalid";
    return parsed.value.phase;
}

fn sameOid(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return eql(a.?, b.?);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
