const std = @import("std");
const build_options = @import("build_options");
const stakrr = @import("stakrr");
const Git = stakrr.git.Git;
const Diagnostics = stakrr.git.Diagnostics;
const stack = stakrr.stack;
const edit = stakrr.edit;
const fix = stakrr.fix;
const registry = stakrr.registry;
const migrate = stakrr.migrate;
const term = @import("term.zig");
const Terminal = term.Terminal;
const cli = @import("cli.zig");
const Command = cli.Command;
const render = @import("render.zig");
const shortRef = render.shortRef;
const plural = render.plural;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);

    const env = init.environ_map;

    const invocation = cli.parse(allocator, args) catch |err| fail(init.io, env, err, null, null);
    const command = invocation.command;

    var stdout_buffer: [4096]u8 = undefined;
    const stdout_file = std.Io.File.stdout();
    var stdout_writer = stdout_file.writer(init.io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    const out: Terminal = .{
        .writer = stdout,
        .mode = try term.detect(init.io, stdout_file, env),
    };

    var diagnostics: Diagnostics = .{};
    var cache: stakrr.git.Cache = .{ .allocator = allocator };
    const fallback = env.get("STAKRR_STACK");
    const git = Git{
        .allocator = allocator,
        .io = init.io,
        .diagnostics = &diagnostics,
        .stack = invocation.stack,
        .stack_fallback = if (fallback) |name| if (name.len != 0) name else null else null,
        .cache = &cache,
    };

    // Completion output is best effort and never reports errors.
    if (command == .complete) {
        complete(&git, out, command.complete) catch {};
        stdout.flush() catch {};
        return;
    }

    runCommand(&git, out, command) catch |err| {
        stdout.flush() catch {};
        // best effort: a failed diagnosis still reports the original error
        if (err == error.ReplayConflict or err == error.WorkspaceCleanupPending or err == error.WorkspaceChanged or err == error.IgnoredFilesPresent) {
            if (edit.readStatus(&git) catch null) |view| {
                var status = view;
                defer status.deinit();
                var buf: [2048]u8 = undefined;
                var writer = std.Io.File.stderr().writer(init.io, &buf);
                writer.interface.print("workspace: {s}\n", .{status.workspace}) catch {};
                writer.interface.flush() catch {};
            }
        }
        if (err == error.AmbiguousStack or err == error.NoStack) printCandidates(&git, init.io);
        const drift = if (err == error.EditStateChanged) edit.findDrift(&git) catch null else null;
        fail(init.io, env, err, &diagnostics, drift);
    };
    try stdout.flush();
}

