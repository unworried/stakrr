//! Git-backed manifest storage; the codec itself has no repository dependency.
const std = @import("std");
const Git = @import("git.zig").Git;
const RefName = @import("git_types.zig").RefName;
const model = @import("stack_state.zig");
const layout = @import("layout.zig");
pub const Loaded = struct { oid: []const u8, state: model.Owned };
pub fn identity(git: *const Git, refs: *const layout.StackRefs) ![]u8 {
    return (try git.readDirectRefAlloc(try RefName.init(refs.manifest))) orelse error.NotInitialized;
}
pub fn load(git: *const Git, refs: *const layout.StackRefs) !Loaded {
    const oid = try identity(git, refs);
    errdefer git.allocator.free(oid);
    var state = try loadAt(git, oid);
    errdefer state.deinit();
    try requireOwner(refs, state.value);
    return .{ .oid = oid, .state = state };
}
/// A manifest stored under one stack's name must describe that stack.
pub fn requireOwner(refs: *const layout.StackRefs, state: model.StackState) !void {
    if (!std.mem.eql(u8, state.work_branch.name.bytes, refs.work)) return error.InvalidManifest;
}
pub fn loadAt(git: *const Git, oid: []const u8) !model.Owned {
    _ = try git.parseOid(oid);
    const path = try std.fmt.allocPrint(git.allocator, "{s}:stack.json", .{oid});
    defer git.allocator.free(path);
    var objects = try git.readObjects(&.{ oid, path });
    defer objects.deinit(git.allocator);
    return decodeObjects(git.allocator, try git.objectFormat(), objects.objects[0], objects.objects[1]);
}
/// A manifest read as `<oid>` and `<oid>:stack.json`: a commit whose tree
/// holds the encoded state. Anything else is an invalid manifest.
pub fn decodeObjects(allocator: std.mem.Allocator, format: @import("git_types.zig").ObjectFormat, commit: ?Git.Blobs.Object, blob: ?Git.Blobs.Object) !model.Owned {
    const c = commit orelse return error.InvalidManifest;
    const b = blob orelse return error.InvalidManifest;
    if (!std.mem.eql(u8, c.kind, "commit") or !std.mem.eql(u8, b.kind, "blob")) return error.InvalidManifest;
    return model.decode(allocator, format, b.data);
}
/// All metadata OIDs are actual parents, in anchor/layer order without duplicates.
pub fn create(git: *const Git, state: model.StackState) ![]u8 {
    try state.validate(try git.objectFormat());
    const raw = try model.encode(git.allocator, state);
    defer git.allocator.free(raw);
    const blob = try git.writeBlob(raw);
    defer git.allocator.free(blob);
    const tree = try git.writeTree(&.{.{ .name = "stack.json", .oid = blob }});
    defer git.allocator.free(tree);
    var parents: std.ArrayList([]const u8) = .empty;
    defer parents.deinit(git.allocator);
    try parents.append(git.allocator, state.anchor_oid.hex());
    for (state.layers) |*layer| {
        const oid = layer.recorded_boundary_oid.hex();
        var found = false;
        for (parents.items) |prior| if (std.mem.eql(u8, oid, prior)) {
            found = true;
            break;
        };
        if (!found) try parents.append(git.allocator, oid);
    }
    return git.commitTreeWithOptions(tree, parents.items, "stakrr: stack state", .{ .identity = .{ .name = "stakrr", .email = "stakrr@localhost" } });
}
