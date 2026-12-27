const std = @import("std");
const assert = std.debug.assert;
const stats = &@import("stats.zig").stats;

// ---

pub const c = @cImport({
    @cInclude("git2.h");
});

comptime {
    const expected_git2_version = std.SemanticVersion{
        .major = 1,
        .minor = 0,
        .patch = 0,
    };
    const actual_git2_version = std.SemanticVersion{
        .major = c.LIBGIT2_VER_MAJOR,
        .minor = c.LIBGIT2_VER_MINOR,
        .patch = c.LIBGIT2_VER_PATCH,
    };
    if (actual_git2_version.order(expected_git2_version).compare(.lt)) {
        @compileError(std.fmt.comptimePrint("unsupported git2 version: expected {}, found {}", .{ expected_git2_version, actual_git2_version }));
    }
}

// ---

pub const GitError = error{
    InitFailed,
    RepoOpenFailed,
    RefResolveFailed,
    ObjectLookupFailed,
    HistoryReadFailed,
    ObjectReadFailed,
    InvalidObjectType,
    RefspecParseFailed,
    OutOfMemory,
};

// ---

fn initLibgit2() void {
    if (c.git_libgit2_init() < 0) {
        std.debug.panic("Failed to initialize libgit2", .{});
    }
}

var git2_init = std.once(initLibgit2);

pub fn init() void {
    git2_init.call();
}

// ---

pub const RawRepository = struct {
    repo: *c.git_repository,

    pub fn open(path: [:0]const u8) GitError!RawRepository {
        var repo: ?*c.git_repository = null;
        if (c.git_repository_open(&repo, path.ptr) < 0) {
            return GitError.RepoOpenFailed;
        }
        return RawRepository{ .repo = repo.? };
    }

    pub fn deinit(self: *RawRepository) void {
        c.git_repository_free(self.repo);
    }

    pub fn getOdb(self: *RawRepository) GitError!*c.git_odb {
        var odb: ?*c.git_odb = null;
        if (c.git_repository_odb(&odb, self.repo) < 0) {
            return GitError.ObjectLookupFailed;
        }
        return odb.?;
    }
};

pub const RawOid = struct {
    oid: c.git_oid,

    pub fn fromStr(oid_str: []const u8) GitError!RawOid {
        assert(oid_str.len == 40);
        var oid: c.git_oid = undefined;
        if (c.git_oid_fromstr(&oid, oid_str.ptr) < 0) {
            return GitError.ObjectLookupFailed;
        }
        return RawOid{ .oid = oid };
    }

    pub fn toString(self: *const RawOid, buf: *[41]u8) void {
        _ = c.git_oid_tostr(buf, buf.len, &self.oid);
    }
};

pub const RawOdbObject = struct {
    obj: *c.git_odb_object,

    pub fn read(odb: *c.git_odb, oid: *const RawOid) GitError!RawOdbObject {
        stats.repo_read += 1;
        var obj: ?*c.git_odb_object = null;
        if (c.git_odb_read(&obj, odb, &oid.oid) < 0) {
            return GitError.ObjectLookupFailed;
        }
        return RawOdbObject{ .obj = obj.? };
    }

    pub fn deinit(self: *RawOdbObject) void {
        c.git_odb_object_free(self.obj);
    }

    pub fn getData(self: *const RawOdbObject) []const u8 {
        const data = c.git_odb_object_data(self.obj);
        const size = c.git_odb_object_size(self.obj);
        return @as([*]const u8, @ptrCast(data))[0..size];
    }

    pub fn getType(self: *const RawOdbObject) []const u8 {
        return switch (c.git_odb_object_type(self.obj)) {
            c.GIT_OBJECT_BLOB => "blob",
            c.GIT_OBJECT_TREE => "tree",
            c.GIT_OBJECT_COMMIT => "commit",
            c.GIT_OBJECT_TAG => "tag",
            else => "unknown",
        };
    }
};

