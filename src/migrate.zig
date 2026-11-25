//! One-time move of v0.2 single-stack state into per-stack refs. Every object
//! stays reachable: refs are renamed in one guarded transaction, and an active
//! session moves in place so `continue` resumes it. v0.1 refs are reported only.
const std = @import("std");
const Git = @import("git.zig").Git;
const types = @import("git_types.zig");
const layout = @import("layout.zig");
const store = @import("state_store.zig");
const checkpoint = @import("edit_session.zig");
const operations = @import("operation.zig");
const mutation_mod = @import("mutation.zig");
const registry = @import("registry.zig");

pub const Error = error{ NothingToMigrate, MigrationTargetExists, MigrationNeedsStack, MigrationStackMismatch };

pub const Result = struct {
    /// the stack now holding the v0.2 state; null when there was none
    stack: ?[]const u8,
    /// v0.1 refs, left for the user to inspect and delete
    legacy_refs: []const []const u8,
    _arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Result) void {
        self._arena.deinit();
        self.* = undefined;
    }
};

/// The v0.2 state names its own stack. `git.stack` fills in only when it
/// cannot (a corrupt manifest, an unreadable log), and must agree otherwise.
pub fn migrate(original: *const Git) !Result {
    var arena: std.heap.ArenaAllocator = .init(original.allocator);
    errdefer arena.deinit();
    const scoped = original.withAllocator(arena.allocator());
    var mutation = try mutation_mod.begin(&scoped, .refs);
    defer mutation.deinit();
    const git = mutation.repo();
    const state = try read(git, layout.legacy.state_ref);
    const session = try read(git, layout.legacy.session_ref);
    const oplog = try read(git, layout.legacy.oplog_ref);
    const v1 = try v1Refs(git);
    if (state == null and session == null and oplog == null) {
        if (v1.len == 0 and !mutation.recovered) return error.NothingToMigrate;
        return .{ .stack = null, .legacy_refs = v1, ._arena = arena };
    }
    const name = try stackName(git, state, session, oplog);
    const refs = layout.StackRefs.init(git.allocator, name) catch return error.MigrationNeedsStack;
    {
        // Another stack may already own or path-conflict with this work branch.
        var stacks = try registry.index(git);
        defer stacks.deinit();
        if (stacks.owner(refs.work)) |entry| if (!std.mem.eql(u8, entry.name, refs.name)) return error.BranchInOtherStack;
        if (stacks.conflicting(refs.work, refs.name)) |_| return error.StackNameConflict;
    }
    var updates: std.ArrayList(Git.RefUpdate) = .empty;
    for ([_]struct { from: []const u8, to: []const u8, oid: ?[]const u8 }{
        .{ .from = layout.legacy.state_ref, .to = refs.manifest, .oid = state },
        .{ .from = layout.legacy.session_ref, .to = refs.session, .oid = session },
        .{ .from = layout.legacy.oplog_ref, .to = refs.oplog, .oid = oplog },
    }) |move| {
        const oid = move.oid orelse continue;
        if (try read(git, move.to) != null) return error.MigrationTargetExists;
        try updates.appendSlice(git.allocator, &.{ try git.createRef(move.to, oid), try git.deleteRef(move.from, oid) });
    }
    try mutation.publish(.{ .message = "stakrr: migrate", .updates = updates.items });
    return .{ .stack = refs.name, .legacy_refs = v1, ._arena = arena };
}

fn read(git: *const Git, name: []const u8) !?[]const u8 {
    return git.readDirectRefAlloc(try types.RefName.init(name));
}

/// The work branch the v0.2 state describes, newest evidence first; an
/// explicit `--stack` is used only when that evidence is unreadable.
fn stackName(git: *const Git, state: ?[]const u8, session: ?[]const u8, oplog: ?[]const u8) ![]const u8 {
    const described = describedName(git, state, session, oplog) catch |err| switch (err) {
        error.MigrationNeedsStack => return git.stack orelse err,
        else => return err,
    };
    if (git.stack) |name| if (!std.mem.eql(u8, name, described)) return error.MigrationStackMismatch;
    return described;
}

fn describedName(git: *const Git, state: ?[]const u8, session: ?[]const u8, oplog: ?[]const u8) ![]const u8 {
    if (state) |oid| {
        const owned = store.loadAt(git, oid) catch return error.MigrationNeedsStack;
        return owned.value.work_branch.short();
    }
    if (session) |oid| {
        const loaded = checkpoint.loadMetadata(git, oid) catch return error.MigrationNeedsStack;
        return loaded.session.state.work_branch.short();
    }
    const record = (try operations.read(git, oplog.?)) orelse return error.MigrationNeedsStack;
    const manifest = record.before_manifest orelse record.after_manifest orelse return error.MigrationNeedsStack;
    const owned = store.loadAt(git, manifest) catch return error.MigrationNeedsStack;
    return owned.value.work_branch.short();
}

fn v1Refs(git: *const Git) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (layout.legacy.v1_refs) |name| if (try read(git, name) != null) try found.append(git.allocator, name);
    for (layout.legacy.v1_prefixes) |prefix| {
        const listed = try git.listDirectRefs(prefix);
        for (listed.refs) |ref| try found.append(git.allocator, ref.name.bytes);
    }
    return found.items;
}
