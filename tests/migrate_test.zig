//! v0.2 kept one stack at fixed refs; `migrate` moves it under its work branch.
const std = @import("std");
const testing = std.testing;
const stakrr = @import("stakrr");
const stack = stakrr.stack;
const edit = stakrr.edit;
const layout = stakrr.layout;
const Repo = @import("support/repo.zig").Repo;
const fixture = @import("support/edit_fixture.zig");
const cli = @import("support/cli.zig");
const stack_refs = @import("support/stack_refs.zig");

/// Move the fixture stack's refs to their v0.2 names. `rewrite` also stores
/// the manifest as v0.2 wrote it, without `layer_prefix`.
fn toLegacy(repo: *const Repo, rewrite: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const git = repo.git.withAllocator(arena.allocator());
    var manifest = (try git.readDirectRefAlloc(try stakrr.git.RefName.init(stack_refs.manifest))).?;
    if (rewrite) {
        const raw = try git.outputRaw(&.{ "cat-file", "blob", try std.fmt.allocPrint(git.allocator, "{s}:stack.json", .{manifest}) });
        const legacy = try std.mem.replaceOwned(u8, git.allocator, raw, "\"layer_prefix\":\"stakrr/\",", "");
        try testing.expect(legacy.len < raw.len);
        const parents_line = try git.output(&.{ "show", "--no-patch", "--format=%P", manifest });
        var parents: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, parents_line, ' ');
        while (it.next()) |parent| try parents.append(git.allocator, parent);
        const tree = try git.writeTree(&.{.{ .name = "stack.json", .oid = try git.writeBlob(legacy) }});
        manifest = try git.commitTree(tree, parents.items, "stakrr: stack state");
    }
    for ([_]struct { from: []const u8, to: []const u8 }{
        .{ .from = stack_refs.session, .to = layout.legacy.session_ref },
        .{ .from = stack_refs.oplog, .to = layout.legacy.oplog_ref },
    }) |move| {
        const oid = (try git.readDirectRefAlloc(try stakrr.git.RefName.init(move.from))) orelse continue;
        try git.exec(&.{ "update-ref", move.to, oid });
        try git.exec(&.{ "update-ref", "-d", move.from, oid });
    }
    try git.exec(&.{ "update-ref", layout.legacy.state_ref, manifest });
    try git.exec(&.{ "update-ref", "-d", stack_refs.manifest });
}

test "v0.2 state blocks commands until migrate moves it under its work branch" {
    for ([_][]const u8{ "sha1", "sha256" }) |format| {
        var repo = try Repo.initOptions(.{ .object_format = format });
        defer repo.deinit();
        try fixture.setup(&repo);
        try repo.write("model", "fixed\n");
        try repo.exec(&.{ "add", "model" });
        var fixed = try stakrr.fix.fix(&repo.git, .{ .layer = "models", .how = .amend });
        fixed.deinit(testing.allocator);
        try toLegacy(&repo, true);

        try testing.expectError(error.LegacyStateFound, stack.observe(&repo.git));
        try testing.expectError(error.LegacyStateFound, stack.cut(&repo.git, "new", null));
        try testing.expectError(error.LegacyStateFound, stack.navigate(&repo.git, .down));
        const blocked = try cli.run(&repo, &.{"status"});
        defer blocked.deinit();
        try testing.expectEqual(@as(?u8, 1), blocked.code);
        try testing.expect(std.mem.indexOf(u8, blocked.stderr, "stakrr migrate") != null);

        const migrated = try cli.run(&repo, &.{"migrate"});
        defer migrated.deinit();
        try testing.expectEqual(@as(?u8, 0), migrated.code);
        try testing.expectEqualStrings("migrated v0.2 stack state to work\n", migrated.stdout);
        for ([_][]const u8{ layout.legacy.state_ref, layout.legacy.session_ref, layout.legacy.oplog_ref, layout.transaction_ref }) |name|
            try repo.expectNoRef(name);
        try testing.expect(try repo.hasRef(stack_refs.manifest));
        try testing.expect(try repo.hasRef(stack_refs.oplog));
        try fixture.valid(&repo);
        var log = try edit.readLog(&repo.git);
        defer log.deinit();
        try testing.expectEqual(@as(usize, 1), log.steps.len);

        try repo.exec(&.{ "reflog", "expire", "--expire=now", "--all" });
        try repo.exec(&.{ "gc", "--prune=now" });
        try repo.exec(&.{ "fsck", "--no-reflogs", "--full" });
        testing.allocator.free(try repo.commit("after migration"));
        try stack.cut(&repo.git, "after", null);
        try testing.expectError(error.NothingToMigrate, stakrr.migrate.migrate(&repo.git));
    }
}

test "an active v0.2 restack migrates in place and continues" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.conflictSetup(&repo);
    try testing.expectError(error.ReplayConflict, edit.run(&repo.git, .restack));
    try toLegacy(&repo, false);
    try testing.expectError(error.LegacyStateFound, edit.run(&repo.git, .continue_edit));
    var result = try stakrr.migrate.migrate(&repo.git);
    defer result.deinit();
    try testing.expectEqualStrings("work", result.stack.?);
    try testing.expect(try repo.hasRef(stack_refs.session));
    var workspace = try fixture.workspace(&repo);
    defer workspace.tmp.dir.close(testing.io);
    try workspace.exec(&.{ "checkout", "--ours", "shared" });
    try workspace.exec(&.{ "add", "shared" });
    try edit.run(&repo.git, .continue_edit);
    try fixture.validConflict(&repo);
    try fixture.noSession(&repo);
}

