//! human-readable output for the cli. renders values; never runs git
const std = @import("std");
const build_options = @import("build_options");
const stakrr = @import("stakrr");
const stack = stakrr.stack;
const edit = stakrr.edit;
const registry = stakrr.registry;
const term = @import("term.zig");
const Terminal = term.Terminal;

pub const shortRef = stakrr.layout.shortBranch;

pub fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

const help_commands = [_]struct { name: []const u8, args: []const u8, about: []const u8 }{
    .{ .name = "init", .args = "--base <branch> [--prefix <p>]", .about = "adopt current branch as a stack's rolling work" },
    .{ .name = "status", .args = "[--json]", .about = "display layers and unstacked commits" },
    .{ .name = "stacks", .args = "[--json]", .about = "list every stack in the repository" },
    .{ .name = "log", .args = "", .about = "show edit history and rescue commits" },
    .{ .name = "cut", .args = "<name> [--at <rev>]", .about = "create the next layer" },
    .{ .name = "fix", .args = "[<cut>] -m <msg>|--amend", .about = "fold staged changes into a cut, replaying descendants" },
    .{ .name = "go", .args = "<cut>", .about = "switch to a cut and edit it with ordinary commits" },
    .{ .name = "restack", .args = "", .about = "replay what sits above a cut you committed on" },
    .{ .name = "continue", .args = "", .about = "resume a restack after a conflict" },
    .{ .name = "abort", .args = "", .about = "abandon a restack and restore the stack" },
    .{ .name = "quit", .args = "", .about = "drop a pending restack, keeping HEAD and branches" },
    .{
        .name = "reset",
        .args = "[--delete-layers]",
        .about = "forget the stack so it can be re-initialized",
    },
    .{ .name = "up", .args = "", .about = "switch toward rolling work" },
    .{ .name = "down", .args = "", .about = "switch toward the base" },
    .{ .name = "migrate", .args = "", .about = "move v0.2 single-stack state to its stack" },
    .{ .name = "version", .args = "", .about = "print the stakrr version" },
    .{ .name = "help", .args = "", .about = "show this message" },
};

/// Descriptions start in one column, past the widest command and its arguments.
const help_column = blk: {
    var widest: usize = 0;
    for (help_commands) |cmd| widest = @max(widest, cmd.name.len + 1 + cmd.args.len);
    break :blk widest + 2;
};

pub fn printHelp(out: Terminal) !void {
    const w = out.writer;
    try term.styled(out, .bold, "stakrr", .{});
    try term.styled(out, .dim, " {s} // ", .{build_options.version});
    try w.writeAll("downstack from a rolling branch\n\n");

    try term.styled(out, .dim, "usage:", .{});
    try w.writeAll(" stakrr [--stack <name>] <command> [options]\n\n");

    for (help_commands) |cmd| {
        const width = cmd.name.len + @as(usize, if (cmd.args.len != 0) 1 else 0) + cmd.args.len;
        try w.writeAll("  ");
        try term.styled(out, .accent, "{s}", .{cmd.name});
        if (cmd.args.len != 0) try w.print(" {s}", .{cmd.args});
        try w.splatByteAll(' ', help_column - width);
        try term.styled(out, .dim, "{s}", .{cmd.about});
        try w.writeByte('\n');
    }
    try w.writeByte('\n');
    try term.styled(out, .dim, "--stack <name>  act on that stack (its work branch); otherwise the stack is\n" ++
        "                found from the current branch or replay workspace, then STAKRR_STACK", .{});
    try w.writeByte('\n');
}