fn runCommand(
    git: *const Git,
    out: Terminal,
    command: Command,
) !void {
    const stdout = out.writer;
    switch (command) {
        .help => try render.printHelp(out),
        .version => try stdout.print("stakrr {s}\n", .{build_options.version}),
        .init => |options| {
            try stack.initStackWith(git, .{ .base = options.base, .prefix = options.prefix });
            try stdout.writeAll("stack initialized on ");
            try term.styled(out, .accent, "{s}", .{options.base});
            try stdout.writeByte('\n');
        },
        .complete => unreachable,
        .stacks => |options| {
            var overview = try registry.overview(git);
            defer overview.deinit();
            if (options.json) return render.printStacksJson(out, overview);
            var current = registry.resolve(git) catch null;
            defer if (current) |*refs| refs.deinit(git.allocator);
            try render.printStacks(out, overview, if (current) |refs| refs.name else null);
        },
        .migrate => {
            var result = try migrate.migrate(git);
            defer result.deinit();
            if (result.stack) |name| {
                try stdout.writeAll("migrated v0.2 stack state to ");
                try term.styled(out, .accent, "{s}", .{name});
                try stdout.writeByte('\n');
            } else try stdout.writeAll("no v0.2 stack state to migrate\n");
            if (result.legacy_refs.len != 0) {
                try term.styled(out, .warn, "v0.1 refs remain; stakrr never deletes them:\n", .{});
                for (result.legacy_refs) |name| try stdout.print("  {s}\n", .{name});
                try stdout.writeAll("after preserving anything you need: git update-ref -d <ref>\n");
            }
        },
        .status => |options| {
            // resolve once; both views validate the repository before HEAD is read
            try git.ensureWorkTree();
            var refs = try registry.resolve(git);
            defer refs.deinit(git.allocator);
            if (options.json) return statusJson(git, out, &refs);
            if (edit.readStatusOf(git, &refs) catch |err| switch (err) {
                error.RefTransactionPending => null,
                error.InvalidEditSession => blk: {
                    try stdout.writeAll("issue: edit session: invalid progress; preserve workspace files before stakrr quit\n");
                    break :blk null;
                },
                else => return err,
            }) |view| {
                var status = view;
                defer status.deinit();
                const current = try git.head();
                defer if (current) |ref| git.allocator.free(ref);
                return render.printEditStatus(out, status, current);
            }
            var snapshot = try stack.observeStack(git, &refs);
            defer snapshot.deinit();
            const current = try git.head();
            defer if (current) |ref| git.allocator.free(ref);
            try render.printStatus(out, snapshot, current);
        },
        .undo => return error.Unimplemented,
        .go => |name| {
            try stack.go(git, name);
            const current = try git.head();
            defer if (current) |ref| git.allocator.free(ref);
            try stdout.writeAll("switched to ");
            try term.styled(out, .accent, "{s}", .{shortRef(current orelse name)});
            try stdout.writeByte('\n');
        },
        .log => {
            var log = try edit.readLog(git);
            defer log.deinit();
            try render.printLog(out, log);
        },
        .edit => |request| {
            const previous_status = edit.readStatus(git) catch null;
            var saved_status = previous_status;
            defer if (saved_status) |*status| status.deinit();
            const destination = if (previous_status) |status| try git.allocator.dupe(u8, status.destination) else try git.head();
            defer if (destination) |name| git.allocator.free(name);
            const recovered = edit.runWithRecovery(git, request) catch |err| switch (err) {
                error.NothingToRestack => return stdout.writeAll("nothing to restack\n"),
                else => return err,
            };
            if (recovered) return stdout.writeAll("interrupted operation completed\n");
            const oplog = if (previous_status) |status| try std.fmt.allocPrint(git.allocator, stakrr.layout.oplogs_prefix ++ "{s}", .{status.stack}) else "its operation log";
            if (request == .quit) {
                if (previous_status) |status| try stdout.print("preserved workspace: {s}\n", .{status.workspace});
                try stdout.writeAll("restack dropped; HEAD and branches left as they are\n" ++
                    "check the stack with 'stakrr status' (it may need 'stakrr reset')\n");
                try stdout.print("retained: stakrr log ({s})\n", .{oplog});
                return;
            }
            try stdout.print("restack {s}; returned to ", .{if (request == .abort) "aborted" else "completed"});
            try term.styled(out, .accent, "{s}", .{shortRef(destination orelse "original branch")});
            try stdout.writeByte('\n');
            if (request == .abort)
                try stdout.print("retained edits: stakrr log ({s})\n", .{oplog});
        },
        .fix => |options| {
            var result = try fix.fix(git, options);
            defer result.deinit(git.allocator);
            try stdout.writeAll("fixed ");
            try term.styled(out, .accent, "{s}", .{result.branch});
            try stdout.print("; replayed {d} {s}\n", .{ result.replayed, plural(result.replayed, "commit", "commits") });
        },
        .cut => |options| {
            const branch = try stack.cutLayer(git, options.name, options.at);
            defer git.allocator.free(branch);
            try stdout.writeAll("created layer: ");
            try term.styled(out, .accent, "{s}", .{shortRef(branch)});
            try stdout.writeByte('\n');
        },
        .reset => |options| {
            const result = try stack.reset(git, options);
            try stdout.writeAll("stack reset\n");
            if (result.deleted_layers != 0)
                try stdout.print("deleted {d} layer {s}\n", .{
                    result.deleted_layers,
                    plural(result.deleted_layers, "branch", "branches"),
                });
            if (result.kept_layers != 0) {
                try term.styled(out, .warn, "kept {d} layer {s}", .{
                    result.kept_layers,
                    plural(result.kept_layers, "branch", "branches"),
                });
                try stdout.writeAll(
                    "; remove them or run 'stakrr reset --delete-layers' before cutting the same names again\n",
                );
            }
        },
        .navigate => |direction| {
            if (!try stack.navigate(git, direction)) try stdout.writeAll(switch (direction) {
                .up => "already at top\n",
                .down => "already at base\n",
            });
        },
    }
}

