//! Several stacks in one repository: one per linked worktree, each named by
//! its work branch, with exclusive branch ownership and independent sessions.
const std = @import("std");
const testing = std.testing;
const stakrr = @import("stakrr");
const stack = stakrr.stack;
const edit = stakrr.edit;
const registry = stakrr.registry;
const Git = stakrr.git.Git;
const Repo = @import("support/repo.zig").Repo;
const fixture = @import("support/edit_fixture.zig");
const cli = @import("support/cli.zig");
const stack_refs = @import("support/stack_refs.zig");

/// A second worktree at .git/<path> on a new branch from main. The caller
/// closes the returned Git's cwd.
fn worktree(repo: *const Repo, path: []const u8, branch: []const u8) !Git {
    const metadata_path = try std.fmt.allocPrint(testing.allocator, ".git/{s}", .{path});
    defer testing.allocator.free(metadata_path);
    try repo.exec(&.{ "worktree", "add", "-q", "-b", branch, metadata_path, "main" });
    var git = repo.git;
    git.cwd = try repo.tmp.dir.openDir(testing.io, metadata_path, .{});
    return git;
}

fn commit(git: *const Git, message: []const u8) !void {
    try git.exec(&.{ "commit", "-q", "--allow-empty", "-m", message });
}

/// Stack `other` in its own worktree, with one layer cut under `prefix`:
/// `models`, or `other-models` beside the fixture's default prefix.
fn secondStack(repo: *const Repo, prefix: []const u8) !Git {
    const other = try worktree(repo, "other", "other");
    try commit(&other, "other layer");
    try stack.initStackWith(&other, .{ .base = "main", .prefix = prefix });
    try stack.cut(&other, if (std.mem.eql(u8, prefix, "stakrr/")) "other-models" else "models", null);
    try commit(&other, "other rolling");
    return other;
}

fn expectLayers(git: *const Git, expected: []const []const u8) !void {
    var snapshot = try stack.inspect(git);
    defer snapshot.deinit();
    try testing.expectEqual(expected.len, snapshot.layers.len);
    for (snapshot.layers, expected) |layer, name| try testing.expectEqualStrings(name, layer.ref_name);
}

test "worktrees keep independent stacks with the same cut names under different prefixes" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const other = try secondStack(&repo, "jack/");
    defer other.cwd.?.close(testing.io);

    try expectLayers(&repo.git, &.{ "refs/heads/stakrr/models", "refs/heads/stakrr/api" });
    try expectLayers(&other, &.{"refs/heads/jack/models"});
    try testing.expect(try repo.hasRef(stack_refs.manifest));
    try testing.expect(try repo.hasRef("refs/stakrr/stacks/other"));

    var view = try stack.observe(&other);
    defer view.deinit();
    try testing.expectEqualStrings("other", view.stack);
    try testing.expectEqualStrings("jack/", view.state.?.layer_prefix);
    try testing.expectEqual(@as(usize, 0), view.issues.len);

    var overview = try registry.overview(&repo.git);
    defer overview.deinit();
    try testing.expectEqual(@as(usize, 2), overview.stacks.len);
    try testing.expectEqualStrings("other", overview.stacks[0].name);
    try testing.expectEqualStrings("work", overview.stacks[1].name);
    for (overview.stacks) |summary| {
        try testing.expect(summary.valid);
        try testing.expectEqual(@as(usize, 1), summary.worktrees.len);
        try testing.expect(summary.session == null);
    }
    try testing.expect(std.mem.endsWith(u8, overview.stacks[0].worktrees[0], "other"));
}

test "a pending restack blocks only its own stack, and other stacks' cuts are not drift" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.conflictSetup(&repo);
    // the same default prefix as the paused stack
    const other = try secondStack(&repo, "stakrr/");
    defer other.cwd.?.close(testing.io);
    try testing.expectError(error.ReplayConflict, edit.run(&repo.git, .restack));
    var workspace = try fixture.workspace(&repo);
    defer workspace.tmp.dir.close(testing.io);

    try testing.expectError(error.EditInProgress, stack.cut(&repo.git, "new", null));
    try commit(&other, "more other work");
    try stack.cut(&other, "second", null);
    try testing.expect(try stack.navigate(&other, .down));
    try testing.expect(try stack.navigate(&other, .up));
    try expectLayers(&other, &.{ "refs/heads/stakrr/other-models", "refs/heads/stakrr/second" });

    try workspace.exec(&.{ "checkout", "--ours", "shared" });
    try workspace.exec(&.{ "add", "shared" });
    try edit.run(&repo.git, .continue_edit);
    try fixture.validConflict(&repo);
    try fixture.noSession(&repo);
    _ = try stack.reset(&other, .{ .delete_layers = true });
    try fixture.validConflict(&repo);
}

