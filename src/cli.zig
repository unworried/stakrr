//! command-line parsing. pure: no git, no output
const std = @import("std");
const stakrr = @import("stakrr");
const stack = stakrr.stack;
const edit = stakrr.edit;
const fix = stakrr.fix;

pub const Command = union(enum) {
    help,
    version,
    init: struct { base: []const u8, prefix: ?[]const u8 = null },
    status: Output,
    stacks: Output,
    migrate,
    complete: Completion,
    log,
    undo,
    cut: struct { name: []const u8, at: ?[]const u8 = null },
    reset: stack.ResetOptions,
    navigate: stack.Direction,
    go: []const u8,
    edit: edit.Request,
    fix: fix.Options,
};

pub const Output = struct { json: bool = false };

/// Hidden `__complete` targets for shell completion scripts.
pub const Completion = enum { cuts, stacks };

pub const ParseError = error{ InvalidArguments, UnknownCommand };

/// A command plus the global options that select what it acts on.
pub const Invocation = struct {
    /// `--stack <name>`, accepted anywhere after the program name
    stack: ?[]const u8 = null,
    command: Command,
};

/// Extract global options, then parse the command. A `-m` message is kept
/// verbatim, so `fix -m --stack` records the message "--stack".
pub fn parse(allocator: std.mem.Allocator, args: []const []const u8) (ParseError || error{OutOfMemory})!Invocation {
    var rest: std.ArrayList([]const u8) = .empty;
    defer rest.deinit(allocator);
    var selected: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (i != 0 and eql(arg, "-m") and i + 1 < args.len) {
            try rest.appendSlice(allocator, args[i .. i + 2]);
            i += 1;
        } else if (i != 0 and eql(arg, "--stack")) {
            i += 1;
            if (selected != null or i == args.len) return error.InvalidArguments;
            selected = try value(args[i]);
        } else if (i != 0 and std.mem.startsWith(u8, arg, "--stack=")) {
            if (selected != null) return error.InvalidArguments;
            selected = try value(arg["--stack=".len..]);
        } else try rest.append(allocator, arg);
    }
    return .{ .stack = selected, .command = try parseArgs(rest.items) };
}