pub const RawTree = struct {
    tree: *c.git_tree,

    pub fn lookup(repo: *RawRepository, oid: *const RawOid) GitError!RawTree {
        var tree: ?*c.git_tree = null;
        if (c.git_tree_lookup(&tree, repo.repo, &oid.oid) < 0) {
            return GitError.ObjectLookupFailed;
        }
        return RawTree{ .tree = tree.? };
    }

    pub fn deinit(self: *RawTree) void {
        c.git_tree_free(self.tree);
    }

    pub fn getId(self: *const RawTree) RawOid {
        const oid = c.git_tree_id(self.tree);
        return RawOid{ .oid = oid.* };
    }

    pub fn entryCount(self: *const RawTree) usize {
        return c.git_tree_entrycount(self.tree);
    }

    pub fn getEntryByIndex(self: *const RawTree, index: usize) ?RawTreeEntry {
        if (c.git_tree_entry_byindex(self.tree, index)) |entry| {
            return RawTreeEntry{ .entry = entry };
        }
        return null;
    }
};

pub const RawTreeEntry = struct {
    entry: *const c.git_tree_entry,

    pub fn getId(self: *const RawTreeEntry) RawOid {
        const oid = c.git_tree_entry_id(self.entry);
        return RawOid{ .oid = oid.* };
    }

    pub fn getType(self: *const RawTreeEntry) c_int {
        return c.git_tree_entry_type(self.entry);
    }

    pub fn isSubmodule(self: *const RawTreeEntry) bool {
        return self.getType() == c.GIT_OBJECT_COMMIT;
    }
};

fn tagTarget(repo: *RawRepository, oid: *const RawOid) GitError!RawOid {
    var tag: ?*c.git_tag = null;
    if (c.git_tag_lookup(&tag, repo.repo, &oid.oid) < 0) {
        return GitError.ObjectLookupFailed;
    }
    defer c.git_tag_free(tag);
    return RawOid{ .oid = c.git_tag_target_id(tag).* };
}

pub fn resolveRefRaw(repo: *RawRepository, ref_name: [:0]const u8) GitError!RawOid {
    var oid: c.git_oid = undefined;
    if (c.git_reference_name_to_id(&oid, repo.repo, ref_name.ptr) == 0) {
        return RawOid{ .oid = oid };
    }
    // Not a ref, but git also pushes revisions like HEAD~1 or a SHA
    var obj: ?*c.git_object = null;
    if (c.git_revparse_single(&obj, repo.repo, ref_name.ptr) < 0) {
        return GitError.RefResolveFailed;
    }
    defer c.git_object_free(obj);
    return RawOid{ .oid = c.git_object_id(obj).* };
}

pub fn writeObjectRaw(repo: *RawRepository, obj_type: []const u8, data: []const u8) GitError!RawOid {
    stats.repo_written += 1;
    const odb = repo.getOdb() catch return GitError.ObjectReadFailed;
    defer c.git_odb_free(odb);

    const type_id = if (std.mem.eql(u8, obj_type, "commit"))
        c.GIT_OBJECT_COMMIT
    else if (std.mem.eql(u8, obj_type, "tree"))
        c.GIT_OBJECT_TREE
    else if (std.mem.eql(u8, obj_type, "blob"))
        c.GIT_OBJECT_BLOB
    else if (std.mem.eql(u8, obj_type, "tag"))
        c.GIT_OBJECT_TAG
    else
        return GitError.InvalidObjectType;

    var oid: c.git_oid = undefined;
    if (c.git_odb_write(&oid, odb, data.ptr, data.len, type_id) < 0) {
        return GitError.ObjectReadFailed;
    }

    return RawOid{ .oid = oid };
}

// ---