/// `status --json`: the observed stack and any pending restack, combined.
fn statusJson(git: *const Git, out: Terminal, refs: *const stakrr.layout.StackRefs) !void {
    var session = edit.readStatusOf(git, refs) catch |err| switch (err) {
        error.RefTransactionPending, error.InvalidEditSession => null,
        else => return err,
    };
    defer if (session) |*status| status.deinit();
    var view: ?stack.StackObservation = stack.observeStack(git, refs) catch |err| switch (err) {
        error.NotInitialized => if (session == null) return err else null,
        else => return err,
    };
    defer if (view) |*observation| observation.deinit();
    const current = try git.head();
    defer if (current) |ref| git.allocator.free(ref);
    try render.printStatusJson(out, git.allocator, refs.name, view, session, current);
}

/// Shell completion candidates, one per line: cut names or stack names.
fn complete(git: *const Git, out: Terminal, target: cli.Completion) !void {
    switch (target) {
        .stacks => {
            // Names alone: no manifest needs decoding.
            var listed = try git.listDirectRefs(stakrr.layout.stacks_prefix);
            defer listed.deinit(git.allocator);
            for (listed.refs) |ref| try out.writer.print("{s}\n", .{ref.name.bytes[stakrr.layout.stacks_prefix.len..]});
        },
        .cuts => {
            var refs = try registry.resolve(git);
            defer refs.deinit(git.allocator);
            var loaded = try stakrr.state_store.load(git, &refs);
            defer git.allocator.free(loaded.oid);
            defer loaded.state.deinit();
            const state = loaded.state.value;
            for (state.layers) |layer| if (state.layerName(layer.branch.name.bytes)) |name| try out.writer.print("{s}\n", .{name});
        },
    }
}

/// After an ambiguous or missing stack, list the stacks `--stack` accepts:
/// those built on the current branch when several are, else every stack.
fn printCandidates(git: *const Git, io: std.Io) void {
    var stacks = registry.index(git) catch return;
    defer stacks.deinit();
    if (stacks.entries.len == 0) return;
    const head = git.currentBranchAlloc() catch null;
    defer if (head) |ref| git.allocator.free(ref);
    var based = stacks.basedOn(head orelse "");
    var probe = based;
    const several = probe.next() != null and probe.next() != null;
    var buf: [2048]u8 = undefined;
    var writer = std.Io.File.stderr().writer(io, &buf);
    const w = &writer.interface;
    if (several) {
        w.writeAll("stacks on this branch:\n") catch {};
        while (based.next()) |entry| w.print("  stakrr --stack {s} ...\n", .{entry.name}) catch {};
    } else {
        w.writeAll("stacks in this repository:\n") catch {};
        for (stacks.entries) |entry| w.print("  stakrr --stack {s} ...\n", .{entry.name}) catch {};
    }
    w.flush() catch {};
}

/// report a failure on stderr and exit; never returns an error from main,
/// which would make Zig print the error name and a trace as well
fn fail(
    io: std.Io,
    env: *const std.process.Environ.Map,
    err: anyerror,
    diagnostics: ?*const Diagnostics,
    drift: ?edit.Drift,
) noreturn {
    var buffer: [2048]u8 = undefined;
    const stderr_file = std.Io.File.stderr();
    var stderr_writer = stderr_file.writer(io, &buffer);
    const stderr = &stderr_writer.interface;
    const errout: Terminal = .{
        .writer = stderr,
        .mode = term.detect(io, stderr_file, env) catch .no_color,
    };

    term.styled(errout, .err, "error:", .{}) catch {};
    if (userError(err)) |message| {
        stderr.print(" {s}\n", .{message}) catch {};
    } else {
        stderr.print(" unexpected failure ({s})\n", .{@errorName(err)}) catch {};
    }

    if (err == error.GitFailed or err == error.SymbolicRef or err == error.RefTransactionChanged or err == error.MutationInProgress) {
        if (diagnostics) |diag| {
            if (diag.len != 0) {
                term.styled(errout, .dim, "git:", .{}) catch {};
                stderr.print(" {s}\n", .{diag.stderr()}) catch {};
            }
        }
    }

    if (drift) |found| render.printDriftHints(errout, found) catch {};

    stderr.flush() catch {};

    std.process.exit(exitCode(err));
}

