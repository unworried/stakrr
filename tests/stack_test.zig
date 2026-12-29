const std = @import("std");
const layout = @import("stakrr").layout;
const testing = std.testing;

const stack = @import("stakrr").stack;

const support = @import("support/repo.zig");
const Repo = support.Repo;
const Snapshot = @import("support/snapshot.zig").Snapshot;
const stack_refs = @import("support/stack_refs.zig");

fn addMerge(repo: *const Repo) !void {
    try repo.exec(&.{ "switch", "-q", "-c", "side", "main" });

    const side = try repo.commit("side change");
    defer testing.allocator.free(side);

    try repo.exec(&.{ "switch", "-q", "work" });

    const work = try repo.commit("work change");
    defer testing.allocator.free(work);

    // produce a merge commit without file conflicts
    try repo.exec(&.{
        "merge", "--no-ff",    "-s",   "ours",
        "-m",    "merge side", "side",
    });
}

fn expectNoState(repo: *const Repo) !void {
    try repo.expectNoRef(stack_refs.manifest);
}

test "inspect: rejects missing manifest" {
    var repo = try Repo.init();
    defer repo.deinit();

    try testing.expectError(
        error.NotInitialized,
        stack.inspect(&repo.git),
    );
}

test "inspect: loads initialized manifest" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.initStack();
    defer testing.allocator.free(base);

    var snapshot = try stack.inspect(&repo.git);
    defer snapshot.deinit();
    const config = snapshot.config;

    try testing.expectEqualStrings(
        "refs/heads/main",
        config.base_ref.name.bytes,
    );
    try testing.expectEqualStrings(
        "refs/heads/work",
        config.work_ref.name.bytes,
    );
    try testing.expectEqualStrings(
        base,
        config.anchor_oid,
    );
}

test "initStack accepts a full base ref" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.commit("base");
    defer testing.allocator.free(base);

    try repo.exec(&.{ "switch", "-q", "-c", "work" });
    try stack.initStack(&repo.git, "refs/heads/main");

    var snapshot = try stack.inspect(&repo.git);
    defer snapshot.deinit();
    const config = snapshot.config;

    try testing.expectEqualStrings("refs/heads/main", config.base_ref.name.bytes);
}

test "initStack refuses a base name rejected by config without changing repository state" {
    for ([_][]const u8{ "sha1", "sha256" }) |format| {
        var repo = try Repo.initOptions(.{ .object_format = format });
        defer repo.deinit();
        const base = try repo.initWork();
        defer testing.allocator.free(base);
        // Git permits this full ref, but it cannot be used as a stack branch.
        try repo.exec(&.{ "update-ref", "refs/heads/-base", base });
        try repo.write("user-file", "staged\n");
        try repo.exec(&.{ "add", "user-file" });
        try repo.write("user-file", "unstaged\n");

        var before = try Snapshot.capture(&repo);
        defer before.deinit();
        for ([_][]const u8{ "-base", "refs/heads/-base" }) |name| {
            try testing.expectError(error.InvalidRefName, stack.initStack(&repo.git, name));
            try before.expectUnchanged(&repo);
            try expectNoState(&repo);
            try repo.expectNoRef(stack_refs.transaction);
            try repo.expectFile("user-file", "unstaged\n");
        }
    }
}

test "initStack rejects a missing base" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.commit("base");
    defer testing.allocator.free(base);

    try repo.exec(&.{ "switch", "-q", "-c", "work" });

    try testing.expectError(
        error.BaseNotFound,
        stack.initStack(&repo.git, "origin/main"),
    );
    try expectNoState(&repo);
}

test "initStack refuses repeated initialization" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.initStack();
    defer testing.allocator.free(base);

    try testing.expectError(
        error.AlreadyInitialized,
        stack.initStack(&repo.git, "main"),
    );

    // failed initialization must leave state intact
    var snapshot = try stack.inspect(&repo.git);
    defer snapshot.deinit();
    const config = snapshot.config;

    try testing.expectEqualStrings(
        base,
        config.anchor_oid,
    );
}

test "initStack refuses to use work as base" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.commit("base");
    defer testing.allocator.free(base);

    try testing.expectError(
        error.BaseEqualsWork,
        stack.initStack(&repo.git, "main"),
    );
}

test "initStack refuses a non-ancestor base" {
    var repo = try Repo.init();
    defer repo.deinit();

    const a = try repo.commit("A");
    defer testing.allocator.free(a);

    try repo.exec(&.{ "switch", "-q", "-c", "work" });

    const b = try repo.commit("B");
    defer testing.allocator.free(b);

    try repo.exec(&.{ "switch", "-q", "main" });

    const c = try repo.commit("C");
    defer testing.allocator.free(c);

    try repo.exec(&.{ "switch", "-q", "work" });

    try testing.expectError(
        error.BaseNotAncestor,
        stack.initStack(&repo.git, "main"),
    );

    try expectNoState(&repo);
}