pub const Repository = struct {
    raw: RawRepository,
    allocator: std.mem.Allocator,

    pub fn open(allocator: std.mem.Allocator, path: []const u8) GitError!Repository {
        assert(path.len > 0);
        const null_path = allocator.dupeZ(u8, path) catch return GitError.RepoOpenFailed;
        defer allocator.free(null_path);

        const raw = try RawRepository.open(null_path);
        return Repository{
            .raw = raw,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Repository) void {
        self.raw.deinit();
    }

    pub fn resolveRef(self: *Repository, ref_name: []const u8) GitError![]const u8 {
        assert(ref_name.len > 0);
        const null_ref = self.allocator.dupeZ(u8, ref_name) catch return GitError.RefResolveFailed;
        defer self.allocator.free(null_ref);

        const oid = try resolveRefRaw(&self.raw, null_ref);
        var oid_str: [41]u8 = undefined;
        oid.toString(&oid_str);
        return self.allocator.dupe(u8, oid_str[0..40]) catch return GitError.RefResolveFailed;
    }

    pub fn getObjectData(self: *Repository, oid_str: []const u8) GitError!ObjectData {
        assert(oid_str.len == 40);
        const oid = try RawOid.fromStr(oid_str);
        const odb = try self.raw.getOdb();
        defer c.git_odb_free(odb);

        var raw_obj = try RawOdbObject.read(odb, &oid);
        defer raw_obj.deinit();

        const data = self.allocator.dupe(u8, raw_obj.getData()) catch return GitError.ObjectReadFailed;
        return ObjectData{
            .data = data,
            .object_type = raw_obj.getType(),
            .oid = oid_str,
            .allocator = self.allocator,
        };
    }

    pub fn hasObject(self: *Repository, oid_str: []const u8) GitError!bool {
        const oid = try RawOid.fromStr(oid_str);
        const odb = try self.raw.getOdb();
        defer c.git_odb_free(odb);
        return c.git_odb_exists(odb, &oid.oid) == 1;
    }

    pub fn isCommit(self: *Repository, oid_str: []const u8) GitError!bool {
        const oid = try RawOid.fromStr(oid_str);
        const odb = try self.raw.getOdb();
        defer c.git_odb_free(odb);
        var obj = try RawOdbObject.read(odb, &oid);
        defer obj.deinit();
        return std.mem.eql(u8, obj.getType(), "commit");
    }

    pub fn isDescendantOf(self: *Repository, oid_str: []const u8, ancestor_str: []const u8) GitError!bool {
        const oid = try RawOid.fromStr(oid_str);
        const ancestor = try RawOid.fromStr(ancestor_str);
        return switch (c.git_graph_descendant_of(self.raw.repo, &oid.oid, &ancestor.oid)) {
            0 => false,
            1 => true,
            else => GitError.HistoryReadFailed,
        };
    }

    pub fn walkObjects(self: *Repository) ObjectIterator {
        return ObjectIterator.init(self.allocator, &self.raw);
    }
};

pub const ObjectData = struct {
    data: []const u8,
    object_type: []const u8,
    oid: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ObjectData) void {
        self.allocator.free(self.data);
    }
};

pub const ObjectWriter = struct {
    repo: *Repository,

    pub fn init(repo: *Repository) ObjectWriter {
        return ObjectWriter{ .repo = repo };
    }

    pub fn writeObject(self: *ObjectWriter, obj_type: []const u8, data: []const u8) GitError![]const u8 {
        const oid = try writeObjectRaw(&self.repo.raw, obj_type, data);
        var oid_str: [41]u8 = undefined;
        oid.toString(&oid_str);
        return self.repo.allocator.dupe(u8, oid_str[0..40]) catch return GitError.ObjectReadFailed;
    }
};

/// A `[+][<src>]:<dst>` refspec. Parsed by hand since libgit2 only accepts ref names as the
/// source, and git also sends revisions like HEAD~1. Slices point into the parsed string.
pub const Refspec = struct {
    src: []const u8,
    dst: []const u8,
    force: bool,

    pub fn parse(refspec: []const u8) GitError!Refspec {
        const force = std.mem.startsWith(u8, refspec, "+");
        const rest = if (force) refspec[1..] else refspec;
        // Ref names can't contain a colon, but revisions can
        const colon = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return GitError.RefspecParseFailed;
        const dst = rest[colon + 1 ..];
        if (!std.mem.startsWith(u8, dst, "refs/")) return GitError.RefspecParseFailed;
        return .{ .src = rest[0..colon], .dst = dst, .force = force };
    }
};