test "an interrupted fix in one stack does not block another" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const other = try secondStack(&repo, "jack/");
    defer other.cwd.?.close(testing.io);
    try repo.write("model", "fixed\n");
    try repo.exec(&.{ "add", "model" });
    try cli.installFaultShim(&repo);
    try repo.env.put("STAKRR_TEST_PARTIAL_LABEL", "stakrr: fix");
    const stopped = try cli.run(&repo, &.{ "fix", "models", "-m", "fix" });
    defer stopped.deinit();
    try stopped.expectKilled();
    _ = repo.env.swapRemove("STAKRR_TEST_PARTIAL_LABEL");
    try testing.expect(try repo.hasRef(stack_refs.transaction));

    var view = try stack.observe(&other);
    defer view.deinit();
    try testing.expectEqual(@as(usize, 0), view.issues.len);
    try commit(&other, "independent");
    try stack.cut(&other, "api", null);
    try testing.expect(try repo.hasRef(stack_refs.transaction));

    try cli.expectSuccess(&repo, &.{"continue"});
    try repo.expectNoRef(stack_refs.transaction);
    try fixture.valid(&repo);
}

test "branch ownership is exclusive across stacks" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const other = try secondStack(&repo, "jack/");
    defer other.cwd.?.close(testing.io);

    // a layer name another stack already owns, through a shared prefix
    const third = try worktree(&repo, "third", "third");
    defer third.cwd.?.close(testing.io);
    try commit(&third, "third layer");
    try stack.initStackWith(&third, .{ .base = "main", .prefix = "stakrr/" });
    try testing.expectError(error.BranchInOtherStack, stack.cut(&third, "models", null));
    try testing.expectError(error.BranchInOtherStack, stack.cut(&third, "models/child", null));
    try stack.cut(&third, "own", null);

    // another stack's layer cannot become a work branch
    try third.exec(&.{ "switch", "-q", "--detach" });
    try third.exec(&.{ "switch", "-q", "jack/models" });
    try testing.expectError(error.BranchInOtherStack, stack.initStack(&third, "main"));

    // a stale manifest still claims its name against Git's D/F rule
    try third.exec(&.{ "switch", "-q", "-c", "jack/a", "main" });
    try commit(&third, "a");
    try stack.initStack(&third, "main");
    try third.exec(&.{ "switch", "-q", "--detach" });
    try repo.exec(&.{ "branch", "-D", "jack/a" });
    try third.exec(&.{ "switch", "-q", "-c", "jack/a/b", "main" });
    try commit(&third, "b");
    try testing.expectError(error.StackNameConflict, stack.initStack(&third, "main"));
}

test "a corrupt manifest leaves other stacks usable" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const other = try secondStack(&repo, "jack/");
    defer other.cwd.?.close(testing.io);
    const blob = try repo.git.writeBlob("corrupt");
    defer testing.allocator.free(blob);
    try repo.exec(&.{ "update-ref", "refs/stakrr/stacks/other", blob });
    try commit(&repo.git, "more work");
    try stack.cut(&repo.git, "more", null);
    try testing.expectError(error.InvalidManifest, stack.inspect(&other));
    var overview = try registry.overview(&repo.git);
    defer overview.deinit();
    try testing.expect(!overview.stacks[0].valid);
    try testing.expect(overview.stacks[1].valid);
}

