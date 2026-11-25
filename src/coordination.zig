//! Coordination shared by every stakrr mutation, including linked worktrees.
const std = @import("std");
const builtin = @import("builtin");
const Git = @import("git.zig").Git;

pub const Error = error{
    MutationInProgress,
    EditInProgress,
    BranchOccupied,
    BranchCheckedOut,
    LayerCheckedOut,
    DirtyWorkTree,
    IgnoredFilesPresent,
    GitOperationInProgress,
};

/// Repository-wide lock: shared by stack mutations, exclusive for repository-level ones.
pub const repo_lock = "stakrr.lock";

/// default wait for a held lock, in milliseconds (`stakrr.lockTimeout`)
pub const default_lock_timeout_ms: u32 = 10_000;

/// Keep the inode: unlinking an advisory lock would allow two owners.
/// Internal primitive; Mutation owns the locks and performs recovery.
/// `name` is relative to the common Git directory. A held incompatible lock
/// is retried until `stakrr.lockTimeout` milliseconds pass; 0 fails at once.
/// An exclusive holder records `holder` (its stack, or "repository") with its
/// pid and git dir, so a waiter that times out can say who holds the lock.
pub fn acquireLock(git: *const Git, name: []const u8, mode: std.Io.File.Lock, holder: []const u8) !std.Io.File {
    const common = try git.path(&.{ "rev-parse", "--path-format=absolute", "--git-common-dir" });
    defer git.allocator.free(common);
    const path = try std.fs.path.join(git.allocator, &.{ common, name });
    defer git.allocator.free(path);
    if (std.fs.path.dirname(name)) |dir| {
        const parent = try std.fs.path.join(git.allocator, &.{ common, dir });
        defer git.allocator.free(parent);
        try std.Io.Dir.cwd().createDirPath(git.io, parent);
    }
    const timeout = try lockTimeout(git);
    const file = try std.Io.Dir.cwd().createFile(git.io, path, .{ .truncate = false });
    errdefer file.close(git.io);
    const start = std.Io.Clock.awake.now(git.io);
    while (!try file.tryLock(git.io, mode)) {
        const elapsed = start.durationTo(std.Io.Clock.awake.now(git.io)).toMilliseconds();
        if (elapsed >= timeout) {
            reportHolder(git, file);
            return error.MutationInProgress;
        }
        try git.io.sleep(.fromMilliseconds(@min(50, timeout - elapsed)), .awake);
    }
    if (mode == .exclusive) try recordHolder(git, file, holder);
    return file;
}

fn recordHolder(git: *const Git, file: std.Io.File, holder: []const u8) !void {
    const dir = try git.path(&.{ "rev-parse", "--absolute-git-dir" });
    defer git.allocator.free(dir);
    const info = try std.fmt.allocPrint(git.allocator, "pid {d}, {s}, git dir {s}", .{ pid(), holder, dir });
    defer git.allocator.free(info);
    try file.setLength(git.io, 0);
    try file.writePositionalAll(git.io, info, 0);
}

/// Best effort: the text is the last exclusive holder's, and may be stale
/// when the current holders are shared.
fn reportHolder(git: *const Git, file: std.Io.File) void {
    const diag = git.diagnostics orelse return;
    var buf: [512]u8 = undefined;
    const n = file.readPositionalAll(git.io, &buf, 0) catch return;
    if (n == 0 or std.mem.indexOfAny(u8, buf[0..n], "\r\n\x00") != null) return;
    var text: [600]u8 = undefined;
    diag.record(std.fmt.bufPrint(&text, "lock held by {s}", .{buf[0..n]}) catch return);
}

fn pid() i64 {
    return if (builtin.os.tag == .linux) std.os.linux.getpid() else std.c.getpid();
}

/// Per-stack lock path. Hashing keeps arbitrary branch names out of file paths.
pub fn stackLockName(allocator: std.mem.Allocator, stack_name: []const u8) ![]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(stack_name, &digest, .{});
    return std.fmt.allocPrint(allocator, "stakrr-locks/{s}.lock", .{&std.fmt.bytesToHex(digest, .lower)});
}

fn lockTimeout(git: *const Git) !i64 {
    const raw = (try git.configGetEffective("stakrr.lockTimeout")) orelse return default_lock_timeout_ms;
    defer git.allocator.free(raw);
    return std.fmt.parseInt(u32, raw, 10) catch error.InvalidGitConfig;
}

/// One `git worktree list` entry. Strings borrow the caller's allocation.
pub const Checkout = struct { path: []const u8, branch: ?[]const u8 = null, bare: bool = false };