test "initStack rejects merge commits" {
    var repo = try Repo.init();
    defer repo.deinit();

    const a = try repo.commit("base");
    defer testing.allocator.free(a);

    try repo.exec(&.{ "switch", "-q", "-c", "work" });
    try addMerge(&repo);

    try testing.expectError(
        error.MergeCommitsUnsupported,
        stack.initStack(&repo.git, "main"),
    );

    try expectNoState(&repo);
}

test "inspect reports layers, depths and unstacked commits" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.initStack();
    defer testing.allocator.free(base);

    for ([_][]const u8{ "B", "C", "D", "E" }) |message| {
        const oid = try repo.commit(message);
        testing.allocator.free(oid);
    }

    try stack.cut(&repo.git, "p1", "HEAD~3");
    try stack.cut(&repo.git, "p2", "HEAD~1");

    var snapshot = try stack.inspect(&repo.git);
    defer snapshot.deinit();

    try testing.expectEqual(@as(usize, 2), snapshot.layers.len);
    try testing.expectEqual(@as(usize, 1), snapshot.layers[0].commits);
    try testing.expectEqual(@as(usize, 2), snapshot.layers[1].commits);
    try testing.expectEqual(@as(usize, 1), snapshot.unstacked_commits);
    try testing.expect(!snapshot.base_moved);
}

test "inspect rejects a merge committed after init" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.initStack();
    defer testing.allocator.free(base);

    try addMerge(&repo);

    try testing.expectError(
        error.MergeCommitsUnsupported,
        stack.inspect(&repo.git),
    );
}

test "inspect rejects a deleted layer (tip mismatch)" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.initStack();
    defer testing.allocator.free(base);

    const b = try repo.commit("B");
    defer testing.allocator.free(b);
    try stack.cut(&repo.git, "p1", null);

    const c = try repo.commit("C");
    defer testing.allocator.free(c);
    try stack.cut(&repo.git, "p2", null);

    try repo.exec(&.{ "branch", "-D", "stakrr/p2" });

    try testing.expectError(
        error.InvalidStack,
        stack.inspect(&repo.git),
    );
}

test "inspect ignores a branch under the layer prefix that the manifest does not list" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.initStack();
    defer testing.allocator.free(base);

    try repo.exec(&.{ "switch", "-q", "-c", "side", "main" });
    const side = try repo.commit("side");
    defer testing.allocator.free(side);
    try repo.exec(&.{ "branch", "stakrr/foreign", side });
    try repo.exec(&.{ "switch", "-q", "work" });

    var snapshot = try stack.inspect(&repo.git);
    defer snapshot.deinit();
    try testing.expectEqual(@as(usize, 0), snapshot.layers.len);
    // the prefix is not reserved, so cutting the same name is refused instead
    const b = try repo.commit("B");
    defer testing.allocator.free(b);
    try testing.expectError(error.BranchExists, stack.cut(&repo.git, "foreign", null));
    try testing.expectError(error.BranchExists, stack.cut(&repo.git, "foreign/child", null));
    try repo.expectRef("refs/heads/stakrr/foreign", side);
}

test "inspect rejects work rebased past the anchor" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.initStack();
    defer testing.allocator.free(base);

    const b = try repo.commit("B");
    defer testing.allocator.free(b);

    try repo.exec(&.{ "switch", "-q", "main" });
    try repo.exec(&.{ "commit", "-q", "--amend", "--allow-empty", "-m", "rewritten base" });
    try repo.exec(&.{ "switch", "-q", "work" });
    try repo.exec(&.{ "rebase", "-q", "--onto", "main", base });

    try testing.expectError(
        error.InvalidStack,
        stack.inspect(&repo.git),
    );
}

test "stacks work in SHA-256 repositories" {
    var repo = try Repo.initOptions(.{ .object_format = "sha256" });
    defer repo.deinit();

    const base = try repo.initStack();
    defer testing.allocator.free(base);
    try testing.expectEqual(@as(usize, 64), base.len);

    const b = try repo.commit("B");
    defer testing.allocator.free(b);

    try stack.cut(&repo.git, "p1", null);

    var snapshot = try stack.inspect(&repo.git);
    defer snapshot.deinit();

    try testing.expectEqual(@as(usize, 1), snapshot.layers.len);
    try testing.expectEqualStrings(b, snapshot.layers[0].oid);
}