test "the stack resolves from layers, a lone base, workspaces, --stack and the fallback" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const plain = try worktree(&repo, "plain", "plain");
    defer plain.cwd.?.close(testing.io);
    try plain.exec(&.{ "switch", "-q", "main" });

    // the base of exactly one stack, and a layer branch
    try expectLayers(&plain, &.{ "refs/heads/stakrr/models", "refs/heads/stakrr/api" });
    try plain.exec(&.{ "switch", "-q", "stakrr/models" });
    try expectLayers(&plain, &.{ "refs/heads/stakrr/models", "refs/heads/stakrr/api" });
    try plain.exec(&.{ "switch", "-q", "main" });

    const other = try secondStack(&repo, "jack/");
    defer other.cwd.?.close(testing.io);
    try testing.expectError(error.AmbiguousStack, stack.inspect(&plain));
    var named = plain;
    named.stack = "other";
    try expectLayers(&named, &.{"refs/heads/jack/models"});
    named.stack = "-bad";
    try testing.expectError(error.InvalidStackName, stack.inspect(&named));
    named.stack = "missing";
    try testing.expectError(error.NotInitialized, stack.inspect(&named));

    // the fallback applies only when nothing else resolves
    var fallback = other;
    fallback.stack_fallback = "work";
    try expectLayers(&fallback, &.{"refs/heads/jack/models"});
    fallback = plain;
    fallback.stack_fallback = "work";
    try testing.expectError(error.AmbiguousStack, stack.inspect(&fallback));
    try plain.exec(&.{ "switch", "-q", "--detach" });
    try testing.expectError(error.AmbiguousStack, stack.inspect(&plain));
    try expectLayers(&fallback, &.{ "refs/heads/stakrr/models", "refs/heads/stakrr/api" });
}

test "cli: an ambiguous stack lists only the stacks on the current branch" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const other = try secondStack(&repo, "jack/");
    defer other.cwd.?.close(testing.io);
    try repo.exec(&.{ "branch", "dev", "main" });
    const third = try worktree(&repo, "third", "third");
    defer third.cwd.?.close(testing.io);
    try commit(&third, "third layer");
    try stack.initStack(&third, "dev");
    const plain = try worktree(&repo, "plain", "plain");
    defer plain.cwd.?.close(testing.io);
    try plain.exec(&.{ "switch", "-q", "main" });

    const status = try cli.runAt(&repo, &.{"status"}, plain.cwd.?);
    defer status.deinit();
    try testing.expectEqual(@as(?u8, 1), status.code);
    try testing.expect(std.mem.indexOf(u8, status.stderr, "stakrr --stack work ...") != null);
    try testing.expect(std.mem.indexOf(u8, status.stderr, "stakrr --stack other ...") != null);
    try testing.expect(std.mem.indexOf(u8, status.stderr, "--stack third") == null);
}

test "a replay workspace resolves to its session's stack" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.conflictSetup(&repo);
    const other = try secondStack(&repo, "jack/");
    defer other.cwd.?.close(testing.io);
    try testing.expectError(error.ReplayConflict, edit.run(&repo.git, .restack));
    var workspace = try fixture.workspace(&repo);
    defer workspace.tmp.dir.close(testing.io);
    var status = (try edit.readStatus(&workspace.git)).?;
    defer status.deinit();
    try testing.expectEqualStrings("work", status.stack);
    try workspace.exec(&.{ "checkout", "--ours", "shared" });
    try workspace.exec(&.{ "add", "shared" });
    try edit.run(&workspace.git, .continue_edit);
    try fixture.validConflict(&repo);
}

test "layer prefixes come from init or stakrr.prefix and are fixed per stack" {
    var repo = try Repo.init();
    defer repo.deinit();
    testing.allocator.free(try repo.commit("base"));
    try repo.exec(&.{ "switch", "-q", "-c", "jack/feature" });
    try repo.exec(&.{ "config", "stakrr.prefix", "jack/" });
    try stack.initStack(&repo.git, "main");
    testing.allocator.free(try repo.commit("api"));
    const branch = try stack.cutLayer(&repo.git, "api", null);
    defer testing.allocator.free(branch);
    try testing.expectEqualStrings("refs/heads/jack/api", branch);

    // a later config change does not move existing stacks
    try repo.exec(&.{ "config", "stakrr.prefix", "other/" });
    testing.allocator.free(try repo.commit("ui"));
    try stack.cut(&repo.git, "ui", null);
    try testing.expect(try repo.hasRef("refs/heads/jack/ui"));
    try repo.write("api-file", "fixed\n");
    try repo.exec(&.{ "add", "api-file" });
    var fixed = try stakrr.fix.fix(&repo.git, .{ .layer = "api", .how = .{ .message = "fix api" } });
    defer fixed.deinit(testing.allocator);
    try testing.expectEqualStrings("api", fixed.layer);
    try testing.expectEqualStrings("jack/api", fixed.branch);
    try stack.go(&repo.git, "api");
    try repo.expectOutput(&.{ "symbolic-ref", "HEAD" }, "refs/heads/jack/api");
    try stack.go(&repo.git, "jack/ui");
    try repo.expectOutput(&.{ "symbolic-ref", "HEAD" }, "refs/heads/jack/ui");
}