/// The stack as an active edit session sees it, with the pending transition.
pub fn printEditStatus(out: Terminal, status: edit.Status, current: ?[]const u8) !void {
    const w = out.writer;
    try printStackHeader(out, status.base, status.branches[status.branches.len - 1]);
    try term.styled(out, .dim, "edit", .{});
    try w.writeAll("   ");
    try term.styled(out, .accent, "{s}", .{shortRef(status.branches[status.active])});
    try w.print(" ({s}) → {s}", .{ @tagName(status.phase), shortRef(status.destination) });
    try w.print("\nworkspace: {s}\n", .{status.workspace});
    if (status.progress) |progress| {
        try term.styled(out, .dim, "replay", .{});
        if (status.stopped) |stop| {
            try w.print(" {d}/{d} stopped at ", .{ progress.done + 1, progress.total });
            try term.styled(out, .warn, "{s}", .{stop.oid[0..7]});
            try w.print(" {s}\n", .{stop.subject});
        } else try w.print(" {d}/{d} done\n", .{ progress.done, progress.total });
    }
    try w.writeByte('\n');

    var width: usize = 0;
    for (status.branches) |ref| width = @max(width, columnWidth(status.base, ref));

    var i = status.branches.len;
    while (i > 0) {
        i -= 1;
        const active = i == status.active;
        try printStackRow(out, status.branches[i], isCurrent(current, status.branches[i]), false, if (active) width else 0);
        if (active)
            try term.styled(out, if (status.phase == .conflict) .warn else .dim, "{s}", .{@tagName(status.phase)});
        try w.writeByte('\n');
    }

    try printFooter(out, status.base, current, width, status.branches.len - 1);
    // every command that can move this phase forward, back, or out
    switch (status.phase) {
        .conflict => try w.writeAll("\n  resolve conflicts, git add, then stakrr continue\n" ++
            "  to give up, commit the resolution, then stakrr abort\n"),
        else => try w.writeAll("\n  stakrr continue\n" ++
            "  stakrr abort restores the stack from before the restack\n" ++
            "  stakrr quit leaves HEAD and branches as they are\n"),
    }
}

/// Git-style hints naming what changed under an edit and how to put it back.
pub fn printDriftHints(out: Terminal, drift: edit.Drift) !void {
    const name = drift.name;
    if (std.mem.eql(u8, name, "HEAD")) {
        const expected = drift.expected.?;
        try hint(out, "HEAD is at {s}, expected {s}", .{ drift.actual.?, shortRef(expected) });
        if (std.mem.startsWith(u8, expected, stakrr.layout.branch_prefix)) {
            try hint(out, "restore it: git switch {s}", .{shortRef(expected)});
        } else try hint(out, "restore it: git switch --detach {s}", .{expected});
    } else if (drift.expected) |expected| {
        if (drift.actual) |actual| {
            try hint(out, "{s} is at {s}, expected {s}", .{ name, actual, expected });
            try keepHint(out, name, actual);
            try hint(out, "restore it: git update-ref {s} {s} {s}", .{ name, expected, actual });
        } else {
            try hint(out, "{s} is missing, expected {s}", .{ name, expected });
            try hint(out, "restore it: git update-ref {s} {s}", .{ name, expected });
        }
    } else {
        const actual = drift.actual.?;
        try hint(out, "{s} at {s} is not part of the edit session", .{ name, actual });
        try keepHint(out, name, actual);
        try hint(out, "remove it: git update-ref -d {s} {s}", .{ name, actual });
    }
    try hint(out, "then rerun the stakrr command, or keep it and leave: stakrr quit", .{});
}

fn keepHint(out: Terminal, name: []const u8, actual: []const u8) !void {
    if (!std.mem.startsWith(u8, name, stakrr.layout.branch_prefix)) return;
    try hint(out, "keep it:    git branch rescue/{s} {s}", .{ shortRef(name), actual });
}

fn hint(out: Terminal, comptime fmt: []const u8, args: anytype) !void {
    try term.styled(out, .dim, "hint:", .{});
    try out.writer.print(" " ++ fmt ++ "\n", args);
}

fn printStackHeader(out: Terminal, base: []const u8, work: []const u8) !void {
    try term.styled(out, .dim, "stack", .{});
    try out.writer.print("  {s} → ", .{shortRef(base)});
    try term.styled(out, .accent, "{s}", .{shortRef(work)});
    try out.writer.writeByte('\n');
}

/// Name column wide enough for the base and `ref`, plus a gutter.
fn columnWidth(base: []const u8, ref: []const u8) usize {
    return @max(shortRef(base).len, shortRef(ref).len) + 3;
}

/// Shared branch markers and column alignment for ordinary and edit status.
fn printStackRow(out: Terminal, ref: []const u8, selected: bool, base: bool, width: usize) !void {
    const name = shortRef(ref);
    try out.writer.writeAll("  ");
    try term.styled(out, if (selected) .accent else .dim, "{s}", .{
        if (selected) "▸" else if (base) "└" else "│",
    });
    try out.writer.print(" {s}", .{name});
    if (width > name.len) try out.writer.splatByteAll(' ', width - name.len);
}