/// 1 generic failure, 2 usage, 3 replay conflict pending, 4 tree not clean enough
/// to proceed, 5 refs or HEAD moved outside stakrr
fn exitCode(err: anyerror) u8 {
    return switch (err) {
        error.InvalidArguments, error.UnknownCommand => 2,
        error.ReplayConflict => 3,
        error.DirtyWorkTree, error.IgnoredFilesPresent, error.GitOperationInProgress => 4,
        error.EditStateChanged, error.RefTransactionChanged => 5,
        else => 1,
    };
}

fn userError(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.MutationInProgress => "another stakrr mutation is running",
        error.NoStack => "no stack found here; switch to a stack's branch or pass --stack <name>",
        error.AmbiguousStack => "more than one stack matches this checkout; pass --stack <name>",
        error.LegacyStateFound => "found single-stack state from stakrr v0.2; run 'stakrr migrate' first",
        error.InvalidStackName => "invalid stack name (a stack is named by its work branch)",
        error.BranchExists => "a branch with that name already exists or conflicts with one",
        error.BranchInOtherStack => "that branch belongs to another stack",
        error.StackNameConflict => "this branch name conflicts with another stack's branches",
        error.LayerIsOtherBase => "a layer is another stack's base; keep the layers or reset that stack first",
        error.InvalidLayerPrefix => "invalid layer prefix (check --prefix or stakrr.prefix)",
        error.NothingToMigrate => "nothing to migrate",
        error.MigrationTargetExists => "the stack already has state; inspect refs/stakrr/stacks before migrating",
        error.MigrationStackMismatch => "--stack names a different work branch than the v0.2 state; omit it",
        error.MigrationNeedsStack => "cannot tell which work branch the v0.2 state belongs to; pass --stack <work-branch>",
        error.EditInProgress => "a restack is pending " ++
            "(finish with 'stakrr continue' or 'stakrr abort')",
        error.BranchOccupied => "a required branch is checked out in another worktree",
        error.BranchCheckedOut => "a required branch is checked out in this worktree",
        error.DirtyWorkTree => "preserve uncommitted changes before proceeding",
        error.IgnoredFilesPresent => "preserve and remove ignored files from the replay workspace before continuing",
        error.GitOperationInProgress => "finish the active Git operation before proceeding",
        error.NoEditSession => "no restack is pending",
        error.UnknownCut => "cut not found (use its short name)",
        error.StaleLayers => "a layer has commits that are not restacked yet (run 'stakrr restack')",
        error.NothingToRestack => "no layer has new commits to restack",
        error.MultipleStaleLayers => "more than one layer has new commits; " ++
            "restack handles one at a time, so reset the others to their recorded boundary",
        error.WrongEditWorktree => "this edit session belongs to another worktree",
        error.InvalidEditSession => "invalid edit checkpoint; " ++
            "leave it with 'stakrr quit', which retains it in the operation log",
        error.EditStateChanged => "Git refs or HEAD changed outside the edit workflow; " ++
            "restore them, or keep them and leave with 'stakrr quit'",
        error.ReplayConflict => "replay conflict: resolve files, git add them, then run 'stakrr continue'; " ++
            "preserve uncommitted work before 'stakrr abort'",
        error.Unimplemented => "unimplemented",
        error.NoLayers => "no layers yet (run 'stakrr cut <name>')",
        error.NothingStaged => "nothing staged (stage changes with 'git add' first)",
        error.FixConflict => "the staged changes conflict with the layer or a later commit; " ++
            "nothing was changed (resolve by hand with 'stakrr go <cut>')",
        error.FixDiverged => "replaying the staged changes would not reproduce your index; nothing was changed",
        error.InvalidEditedHistory => "edited cut must contain linear commits above its previous boundary",
        error.InvalidArguments => "invalid arguments (run 'stakrr help')",
        error.UnknownCommand => "unknown command (run 'stakrr help')",
        error.NotInitialized => "stack not initialized (run 'stakrr init --base <branch>')",
        error.AlreadyInitialized => "stack already initialized (run 'stakrr reset' to start over)",
        error.InitStackMismatch => "init adopts the current branch; switch to the --stack branch first",
        error.BaseEqualsWork => "base and work branches must differ",
        error.ReservedBranchNamespace => "base or work branch blocks the layer prefix (pick another --prefix)",
        error.BaseNotFound => "base branch not found (it must be a local branch)",
        error.BaseNotAncestor => "base is not an ancestor of work",
        error.MergeCommitsUnsupported => "merge commits in the stack are unsupported",
        error.InvalidManifest => "invalid stack manifest; inspect it (stakrr stacks) before resetting",
        error.UnsupportedManifestVersion => "unsupported stack manifest version",
        error.InvalidStack, error.InvalidLayerBoundary => "stack refs are inconsistent with the rolling branch " ++
            "(run 'stakrr reset' to start over)",
        error.NotOnWorkBranch => "this command must run on the rolling work branch",
        error.InvalidLayerName => "invalid layer name",
        error.LayerExists => "a layer with that name already exists or conflicts with one",
        error.LayerCheckedOut => "cannot delete layers while a layer branch is checked out",
        error.EmptyCut => "no new commits since previous layer",
        error.InvalidCutBoundary, error.CutOutsideWork => "revision is outside the next unstacked segment",
        error.GitFailed => "git command failed",
        error.GitTerminated => "git was terminated by a signal",
        error.InvalidRefName => "invalid Git branch name",
        error.SymbolicRef => "managed branches and internal refs must be direct refs; replace the symbolic ref with a direct ref before retrying",
        error.InvalidOid => "invalid Git object id",
        error.NotGitRepository => "not inside a Git repository",
        error.NotWorkingTree => "not inside a Git working tree",
        error.DetachedHead => "detached HEAD is unsupported",
        error.WorkspaceChanged => "replay workspace ownership or checkout changed; inspect the workspace shown by stakrr status",
        error.WorkspaceCleanupPending => "replay is retained; preserve unexpected workspace files shown by stakrr status, then continue for cleanup",
        error.InvalidGitConfig => "Git configuration requires a single nonempty value without line breaks",
        error.InvalidGitOutput => "unexpected output from git",
        error.UnsupportedGitVersion => "fix requires Git 2.40 or newer (merge-tree --merge-base)",
        error.UnsupportedRefStorage => "stack ref discovery requires Git's files ref storage (loose or packed refs)",
        error.InvalidRefTransaction => "invalid interrupted ref transaction; inspect it (stakrr status) before retrying",
        error.RefTransactionPending => "ref publication is pending (run 'stakrr continue')",
        error.RefTransactionChanged => "interrupted ref transaction has unexpected refs; " ++
            "restore its recorded values before retrying (git show <intent ref from stakrr status>:transaction.json)",
        error.StreamTooLong => "git output exceeded the size limit",
        error.FileNotFound => "git executable not found on PATH",
        error.OutOfMemory => "out of memory",
        error.NotOnStackBranch => "current branch is outside the configured stack",
        else => null,
    };
}

const testing = std.testing;

test {
    _ = term;
    _ = cli;
    _ = render;
}

test "exit codes distinguish usage, conflict, dirty tree and drift" {
    try testing.expectEqual(@as(u8, 2), exitCode(error.InvalidArguments));
    try testing.expectEqual(@as(u8, 3), exitCode(error.ReplayConflict));
    try testing.expectEqual(@as(u8, 4), exitCode(error.DirtyWorkTree));
    try testing.expectEqual(@as(u8, 5), exitCode(error.EditStateChanged));
    try testing.expectEqual(@as(u8, 1), exitCode(error.GitFailed));
}

test "every domain error has a user message" {
    inline for (@typeInfo(stack.Error || edit.Error || fix.Error || migrate.Error).error_set.error_names.?) |name| {
        try testing.expect(userError(@field(anyerror, name)) != null);
    }
}