test "init refuses base or work branches that block the layer prefix" {
    var repo = try Repo.init();
    defer repo.deinit();
    testing.allocator.free(try repo.commit("base"));
    try repo.exec(&.{ "switch", "-q", "-c", "stakrr" });
    try testing.expectError(error.ReservedBranchNamespace, stack.initStack(&repo.git, "main"));
    try repo.expectNoRef("refs/stakrr/stacks/stakrr");
    try repo.exec(&.{ "switch", "-q", "-c", "work" });
    try testing.expectError(error.ReservedBranchNamespace, stack.initStackWith(&repo.git, .{ .base = "main", .prefix = "main/" }));
    try testing.expectError(error.ReservedBranchNamespace, stack.initStackWith(&repo.git, .{ .base = "main", .prefix = "work/nested/" }));
    // a prefix without a slash, or a work branch inside the namespace, is fine
    try stack.initStackWith(&repo.git, .{ .base = "main", .prefix = "main-" });
}

test "init refuses a --stack other than the current branch" {
    var repo = try Repo.init();
    defer repo.deinit();
    testing.allocator.free(try repo.initWork());
    var selected = repo.git;
    selected.stack = "feature";
    try testing.expectError(error.InitStackMismatch, stack.initStack(&selected, "main"));
    try repo.expectNoRef(stack_refs.manifest);
    selected.stack = "work";
    try stack.initStack(&selected, "main");
}

test "an empty prefix cuts bare names and invalid prefixes write nothing" {
    var repo = try Repo.init();
    defer repo.deinit();
    testing.allocator.free(try repo.initWork());
    for ([_][]const u8{ "a..b", "x.lock/", "a b", ".x", "/" }) |prefix| {
        try testing.expectError(error.InvalidLayerPrefix, stack.initStackWith(&repo.git, .{ .base = "main", .prefix = prefix }));
        try repo.expectNoRef(stack_refs.manifest);
    }
    try stack.initStackWith(&repo.git, .{ .base = "main", .prefix = "" });
    testing.allocator.free(try repo.commit("models"));
    try stack.cut(&repo.git, "models", null);
    try testing.expect(try repo.hasRef("refs/heads/models"));
    testing.allocator.free(try repo.commit("work again"));
    // the work branch itself is not a cut name
    try testing.expectError(error.LayerExists, stack.cut(&repo.git, "work", null));
    try testing.expectError(error.LayerExists, stack.cut(&repo.git, "main", null));
}

test "stack locks exclude only their stack; the repository lock excludes all" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const other = try secondStack(&repo, "jack/");
    defer other.cwd.?.close(testing.io);
    try repo.exec(&.{ "config", "stakrr.lockTimeout", "0" });
    const common = try repo.git.output(&.{ "rev-parse", "--path-format=absolute", "--git-common-dir" });
    defer testing.allocator.free(common);
    {
        const name = try stakrr.coordination.stackLockName(testing.allocator, "work");
        defer testing.allocator.free(name);
        const path = try std.fs.path.join(testing.allocator, &.{ common, name });
        defer testing.allocator.free(path);
        const guard = try std.Io.Dir.cwd().createFile(testing.io, path, .{ .truncate = false, .lock = .exclusive });
        defer guard.close(testing.io);
        try testing.expectError(error.MutationInProgress, stack.navigate(&repo.git, .down));
        try commit(&other, "while work is locked");
        try stack.cut(&other, "api", null);
    }
    {
        const path = try std.fs.path.join(testing.allocator, &.{ common, "stakrr.lock" });
        defer testing.allocator.free(path);
        const guard = try std.Io.Dir.cwd().createFile(testing.io, path, .{ .truncate = false, .lock = .exclusive });
        defer guard.close(testing.io);
        try testing.expectError(error.MutationInProgress, stack.navigate(&repo.git, .down));
        try testing.expectError(error.MutationInProgress, stack.navigate(&other, .down));
    }
    try testing.expect(try stack.navigate(&other, .down));
}