/// The base row and the layer count that close every stack drawing.
fn printFooter(out: Terminal, base: []const u8, current: ?[]const u8, width: usize, layers: usize) !void {
    try printStackRow(out, base, isCurrent(current, base), true, width);
    try term.styled(out, .dim, "base", .{});
    try out.writer.print("\n\n  {d} {s}\n", .{ layers, plural(layers, "layer", "layers") });
}

fn isCurrent(current: ?[]const u8, ref_name: []const u8) bool {
    return if (current) |ref| std.mem.eql(u8, ref, ref_name) else false;
}

pub fn printLog(out: Terminal, log: edit.Log) !void {
    if (log.steps.len == 0) return out.writer.writeAll("no edit history\n");
    for (log.steps) |step| {
        try out.writer.print("{s} {s}", .{ step.time, step.label });
        for (step.moves) |move| try out.writer.print("; {s} {s} → {s}", .{ shortRef(move.name), move.before, move.after orelse "absent" });
        try out.writer.print("; rescue {s}\n", .{step.rescue});
    }
}

/// Render available evidence without pretending unknown observations are zero.
pub fn printStatus(out: Terminal, view: stack.StackObservation, current: ?[]const u8) !void {
    const w = out.writer;
    if (view.state) |state| {
        var width = columnWidth(state.base_branch.name.bytes, state.work_branch.name.bytes);
        for (view.layers) |layer| width = @max(width, columnWidth(state.base_branch.name.bytes, layer.branch));
        try printStackHeader(out, state.base_branch.name.bytes, state.work_branch.name.bytes);
        try w.writeByte('\n');
        if (view.base_moved orelse false) try w.writeAll("  warning: base moved since initialization; layers stay cut from the original base\n");
        try printStackRow(out, state.work_branch.name.bytes, isCurrent(current, state.work_branch.name.bytes), false, width);
        if (view.unstacked_commits) |count| try w.print("{d} unstacked\n", .{count}) else try w.writeAll("  unstacked unavailable\n");
        var i = view.layers.len;
        while (i > 0) {
            i -= 1;
            const layer = view.layers[i];
            try printStackRow(out, layer.branch, isCurrent(current, layer.branch), false, width);
            if (layer.commits) |count| try w.print("{d} {s}", .{ count, plural(count, "commit", "commits") }) else try w.writeAll("  count unavailable");
            if (layer.stale) |stale| {
                if (stale) try w.writeAll("  stale");
            } else try w.writeAll("  tip unavailable");
            try w.writeByte('\n');
        }
        try printFooter(out, state.base_branch.name.bytes, current, width, view.layers.len);
        for (view.layers) |layer| if (layer.stale orelse false) {
            try w.writeAll("\n  stale layers have commits above their recorded boundary;\n  stakrr restack replays what sits above them\n");
            break;
        };
    }
    for (view.issues) |issue| try w.print("issue: {s}: {s}\n", .{ issue.ref_name, switch (issue.kind) {
        .missing_branch => "branch missing; tip unavailable",
        .symbolic_ref => "symbolic ref; direct ref required",
        .invalid_ancestry => "anchor is not an ancestor of work",
        .merge_history => "merge commits in stack history",
        .invalid_boundary => "recorded boundary is outside declared linear order",
        .pending_publication => "ref publication pending; run stakrr continue",
        .invalid_manifest => "invalid manifest; inspect before resetting",
        .unsupported_manifest => "unsupported manifest version",
    } });
}

/// Every stack, marking the one this invocation resolves to.
pub fn printStacks(out: Terminal, overview: registry.Overview, current: ?[]const u8) !void {
    const w = out.writer;
    if (overview.legacy) try term.styled(out, .warn, "v0.2 single-stack state found; run 'stakrr migrate'\n", .{});
    if (overview.stacks.len == 0) return w.writeAll("no stacks (run 'stakrr init --base <branch>' on a work branch)\n");
    var width: usize = 0;
    for (overview.stacks) |summary| width = @max(width, summary.name.len + 3);
    for (overview.stacks) |summary| {
        const selected = if (current) |name| std.mem.eql(u8, name, summary.name) else false;
        try w.writeAll("  ");
        try term.styled(out, if (selected) .accent else .dim, "{s}", .{if (selected) "▸" else " "});
        try w.print(" {s}", .{summary.name});
        try w.splatByteAll(' ', width - summary.name.len);
        if (!summary.valid) {
            try term.styled(out, .warn, "invalid manifest", .{});
        } else {
            try term.styled(out, .dim, "on {s} · {d} {s}", .{ shortRef(summary.base.?), summary.layers.len, plural(summary.layers.len, "layer", "layers") });
        }
        if (summary.session) |phase| try term.styled(out, .warn, " · restack {s}", .{phase});
        if (summary.pending) try term.styled(out, .warn, " · publication pending", .{});
        for (summary.worktrees) |path| try term.styled(out, .dim, " · {s}", .{path});
        try w.writeByte('\n');
    }
}