/// Walks every object reachable from the starting objects, which can be of any type.
/// Objects seen from an earlier start are skipped.
pub const ObjectIterator = struct {
    allocator: std.mem.Allocator,
    repo: *RawRepository,
    visited: std.AutoHashMap([20]u8, void),
    pending: std.ArrayList(RawOid),
    /// Parents this repository doesn't have, as past the end of a shallow clone
    missing_parents: std.ArrayList(RawOid),

    pub fn init(allocator: std.mem.Allocator, repo: *RawRepository) ObjectIterator {
        return .{
            .allocator = allocator,
            .repo = repo,
            .visited = std.AutoHashMap([20]u8, void).init(allocator),
            .pending = std.ArrayList(RawOid).init(allocator),
            .missing_parents = std.ArrayList(RawOid).init(allocator),
        };
    }

    pub fn deinit(self: *ObjectIterator) void {
        self.visited.deinit();
        self.pending.deinit();
        self.missing_parents.deinit();
    }

    pub fn start(self: *ObjectIterator, oid_str: []const u8) GitError!void {
        try self.pending.append(try RawOid.fromStr(oid_str));
    }

    /// Fails if any reachable object other than a parent commit can't be read
    pub fn next(self: *ObjectIterator) GitError!?[40]u8 {
        while (self.pending.pop()) |oid| {
            if ((try self.visited.getOrPut(oid.oid.id)).found_existing) continue;
            try self.queueReferenced(&oid);

            var oid_str: [41]u8 = undefined;
            oid.toString(&oid_str);
            return oid_str[0..40].*;
        }
        return null;
    }

    fn queueReferenced(self: *ObjectIterator, oid: *const RawOid) GitError!void {
        const odb = try self.repo.getOdb();
        defer c.git_odb_free(odb);

        var size: usize = undefined;
        var object_type: c.git_object_t = undefined;
        if (c.git_odb_read_header(&size, &object_type, odb, &oid.oid) < 0) {
            return GitError.ObjectLookupFailed;
        }

        stats.repo_read += 1;
        switch (object_type) {
            c.GIT_OBJECT_BLOB => {},
            c.GIT_OBJECT_COMMIT => try self.queueCommit(odb, oid),
            c.GIT_OBJECT_TAG => try self.pending.append(try tagTarget(self.repo, oid)),
            c.GIT_OBJECT_TREE => {
                var tree = try RawTree.lookup(self.repo, oid);
                defer tree.deinit();
                for (0..tree.entryCount()) |i| {
                    const entry = tree.getEntryByIndex(i) orelse return GitError.ObjectReadFailed;
                    // A submodule's commit lives in the submodule's own repository
                    if (entry.isSubmodule()) continue;
                    try self.pending.append(entry.getId());
                }
            },
            else => return GitError.InvalidObjectType,
        }
    }

    /// Reads the commit's own headers, since libgit2 hides parents past a shallow boundary
    fn queueCommit(self: *ObjectIterator, odb: *c.git_odb, oid: *const RawOid) GitError!void {
        var object = try RawOdbObject.read(odb, oid);
        defer object.deinit();

        var lines = std.mem.splitScalar(u8, object.getData(), '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "tree ") and line.len == 45) {
                try self.pending.append(try RawOid.fromStr(line[5..]));
            } else if (std.mem.startsWith(u8, line, "parent ") and line.len == 47) {
                const parent = try RawOid.fromStr(line[7..]);
                const known = c.git_odb_exists(odb, &parent.oid) == 1;
                try (if (known) &self.pending else &self.missing_parents).append(parent);
            } else break; // Tree and parents always come first
        }
    }
};

// ---

const testing = std.testing;

test "ObjectIterator visits each object once" {
    const allocator = testing.allocator;
    init();
    var repo = try Repository.open(allocator, ".");
    defer repo.deinit();

    const head = try repo.resolveRef("HEAD");
    defer allocator.free(head);

    var iterator = repo.walkObjects();
    defer iterator.deinit();

    try iterator.start(head);
    try testing.expectEqualStrings(head, &(try iterator.next()).?);
    var count: usize = 1;
    while (try iterator.next()) |_| count += 1;
    try testing.expect(count > 1);
    try testing.expectEqual(count, iterator.visited.count());

    try iterator.start(head);
    try testing.expectEqual(null, try iterator.next());
}

test "Refspec parsing" {
    const forced = try Refspec.parse("+HEAD~1:refs/heads/main");
    try testing.expectEqualStrings("HEAD~1", forced.src);
    try testing.expectEqualStrings("refs/heads/main", forced.dst);
    try testing.expect(forced.force);

    const delete = try Refspec.parse(":refs/heads/main");
    try testing.expectEqualStrings("", delete.src);
    try testing.expect(!delete.force);

    const revision = try Refspec.parse(":/fix: typo:refs/heads/main");
    try testing.expectEqualStrings(":/fix: typo", revision.src);

    try testing.expectError(GitError.RefspecParseFailed, Refspec.parse("refs/heads/main"));
    try testing.expectError(GitError.RefspecParseFailed, Refspec.parse("main:main"));
}