test "v0.1 refs are reported, never touched, and do not block commands" {
    var repo = try Repo.init();
    defer repo.deinit();
    const base = try repo.initWork();
    defer testing.allocator.free(base);
    for ([_][]const u8{ "refs/stakrr/anchor", "refs/stakrr/tip", "refs/stakrr/layers/a", "refs/stakrr/recovery/x/y" }) |name|
        try repo.exec(&.{ "update-ref", name, base });
    try stack.initStack(&repo.git, "main");
    var result = try stakrr.migrate.migrate(&repo.git);
    defer result.deinit();
    try testing.expect(result.stack == null);
    try testing.expectEqual(@as(usize, 4), result.legacy_refs.len);
    for ([_][]const u8{ "refs/stakrr/anchor", "refs/stakrr/tip", "refs/stakrr/layers/a", "refs/stakrr/recovery/x/y" }) |name|
        try repo.expectRef(name, base);

    const reported = try cli.run(&repo, &.{"migrate"});
    defer reported.deinit();
    try testing.expectEqual(@as(?u8, 0), reported.code);
    try testing.expect(std.mem.indexOf(u8, reported.stdout, "refs/stakrr/layers/a") != null);
    try testing.expect(std.mem.indexOf(u8, reported.stdout, "git update-ref -d") != null);
}

test "migrate reports nothing to do and names the stack of an oplog-only state" {
    var repo = try Repo.init();
    defer repo.deinit();
    try testing.expectError(error.NothingToMigrate, stakrr.migrate.migrate(&repo.git));
    try fixture.setup(&repo);
    _ = try stack.reset(&repo.git, .{});
    // after a v0.2 reset only the operation log remained
    const oplog = (try repo.readRef(stack_refs.oplog)).?;
    defer testing.allocator.free(oplog);
    try repo.exec(&.{ "update-ref", layout.legacy.oplog_ref, oplog });
    try repo.exec(&.{ "update-ref", "-d", stack_refs.oplog, oplog });
    // the leftover log alone still asks for migrate before a new stack
    try testing.expect(try stakrr.registry.hasLegacyState(&repo.git));
    try testing.expectError(error.LegacyStateFound, stack.initStack(&repo.git, "main"));
    var result = try stakrr.migrate.migrate(&repo.git);
    defer result.deinit();
    try testing.expectEqualStrings("work", result.stack.?);
    try repo.expectRef(stack_refs.oplog, oplog);
    try repo.expectNoRef(layout.legacy.oplog_ref);
    var log = try edit.readLog(&repo.git);
    defer log.deinit();
    try testing.expect(log.steps.len != 0);
}

test "migrate works from a bare mirror" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    try toLegacy(&repo, true);
    try repo.exec(&.{ "clone", "-q", "--mirror", ".", ".git/bare.git" });
    var bare = try repo.tmp.dir.openDir(testing.io, ".git/bare.git", .{});
    defer bare.close(testing.io);
    const migrated = try cli.runAt(&repo, &.{"migrate"}, bare);
    defer migrated.deinit();
    if (migrated.code != 0) std.debug.print("migrate: {s}\n", .{migrated.stderr});
    try testing.expectEqual(@as(?u8, 0), migrated.code);
    var git = repo.git;
    git.cwd = bare;
    try testing.expect(try git.readDirectRef(try stakrr.git.RefName.init(stack_refs.manifest)) != null);
    try testing.expect(try git.readDirectRef(try stakrr.git.RefName.init(layout.legacy.state_ref)) == null);
}

test "a migrate killed mid-publication is recovered before the next command" {
    for ([_][]const u8{ "0", "1" }) |count| {
        var repo = try Repo.init();
        defer repo.deinit();
        try fixture.setup(&repo);
        try toLegacy(&repo, true);
        try cli.installFaultShim(&repo);
        try repo.env.put("STAKRR_TEST_PARTIAL_LABEL", "stakrr: migrate");
        try repo.env.put("STAKRR_TEST_PARTIAL_WRITES", count);
        const stopped = try cli.run(&repo, &.{"migrate"});
        defer stopped.deinit();
        try stopped.expectKilled();
        _ = repo.env.swapRemove("STAKRR_TEST_PARTIAL_LABEL");
        try testing.expect(try repo.hasRef(stack_refs.repo_transaction));

        // Recovery runs first; whatever it leaves, migrate then completes.
        if (stakrr.migrate.migrate(&repo.git)) |result| {
            var moved = result;
            moved.deinit();
        } else |err| try testing.expectEqual(error.NothingToMigrate, err);
        try repo.expectNoRef(stack_refs.repo_transaction);
        try repo.expectNoRef(layout.legacy.state_ref);
        try testing.expect(try repo.hasRef(stack_refs.manifest));
        try fixture.valid(&repo);
    }
}

test "migrate trusts the v0.2 manifest over a disagreeing --stack" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    try toLegacy(&repo, true);
    var git = repo.git;
    git.stack = "elsewhere";
    try testing.expectError(error.MigrationStackMismatch, stakrr.migrate.migrate(&git));
    try testing.expect(try repo.hasRef(layout.legacy.state_ref));
    git.stack = "work";
    var result = try stakrr.migrate.migrate(&git);
    defer result.deinit();
    try testing.expectEqualStrings("work", result.stack.?);
}

test "migrate refuses a work branch that conflicts with another stack" {
    var repo = try Repo.init();
    defer repo.deinit();
    try fixture.setup(&repo);
    try toLegacy(&repo, true);
    // a stale manifest for `work/x` claims its name, which D/F-conflicts with `work`
    const manifest = (try repo.readRef(layout.legacy.state_ref)).?;
    defer testing.allocator.free(manifest);
    try repo.exec(&.{ "update-ref", "refs/stakrr/stacks/work/x", manifest });
    try testing.expectError(error.StackNameConflict, stakrr.migrate.migrate(&repo.git));
    try repo.expectRef(layout.legacy.state_ref, manifest);
}