pub fn printStacksJson(out: Terminal, overview: registry.Overview) !void {
    const Json = struct { version: u8 = 1, legacy_state: bool, stacks: []const registry.Summary };
    try out.writer.print("{f}\n", .{std.json.fmt(Json{ .legacy_state = overview.legacy, .stacks = overview.stacks }, .{})});
}

const JsonLayer = struct {
    name: ?[]const u8,
    branch: []const u8,
    boundary: []const u8,
    tip: ?[]const u8,
    commits: ?usize,
    stale: ?bool,
};
const JsonSession = struct {
    phase: []const u8,
    active: []const u8,
    destination: []const u8,
    workspace: []const u8,
    done: ?usize,
    total: ?usize,
    stopped: ?[]const u8,
};
const JsonIssue = struct { kind: []const u8, ref: []const u8 };
const JsonStatus = struct {
    version: u8 = 1,
    stack: []const u8,
    base: ?[]const u8,
    work: ?[]const u8,
    layer_prefix: ?[]const u8,
    anchor: ?[]const u8,
    base_oid: ?[]const u8,
    work_oid: ?[]const u8,
    base_moved: ?bool,
    unstacked_commits: ?usize,
    current: ?[]const u8,
    layers: []const JsonLayer,
    session: ?JsonSession,
    issues: []const JsonIssue,
};

/// Versioned machine-readable status. Unavailable values are null, never zero.
pub fn printStatusJson(
    out: Terminal,
    allocator: std.mem.Allocator,
    name: []const u8,
    view: ?stack.StackObservation,
    session: ?edit.Status,
    current: ?[]const u8,
) !void {
    const state: ?stack.StackState = if (view) |v| v.state else null;
    const observed: []const stack.StackObservation.ObservedLayer = if (view) |v| v.layers else &.{};
    const layers = try allocator.alloc(JsonLayer, observed.len);
    defer allocator.free(layers);
    for (observed, layers) |layer, *out_layer| out_layer.* = .{
        .name = if (state) |value| value.layerName(layer.branch) else null,
        .branch = layer.branch,
        .boundary = layer.recorded_boundary_oid,
        .tip = layer.branch_oid,
        .commits = layer.commits,
        .stale = layer.stale,
    };
    const raw_issues: []const stack.Issue = if (view) |v| v.issues else &.{};
    const issues = try allocator.alloc(JsonIssue, raw_issues.len);
    defer allocator.free(issues);
    for (raw_issues, issues) |issue, *out_issue| out_issue.* = .{ .kind = @tagName(issue.kind), .ref = issue.ref_name };
    const pending: ?JsonSession = if (session) |s| .{
        .phase = @tagName(s.phase),
        .active = s.branches[s.active],
        .destination = s.destination,
        .workspace = s.workspace,
        .done = if (s.progress) |p| p.done else null,
        .total = if (s.progress) |p| p.total else null,
        .stopped = if (s.stopped) |stop| stop.oid else null,
    } else null;
    try out.writer.print("{f}\n", .{std.json.fmt(JsonStatus{
        .stack = name,
        .base = if (state) |value| value.base_branch.name.bytes else null,
        .work = if (state) |value| value.work_branch.name.bytes else null,
        .layer_prefix = if (state) |value| value.layer_prefix else null,
        .anchor = if (state) |*value| value.anchor_oid.hex() else null,
        .base_oid = if (view) |v| v.base_oid else null,
        .work_oid = if (view) |v| v.work_oid else null,
        .base_moved = if (view) |v| v.base_moved else null,
        .unstacked_commits = if (view) |v| v.unstacked_commits else null,
        .current = current,
        .layers = layers,
        .session = pending,
        .issues = issues,
    }, .{})});
}