fn releaseLater(io: std.Io, file: std.Io.File, ms: i64) !void {
    try io.sleep(.fromMilliseconds(ms), .awake);
    file.close(io);
}

test "a stack lock released within stakrr.lockTimeout lets the command wait and succeed" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    try repo.exec(&.{ "config", "stakrr.lockTimeout", "5000" });
    const common = try repo.git.output(&.{ "rev-parse", "--path-format=absolute", "--git-common-dir" });
    defer testing.allocator.free(common);
    const name = try stakrr.coordination.stackLockName(testing.allocator, "work");
    defer testing.allocator.free(name);
    const path = try std.fs.path.join(testing.allocator, &.{ common, name });
    defer testing.allocator.free(path);
    const guard = try std.Io.Dir.cwd().createFile(testing.io, path, .{ .truncate = false, .lock = .exclusive });
    var release = try testing.io.concurrent(releaseLater, .{ testing.io, guard, 300 });
    defer release.cancel(testing.io) catch {};
    try testing.expect(try stack.navigate(&repo.git, .down));
    try release.await(testing.io);
}

test "cli: stacks and status print parseable json and --stack selects a stack" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const other = try secondStack(&repo, "jack/");
    defer other.cwd.?.close(testing.io);

    const listed = try cli.run(&repo, &.{ "stacks", "--json" });
    defer listed.deinit();
    try testing.expectEqual(@as(?u8, 0), listed.code);
    var stacks = try std.json.parseFromSlice(std.json.Value, testing.allocator, listed.stdout, .{});
    defer stacks.deinit();
    try testing.expectEqual(@as(i64, 1), stacks.value.object.get("version").?.integer);
    try testing.expectEqual(@as(usize, 2), stacks.value.object.get("stacks").?.array.items.len);

    const text = try cli.run(&repo, &.{"stacks"});
    defer text.deinit();
    try testing.expectEqual(@as(?u8, 0), text.code);
    try testing.expect(std.mem.indexOf(u8, text.stdout, "▸ work") != null);

    const status = try cli.run(&repo, &.{ "--stack", "other", "status", "--json" });
    defer status.deinit();
    try testing.expectEqual(@as(?u8, 0), status.code);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, status.stdout, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try testing.expectEqualStrings("other", object.get("stack").?.string);
    try testing.expectEqualStrings("jack/", object.get("layer_prefix").?.string);
    const layers = object.get("layers").?.array.items;
    try testing.expectEqual(@as(usize, 1), layers.len);
    try testing.expectEqualStrings("models", layers[0].object.get("name").?.string);
    try testing.expectEqual(@as(i64, 1), layers[0].object.get("commits").?.integer);
    try testing.expect(object.get("session").? == .null);

    const cut = try cli.run(&repo, &.{ "cut", "--stack=other", "late" });
    defer cut.deinit();
    try testing.expectEqual(@as(?u8, 1), cut.code);
    try testing.expect(std.mem.indexOf(u8, cut.stderr, "rolling work branch") != null);

    const cuts = try cli.run(&repo, &.{ "__complete", "cuts" });
    defer cuts.deinit();
    try testing.expectEqualStrings("models\napi\n", cuts.stdout);
    const names = try cli.run(&repo, &.{ "__complete", "stacks" });
    defer names.deinit();
    try testing.expectEqualStrings("other\nwork\n", names.stdout);
}

test "cli: an ambiguous base lists the stacks to choose from" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const other = try secondStack(&repo, "jack/");
    defer other.cwd.?.close(testing.io);
    try repo.exec(&.{ "switch", "-q", "main" });
    const result = try cli.run(&repo, &.{"status"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "pass --stack <name>") != null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "stakrr --stack other") != null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "stakrr --stack work") != null);
    const outside = try cli.run(&repo, &.{ "__complete", "cuts" });
    defer outside.deinit();
    try testing.expectEqual(@as(?u8, 0), outside.code);
    try testing.expectEqualStrings("", outside.stdout);
}

test "a detached HEAD in a repository without stacks resolves to no stack" {
    var repo = try Repo.init();
    defer repo.deinit();
    testing.allocator.free(try repo.commit("base"));
    try repo.exec(&.{ "switch", "-q", "--detach" });
    try testing.expectError(error.NoStack, stack.inspect(&repo.git));
    try repo.exec(&.{ "switch", "-q", "main" });
    try testing.expectError(error.NotInitialized, stack.inspect(&repo.git));
}