pub fn parseArgs(args: []const []const u8) ParseError!Command {
    if (args.len < 2) return .help;

    const command = args[1];
    const rest = args[2..];

    if (eql(command, "help") or eql(command, "--help") or eql(command, "-h"))
        return .help;

    if (eql(command, "version") or eql(command, "--version")) {
        if (rest.len != 0) return error.InvalidArguments;
        return .version;
    }

    if (eql(command, "init")) {
        var base: ?[]const u8 = null;
        var prefix: ?[]const u8 = null;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (eql(arg, "--base") or eql(arg, "--prefix")) {
                i += 1;
                if (i == rest.len) return error.InvalidArguments;
                const slot = if (eql(arg, "--base")) &base else &prefix;
                if (slot.* != null) return error.InvalidArguments;
                slot.* = try value(rest[i]);
            } else if (std.mem.startsWith(u8, arg, "--base=")) {
                if (base != null) return error.InvalidArguments;
                base = try value(arg["--base=".len..]);
            } else if (std.mem.startsWith(u8, arg, "--prefix=")) {
                // `--prefix=` alone selects an empty prefix
                const text = arg["--prefix=".len..];
                if (prefix != null or (text.len != 0 and text[0] == '-')) return error.InvalidArguments;
                prefix = text;
            } else return error.InvalidArguments;
        }
        return .{ .init = .{ .base = base orelse return error.InvalidArguments, .prefix = prefix } };
    }

    if (eql(command, "stacks")) return .{ .stacks = try output(rest) };

    if (eql(command, "migrate")) {
        if (rest.len != 0) return error.InvalidArguments;
        return .migrate;
    }

    if (eql(command, "__complete")) {
        if (rest.len != 1) return error.InvalidArguments;
        return .{ .complete = std.meta.stringToEnum(Completion, rest[0]) orelse return error.InvalidArguments };
    }

    if (eql(command, "undo")) {
        if (rest.len != 0) return error.InvalidArguments;
        return .undo;
    }

    if (eql(command, "log")) {
        if (rest.len != 0) return error.InvalidArguments;
        return .log;
    }

    if (eql(command, "status")) return .{ .status = try output(rest) };

    if (eql(command, "cut")) {
        var name: ?[]const u8 = null;
        var at: ?[]const u8 = null;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (eql(arg, "--at")) {
                i += 1;
                if (at != null or i == rest.len) return error.InvalidArguments;
                at = try value(rest[i]);
            } else if (std.mem.startsWith(u8, arg, "--at=")) {
                if (at != null) return error.InvalidArguments;
                at = try value(arg["--at=".len..]);
            } else if (name == null) {
                name = try value(arg);
            } else {
                return error.InvalidArguments;
            }
        }
        return .{ .cut = .{
            .name = name orelse return error.InvalidArguments,
            .at = at,
        } };
    }

    if (eql(command, "fix")) {
        var layer: ?[]const u8 = null;
        var message: ?[]const u8 = null;
        var amend = false;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const arg = rest[i];
            if (eql(arg, "--amend")) {
                if (amend) return error.InvalidArguments;
                amend = true;
            } else if (eql(arg, "-m")) {
                i += 1;
                if (message != null or i == rest.len or rest[i].len == 0) return error.InvalidArguments;
                message = rest[i];
            } else if (layer == null) {
                layer = try value(arg);
            } else {
                return error.InvalidArguments;
            }
        }
        // exactly one way of recording the change
        if (amend == (message != null)) return error.InvalidArguments;
        return .{ .fix = .{
            .layer = layer,
            .how = if (message) |text| .{ .message = text } else .amend,
        } };
    }

    if (eql(command, "go")) {
        if (rest.len != 1) return error.InvalidArguments;
        return .{ .go = try value(rest[0]) };
    }

    inline for (.{
        .{ "restack", edit.Request.restack },
        .{ "continue", edit.Request.continue_edit },
        .{ "abort", edit.Request.abort },
        .{ "quit", edit.Request.quit },
    }) |entry| {
        if (eql(command, entry[0])) {
            if (rest.len != 0) return error.InvalidArguments;
            return .{ .edit = entry[1] };
        }
    }

    if (eql(command, "reset")) {
        if (rest.len == 0) return .{ .reset = .{} };
        if (rest.len == 1 and eql(rest[0], "--delete-layers"))
            return .{ .reset = .{ .delete_layers = true } };
        return error.InvalidArguments;
    }

    if (std.meta.stringToEnum(stack.Direction, command)) |direction| {
        if (rest.len != 0) return error.InvalidArguments;
        return .{ .navigate = direction };
    }

    return error.UnknownCommand;
}

/// `[--json]`
fn output(rest: []const []const u8) ParseError!Output {
    if (rest.len == 0) return .{};
    if (rest.len == 1 and eql(rest[0], "--json")) return .{ .json = true };
    return error.InvalidArguments;
}