test "navigate traverses layers in declared order and stops at the stack boundaries" {
    var repo = try Repo.init();
    defer repo.deinit();
    const base = try repo.initStack();
    defer testing.allocator.free(base);

    const first = try repo.commit("first");
    defer testing.allocator.free(first);
    try stack.cut(&repo.git, "z-first", null);
    const second = try repo.commit("second");
    defer testing.allocator.free(second);
    try stack.cut(&repo.git, "a-second", null);

    try testing.expect(!try stack.navigate(&repo.git, .up));
    for ([_][]const u8{ "refs/heads/stakrr/a-second", "refs/heads/stakrr/z-first", "refs/heads/main" }) |expected| {
        try testing.expect(try stack.navigate(&repo.git, .down));
        const current = try repo.git.currentBranchAlloc();
        defer testing.allocator.free(current);
        try testing.expectEqualStrings(expected, current);
    }
    try testing.expect(!try stack.navigate(&repo.git, .down));
    for ([_][]const u8{ "refs/heads/stakrr/z-first", "refs/heads/stakrr/a-second", "refs/heads/work" }) |expected| {
        try testing.expect(try stack.navigate(&repo.git, .up));
        const current = try repo.git.currentBranchAlloc();
        defer testing.allocator.free(current);
        try testing.expectEqualStrings(expected, current);
    }
}

test "navigate handles an empty stack and rejects branches outside it" {
    var repo = try Repo.init();
    defer repo.deinit();
    const base = try repo.initStack();
    defer testing.allocator.free(base);

    try testing.expect(try stack.navigate(&repo.git, .down));
    try testing.expect(!try stack.navigate(&repo.git, .down));
    try testing.expect(try stack.navigate(&repo.git, .up));
    try repo.exec(&.{ "switch", "-q", "-c", "outside" });
    try testing.expectError(error.NotOnStackBranch, stack.navigate(&repo.git, .up));
    try testing.expectError(error.NotOnStackBranch, stack.navigate(&repo.git, .down));
    try repo.exec(&.{ "switch", "-q", "--detach" });
    try testing.expectError(error.DetachedHead, stack.navigate(&repo.git, .up));
}

test "inspect reports a layer committed on past its recorded boundary as stale" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.initStack();
    defer testing.allocator.free(base);
    const b = try repo.commit("B");
    defer testing.allocator.free(b);
    try stack.cut(&repo.git, "p1", null);
    const c = try repo.commit("C");
    defer testing.allocator.free(c);

    try repo.exec(&.{ "switch", "-q", "stakrr/p1" });
    const extra = try repo.commit("extra");
    defer testing.allocator.free(extra);
    try repo.exec(&.{ "switch", "-q", "work" });

    var snapshot = try stack.inspect(&repo.git);
    defer snapshot.deinit();
    try testing.expectEqual(@as(usize, 1), snapshot.layers.len);
    try testing.expect(snapshot.layers[0].stale());
    try testing.expectEqualStrings(b, snapshot.layers[0].oid);
    try testing.expectEqualStrings(extra, snapshot.layers[0].branch_oid);
    try testing.expectEqual(@as(usize, 1), snapshot.unstacked_commits);
    try testing.expectError(error.StaleLayers, stack.cut(&repo.git, "p2", null));
}

test "go switches to a layer by its short name" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.initStack();
    defer testing.allocator.free(base);
    const b = try repo.commit("B");
    defer testing.allocator.free(b);
    try stack.cut(&repo.git, "p1", null);
    const c = try repo.commit("C");
    defer testing.allocator.free(c);

    try stack.go(&repo.git, "p1");
    try repo.expectOutput(&.{ "symbolic-ref", "HEAD" }, "refs/heads/stakrr/p1");
    try testing.expectError(error.UnknownCut, stack.go(&repo.git, "nope"));
}

test "inspect snapshots own independent storage across stack changes" {
    var repo = try Repo.init();
    defer repo.deinit();

    const base = try repo.initStack();
    defer testing.allocator.free(base);
    const first = try repo.commit("first");
    defer testing.allocator.free(first);
    try stack.cut(&repo.git, "first", null);

    var original = try stack.inspect(&repo.git);
    defer original.deinit();

    const second = try repo.commit("second");
    defer testing.allocator.free(second);
    try stack.cut(&repo.git, "second", null);
    {
        var updated = try stack.inspect(&repo.git);
        defer updated.deinit();
        try testing.expectEqual(@as(usize, 2), updated.layers.len);
        try testing.expectEqualStrings(second, updated.work_oid);
        _ = try stack.reset(&repo.git, .{ .delete_layers = true });
    }

    try testing.expectEqualStrings("refs/heads/main", original.config.base_ref.name.bytes);
    try testing.expectEqualStrings("refs/heads/work", original.config.work_ref.name.bytes);
    try testing.expectEqualStrings(base, original.config.anchor_oid);
    try testing.expectEqualStrings(first, original.work_oid);
    try testing.expectEqual(@as(usize, 1), original.layers.len);
    try testing.expectEqualStrings("refs/heads/stakrr/first", original.layers[0].ref_name);
    try testing.expectEqualStrings(first, original.layers[0].oid);
    try testing.expectEqual(@as(usize, 1), original.layers[0].commits);
    try testing.expectEqual(@as(usize, 0), original.unstacked_commits);
}