/// A pending intent for stack `other` with one change to refs/heads/main.
/// A crafted intent of stack `other` that moves `branch` from `old` (null
/// creates it) to `new`.
fn pendingIntent(repo: *const Repo, branch: []const u8, old: ?[]const u8, new: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const git = repo.git.withAllocator(arena.allocator());
    const old_json = if (old) |oid| try std.fmt.allocPrint(git.allocator, "\"{s}\"", .{oid}) else "null";
    const json = try std.fmt.allocPrint(git.allocator, "{{\"changes\":[{{\"name\":\"{s}\",\"old\":{s},\"new\":\"{s}\"}}]}}", .{ branch, old_json, new });
    const tree = try git.writeTree(&.{.{ .name = "transaction.json", .oid = try git.writeBlob(json) }});
    try git.exec(&.{ "update-ref", "refs/stakrr/transactions/other", try git.commitTree(tree, &.{}, "intent") });
}

test "a pending intent claims only the branches it writes" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const main = (try repo.readRef("refs/heads/main")).?;
    defer testing.allocator.free(main);
    const base = try worktree(&repo, "base", "unused");
    defer base.cwd.?.close(testing.io);
    try base.exec(&.{ "switch", "-q", "main" });

    // verify-only, as when a write only requires `main` to stay put
    try pendingIntent(&repo, "refs/heads/main", main, main);
    var verified = try registry.resolve(&base);
    defer verified.deinit(testing.allocator);
    try testing.expectEqualStrings("work", verified.name);

    const other = try repo.commit("elsewhere");
    defer testing.allocator.free(other);
    try pendingIntent(&repo, "refs/heads/main", main, other);
    var written = try registry.resolve(&base);
    defer written.deinit(testing.allocator);
    try testing.expectEqualStrings("other", written.name);
}

test "cut refuses a branch another stack's pending intent creates" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const main = (try repo.readRef("refs/heads/main")).?;
    defer testing.allocator.free(main);
    try pendingIntent(&repo, "refs/heads/stakrr/ui", null, main);
    try testing.expectError(error.BranchInOtherStack, stack.cut(&repo.git, "ui", null));
    // a conflicting path is refused too
    try testing.expectError(error.BranchInOtherStack, stack.cut(&repo.git, "ui/more", null));
    try repo.expectNoRef("refs/heads/stakrr/ui");
}

test "stacks reports symbolic session and intent refs instead of failing" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const other = try secondStack(&repo, "jack/");
    defer other.cwd.?.close(testing.io);
    try repo.exec(&.{ "symbolic-ref", "refs/stakrr/sessions/other", "refs/heads/main" });
    try repo.exec(&.{ "symbolic-ref", "refs/stakrr/transactions/other", "refs/heads/main" });
    var overview = try registry.overview(&repo.git);
    defer overview.deinit();
    try testing.expectEqual(@as(usize, 2), overview.stacks.len);
    for (overview.stacks) |summary| {
        const broken = std.mem.eql(u8, summary.name, "other");
        try testing.expectEqual(broken, summary.pending);
        if (broken) try testing.expectEqualStrings("invalid", summary.session.?) else try testing.expect(summary.session == null);
    }
}

test "init and layer deletion wait for every other stack mutation" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    const other = try worktree(&repo, "other", "other");
    defer other.cwd.?.close(testing.io);
    try commit(&other, "other work");
    try repo.exec(&.{ "config", "stakrr.lockTimeout", "0" });
    const common = try repo.git.output(&.{ "rev-parse", "--path-format=absolute", "--git-common-dir" });
    defer testing.allocator.free(common);
    const path = try std.fs.path.join(testing.allocator, &.{ common, "stakrr.lock" });
    defer testing.allocator.free(path);
    {
        // a stack mutation in progress elsewhere holds the repository lock shared
        const guard = try std.Io.Dir.cwd().createFile(testing.io, path, .{ .truncate = false, .lock = .shared });
        defer guard.close(testing.io);
        try testing.expectError(error.MutationInProgress, stack.initStack(&other, "main"));
        try testing.expectError(error.MutationInProgress, stack.reset(&repo.git, .{ .delete_layers = true }));
        try testing.expect(try stack.navigate(&repo.git, .down));
    }
    try stack.initStack(&other, "main");
}