/// Every worktree of the repository, main first, parsed from porcelain -z output.
/// Allocated with the caller's allocator; intended for command arenas.
pub fn listCheckouts(git: *const Git) ![]Checkout {
    const raw = try git.outputRaw(&.{ "worktree", "list", "--porcelain", "-z" });
    var checkouts: std.ArrayList(Checkout) = .empty;
    var fields = std.mem.splitScalar(u8, raw, 0);
    while (fields.next()) |field| {
        if (std.mem.startsWith(u8, field, "worktree ")) {
            try checkouts.append(git.allocator, .{ .path = field[9..] });
        } else if (checkouts.items.len != 0) {
            const last = &checkouts.items[checkouts.items.len - 1];
            if (std.mem.startsWith(u8, field, "branch ")) last.branch = field[7..];
            if (std.mem.eql(u8, field, "bare")) last.bare = true;
        }
    }
    return checkouts.toOwnedSlice(git.allocator);
}

/// A clean working tree with no Git operation in progress.
pub fn requireQuiescent(git: *const Git) !void {
    try requireClean(git);
    try requireNoGitOperation(git, .{});
}

pub fn requireClean(git: *const Git) !void {
    const status = try git.outputRaw(&.{ "status", "--porcelain=v1", "-z", "--untracked-files=all" });
    defer git.allocator.free(status);
    if (status.len != 0) return error.DirtyWorkTree;
}

/// Worktree porcelain -z keeps paths containing spaces/newlines unambiguous.
/// Only the caller's actual worktree is exempt; even forced duplicate checkouts
/// in another worktree are rejected.
pub fn requireAvailable(git: *const Git, refs: []const []const u8) !void {
    return requireAvailability(git, refs, true);
}

/// Deleting a branch must also refuse its checkout in the caller's worktree.
pub fn requireDeletable(git: *const Git, refs: []const []const u8) !void {
    return requireAvailability(git, refs, false);
}

pub fn requireUnoccupied(git: *const Git, refs: []const []const u8) !void {
    return requireAvailability(git, refs, false) catch |err| switch (err) {
        error.LayerCheckedOut => error.BranchCheckedOut,
        else => err,
    };
}

fn requireAvailability(git: *const Git, refs: []const []const u8, allow_current: bool) !void {
    const result = try git.run(&.{ "rev-parse", "--show-toplevel" });
    defer git.freeResult(result);
    const here: ?[]const u8 = switch (result.term) {
        .exited => |code| switch (code) {
            0 => if (result.stdout.len != 0 and result.stdout[result.stdout.len - 1] == '\n')
                result.stdout[0 .. result.stdout.len - 1]
            else
                return error.InvalidGitOutput,
            128 => null, // bare repository, or invocation inside its Git directory
            else => return error.GitFailed,
        },
        else => return error.GitTerminated,
    };
    const worktrees = try git.outputRaw(&.{ "worktree", "list", "--porcelain", "-z" });
    defer git.allocator.free(worktrees);
    var fields = std.mem.splitScalar(u8, worktrees, 0);
    var own = false;
    var first = true;
    while (fields.next()) |field| {
        if (std.mem.startsWith(u8, field, "worktree ")) {
            own = if (here) |root| std.mem.eql(u8, root, field[9..]) else false;
            // Git lists main first, but a separate Git directory can make its
            // displayed path differ from the actual working tree root.
            if (first and !own and here != null) {
                const private = try git.path(&.{ "rev-parse", "--absolute-git-dir" });
                defer git.allocator.free(private);
                const common = try git.path(&.{ "rev-parse", "--path-format=absolute", "--git-common-dir" });
                defer git.allocator.free(common);
                own = std.mem.eql(u8, private, common);
            }
            first = false;
        } else if ((!own or !allow_current) and std.mem.startsWith(u8, field, "branch ")) {
            for (refs) |ref| {
                if (std.mem.eql(u8, ref, field[7..]))
                    return if (own) error.LayerCheckedOut else error.BranchOccupied;
            }
        }
    }
}

pub const OperationOptions = struct {
    /// the caller owns and validates a stopped cherry-pick
    allow_cherry_pick: bool = false,
};

pub fn requireNoGitOperation(git: *const Git, options: OperationOptions) !void {
    if (!options.allow_cherry_pick) {
        if (try git.cherryPickHead() != null) {
            return error.GitOperationInProgress;
        }
    }
    for ([_][]const u8{ "MERGE_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer" }) |name| {
        const path = try git.path(&.{ "rev-parse", "--git-path", name });
        defer git.allocator.free(path);
        const dir = git.cwd orelse std.Io.Dir.cwd();
        dir.access(git.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return error.GitOperationInProgress;
    }
}
