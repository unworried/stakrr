//! Persisted ref names and format versions.
const std = @import("std");
const types = @import("git_types.zig");

pub const branch_prefix = "refs/heads/";

/// every ref stakrr owns lives under this namespace
pub const namespace = "refs/stakrr/";

/// One manifest commit per stack, named by the stack's work branch.
pub const stacks_prefix = namespace ++ "stacks/";

/// Commit journal of a stack's active edit session.
pub const sessions_prefix = namespace ++ "sessions/";

/// Completed operation records and retained execution checkpoints, per stack.
pub const oplogs_prefix = namespace ++ "oplogs/";

/// Write-ahead intent retained until every ref in a stack's transaction is published.
pub const transactions_prefix = namespace ++ "transactions/";

/// Repository-wide write-ahead intent, used by repository-level writes such as
/// migration. Same name and format as the single-stack v0.2 intent.
pub const transaction_ref = namespace ++ "transaction";

/// layer branch prefix used when neither `init --prefix` nor `stakrr.prefix` is set
pub const default_layer_prefix = "stakrr/";

pub const checkpoint_version: u8 = 1;
pub const transaction_version: u8 = 1;

/// Single-stack refs from earlier releases. Only `migrate` reads them.
pub const legacy = struct {
    /// v0.2 manifest, edit session and operation log
    pub const state_ref = namespace ++ "state";
    pub const session_ref = namespace ++ "edit";
    pub const oplog_ref = namespace ++ "oplog";
    pub const v2_refs = [_][]const u8{ state_ref, session_ref, oplog_ref };
    /// v0.1 refs, reported with cleanup commands but never touched
    pub const v1_refs = [_][]const u8{ namespace ++ "anchor", namespace ++ "tip" };
    pub const v1_prefixes = [_][]const u8{ namespace ++ "layers/", namespace ++ "recovery/" };
};

/// Ref names owned by one stack. A stack is identified by its work branch's
/// short name, so stack names clash exactly where branch names would.
pub const StackRefs = struct {
    /// short work branch name, e.g. `jack/feature`
    name: []const u8,
    /// `refs/heads/<name>`
    work: []const u8,
    manifest: []const u8,
    session: []const u8,
    oplog: []const u8,
    transaction: []const u8,

    /// Validates `name` as a local branch name; the caller frees with deinit.
    pub fn init(allocator: std.mem.Allocator, name: []const u8) !StackRefs {
        const work = try std.fmt.allocPrint(allocator, branch_prefix ++ "{s}", .{name});
        errdefer allocator.free(work);
        _ = try types.BranchRef.init(work);
        const manifest = try join(allocator, stacks_prefix, name);
        errdefer allocator.free(manifest);
        const session = try join(allocator, sessions_prefix, name);
        errdefer allocator.free(session);
        const oplog = try join(allocator, oplogs_prefix, name);
        errdefer allocator.free(oplog);
        const transaction = try join(allocator, transactions_prefix, name);
        return .{
            .name = work[branch_prefix.len..],
            .work = work,
            .manifest = manifest,
            .session = session,
            .oplog = oplog,
            .transaction = transaction,
        };
    }

    /// The stack whose work branch is `branch` (a full `refs/heads/` name).
    pub fn forBranch(allocator: std.mem.Allocator, branch: []const u8) !StackRefs {
        if (!std.mem.startsWith(u8, branch, branch_prefix)) return error.InvalidRefName;
        return init(allocator, branch[branch_prefix.len..]);
    }

    pub fn deinit(self: *StackRefs, allocator: std.mem.Allocator) void {
        for ([_][]const u8{ self.work, self.manifest, self.session, self.oplog, self.transaction }) |bytes|
            allocator.free(bytes);
        self.* = undefined;
    }

    fn join(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
        const bytes = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, name });
        errdefer allocator.free(bytes);
        _ = try types.RefName.init(bytes);
        return bytes;
    }
};

/// `refs/heads/x` → `x`; other refs are returned unchanged
pub fn shortBranch(ref_name: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, ref_name, branch_prefix))
        ref_name[branch_prefix.len..]
    else
        ref_name;
}

const testing = std.testing;

test "shortBranch strips only the branch prefix" {
    try testing.expectEqualStrings("main", shortBranch("refs/heads/main"));
    try testing.expectEqualStrings("stakrr/p1", shortBranch("refs/heads/stakrr/p1"));
    try testing.expectEqualStrings("refs/stakrr/stacks/work", shortBranch("refs/stakrr/stacks/work"));
}

test "stack refs are named by the work branch" {
    var refs = try StackRefs.init(testing.allocator, "jack/feature");
    defer refs.deinit(testing.allocator);
    try testing.expectEqualStrings("jack/feature", refs.name);
    try testing.expectEqualStrings("refs/heads/jack/feature", refs.work);
    try testing.expectEqualStrings("refs/stakrr/stacks/jack/feature", refs.manifest);
    try testing.expectEqualStrings("refs/stakrr/sessions/jack/feature", refs.session);
    try testing.expectEqualStrings("refs/stakrr/oplogs/jack/feature", refs.oplog);
    try testing.expectEqualStrings("refs/stakrr/transactions/jack/feature", refs.transaction);
    for ([_][]const u8{ "", "-x", "a..b", "a.lock", "a b", "a/", "x\n" }) |bad|
        try testing.expectError(error.InvalidRefName, StackRefs.init(testing.allocator, bad));
}