/// option values and positionals must be non-empty and not look like flags
fn value(arg: []const u8) ParseError![]const u8 {
    if (arg.len == 0 or arg[0] == '-') return error.InvalidArguments;
    return arg;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const testing = std.testing;

test "parseArgs: help and version" {
    try testing.expectEqual(Command.help, try parseArgs(&.{"stakrr"}));
    try testing.expectEqual(Command.help, try parseArgs(&.{ "stakrr", "--help" }));
    try testing.expectEqual(Command.version, try parseArgs(&.{ "stakrr", "--version" }));
    try testing.expectError(error.UnknownCommand, parseArgs(&.{ "stakrr", "nope" }));
}

test "parseArgs: init" {
    const a = try parseArgs(&.{ "stakrr", "init", "--base", "main" });
    try testing.expectEqualStrings("main", a.init.base);
    try testing.expect(a.init.prefix == null);

    const b = try parseArgs(&.{ "stakrr", "init", "--base=main" });
    try testing.expectEqualStrings("main", b.init.base);

    const c = try parseArgs(&.{ "stakrr", "init", "--prefix", "jack/", "--base", "main" });
    try testing.expectEqualStrings("jack/", c.init.prefix.?);
    const d = try parseArgs(&.{ "stakrr", "init", "--base=main", "--prefix=" });
    try testing.expectEqualStrings("", d.init.prefix.?);

    for ([_][]const []const u8{
        &.{ "stakrr", "init" },
        &.{ "stakrr", "init", "--base", "--x" },
        &.{ "stakrr", "init", "--base=" },
        &.{ "stakrr", "init", "--prefix", "jack/" },
        &.{ "stakrr", "init", "--base", "main", "--prefix" },
        &.{ "stakrr", "init", "--base", "main", "--prefix=-x" },
        &.{ "stakrr", "init", "--base", "main", "--base", "dev" },
        &.{ "stakrr", "init", "--base", "main", "extra" },
    }) |args| try testing.expectError(error.InvalidArguments, parseArgs(args));
}

test "parse: --stack is global and keeps -m messages verbatim" {
    const a = try parse(testing.allocator, &.{ "stakrr", "--stack", "jack/feature", "status" });
    try testing.expectEqualStrings("jack/feature", a.stack.?);
    try testing.expect(!a.command.status.json);

    const b = try parse(testing.allocator, &.{ "stakrr", "cut", "api", "--stack=work", "--at", "HEAD~1" });
    try testing.expectEqualStrings("work", b.stack.?);
    try testing.expectEqualStrings("api", b.command.cut.name);
    try testing.expectEqualStrings("HEAD~1", b.command.cut.at.?);

    const c = try parse(testing.allocator, &.{ "stakrr", "fix", "-m", "--stack", "models" });
    try testing.expect(c.stack == null);
    try testing.expectEqualStrings("--stack", c.command.fix.how.message);
    try testing.expectEqualStrings("models", c.command.fix.layer.?);

    const d = try parse(testing.allocator, &.{ "stakrr", "status" });
    try testing.expect(d.stack == null);

    for ([_][]const []const u8{
        &.{ "stakrr", "status", "--stack" },
        &.{ "stakrr", "--stack", "-x", "status" },
        &.{ "stakrr", "--stack=", "status" },
        &.{ "stakrr", "--stack", "a", "--stack", "b", "status" },
    }) |args| try testing.expectError(error.InvalidArguments, parse(testing.allocator, args));
}

test "parseArgs: stacks, json output, migrate and completion" {
    try testing.expect((try parseArgs(&.{ "stakrr", "status", "--json" })).status.json);
    try testing.expect(!(try parseArgs(&.{ "stakrr", "stacks" })).stacks.json);
    try testing.expect((try parseArgs(&.{ "stakrr", "stacks", "--json" })).stacks.json);
    try testing.expectEqual(Command.migrate, try parseArgs(&.{ "stakrr", "migrate" }));
    try testing.expectEqual(Completion.cuts, (try parseArgs(&.{ "stakrr", "__complete", "cuts" })).complete);
    try testing.expectEqual(Completion.stacks, (try parseArgs(&.{ "stakrr", "__complete", "stacks" })).complete);
    for ([_][]const []const u8{
        &.{ "stakrr", "stacks", "--json", "x" },
        &.{ "stakrr", "migrate", "x" },
        &.{ "stakrr", "__complete" },
        &.{ "stakrr", "__complete", "files" },
    }) |args| try testing.expectError(error.InvalidArguments, parseArgs(args));
}

test "parseArgs: cut accepts --at in any position" {
    const a = try parseArgs(&.{ "stakrr", "cut", "p1" });
    try testing.expectEqualStrings("p1", a.cut.name);
    try testing.expect(a.cut.at == null);

    const b = try parseArgs(&.{ "stakrr", "cut", "--at", "HEAD~1", "p1" });
    try testing.expectEqualStrings("p1", b.cut.name);
    try testing.expectEqualStrings("HEAD~1", b.cut.at.?);

    const c = try parseArgs(&.{ "stakrr", "cut", "p1", "--at=HEAD~2" });
    try testing.expectEqualStrings("HEAD~2", c.cut.at.?);

    try testing.expectError(error.InvalidArguments, parseArgs(&.{ "stakrr", "cut" }));
    try testing.expectError(error.InvalidArguments, parseArgs(&.{ "stakrr", "cut", "p1", "p2" }));
    try testing.expectError(error.InvalidArguments, parseArgs(&.{ "stakrr", "cut", "p1", "--at" }));
    try testing.expectError(error.InvalidArguments, parseArgs(&.{ "stakrr", "cut", "--bad" }));
}

test "parseArgs: status and reset" {
    try testing.expect(!(try parseArgs(&.{ "stakrr", "status" })).status.json);
    try testing.expectError(error.InvalidArguments, parseArgs(&.{ "stakrr", "status", "x" }));

    try testing.expect(!(try parseArgs(&.{ "stakrr", "reset" })).reset.delete_layers);
    try testing.expect(
        (try parseArgs(&.{ "stakrr", "reset", "--delete-layers" })).reset.delete_layers,
    );
    try testing.expectError(error.InvalidArguments, parseArgs(&.{ "stakrr", "reset", "--force" }));
}

test "parseArgs: up and down" {
    try testing.expectEqual(stack.Direction.up, (try parseArgs(&.{ "stakrr", "up" })).navigate);
    try testing.expectEqual(stack.Direction.down, (try parseArgs(&.{ "stakrr", "down" })).navigate);
    try testing.expectError(error.InvalidArguments, parseArgs(&.{ "stakrr", "up", "2" }));
}

test "parseArgs: go and session verbs" {
    try testing.expectEqual(edit.Request.restack, (try parseArgs(&.{ "stakrr", "restack" })).edit);
    try testing.expectEqualStrings("models", (try parseArgs(&.{ "stakrr", "go", "models" })).go);
    try testing.expectEqual(
        edit.Request.continue_edit,
        (try parseArgs(&.{ "stakrr", "continue" })).edit,
    );
    try testing.expectEqual(edit.Request.abort, (try parseArgs(&.{ "stakrr", "abort" })).edit);
    try testing.expectEqual(edit.Request.quit, (try parseArgs(&.{ "stakrr", "quit" })).edit);
    for ([_][]const []const u8{
        &.{ "stakrr", "go" },
        &.{ "stakrr", "go", "models", "api" },
        &.{ "stakrr", "go", "--abort" },
        &.{ "stakrr", "abort", "now" },
        &.{ "stakrr", "restack", "models" },
    }) |args| try testing.expectError(error.InvalidArguments, parseArgs(args));
}

test "parseArgs: fix needs a layer-optional message or --amend" {
    const a = try parseArgs(&.{ "stakrr", "fix", "-m", "tidy" });
    try testing.expect(a.fix.layer == null);
    try testing.expectEqualStrings("tidy", a.fix.how.message);

    const b = try parseArgs(&.{ "stakrr", "fix", "models", "--amend" });
    try testing.expectEqualStrings("models", b.fix.layer.?);
    try testing.expectEqual(fix.How.amend, b.fix.how);

    const c = try parseArgs(&.{ "stakrr", "fix", "-m", "tidy", "models" });
    try testing.expectEqualStrings("models", c.fix.layer.?);

    for ([_][]const []const u8{
        &.{ "stakrr", "fix" },
        &.{ "stakrr", "fix", "models" },
        &.{ "stakrr", "fix", "-m", "x", "--amend" },
        &.{ "stakrr", "fix", "-m" },
        &.{ "stakrr", "fix", "-m", "" },
        &.{ "stakrr", "fix", "a", "b", "--amend" },
        &.{ "stakrr", "fix", "--amend", "--amend" },
    }) |args| try testing.expectError(error.InvalidArguments, parseArgs(args));
}

test "parseArgs: the old edit command is gone" {
    try testing.expectError(error.UnknownCommand, parseArgs(&.{ "stakrr", "edit" }));
    try testing.expectError(error.UnknownCommand, parseArgs(&.{ "stakrr", "edit", "--abort" }));
}

test "parseArgs: log and undo reject extra arguments" {
    try testing.expectEqual(Command.log, try parseArgs(&.{ "stakrr", "log" }));
    try testing.expectEqual(Command.undo, try parseArgs(&.{ "stakrr", "undo" }));
    for ([_][]const []const u8{
        &.{ "stakrr", "log", "extra" },
        &.{ "stakrr", "undo", "extra" },
    }) |args| try testing.expectError(error.InvalidArguments, parseArgs(args));
}
