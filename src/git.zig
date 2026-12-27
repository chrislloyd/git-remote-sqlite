const std = @import("std");
const assert = std.debug.assert;
const stats = &@import("stats.zig").stats;

// ---

pub const c = @cImport({
    @cInclude("git2.h");
    @cInclude("zlib.h");
});

comptime {
    const expected_git2_version = std.SemanticVersion{
        .major = 1,
        .minor = 2,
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

/// Git object types
pub const ObjectType = enum {
    blob,
    commit,
    tag,
    tree,

    pub fn fromId(type_id: c.git_object_t) ?ObjectType {
        return switch (type_id) {
            c.GIT_OBJECT_BLOB => .blob,
            c.GIT_OBJECT_COMMIT => .commit,
            c.GIT_OBJECT_TAG => .tag,
            c.GIT_OBJECT_TREE => .tree,
            else => null,
        };
    }

    pub fn id(self: ObjectType) c.git_object_t {
        return switch (self) {
            .blob => c.GIT_OBJECT_BLOB,
            .commit => c.GIT_OBJECT_COMMIT,
            .tag => c.GIT_OBJECT_TAG,
            .tree => c.GIT_OBJECT_TREE,
        };
    }
};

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
        if (size == 0) return "";
        return @as([*]const u8, @ptrCast(data))[0..size];
    }

    pub fn getType(self: *const RawOdbObject) GitError!ObjectType {
        return ObjectType.fromId(c.git_odb_object_type(self.obj)) orelse GitError.InvalidObjectType;
    }
};

/// The parts of a commit that point to other objects. Read by hand since libgit2 hides parents
/// past a shallow boundary, and only reads commits the repository has.
pub const CommitHeader = struct {
    tree: [20]u8,
    rest: []const u8,

    pub fn parse(data: []const u8) GitError!CommitHeader {
        if (data.len < 46 or !std.mem.startsWith(u8, data, "tree ")) return GitError.ObjectReadFailed;
        return .{ .tree = try parseHex(data[5..45]), .rest = data[46..] };
    }

    pub fn parents(self: CommitHeader) Parents {
        return .{ .rest = self.rest };
    }

    pub const Parents = struct {
        rest: []const u8,

        pub fn next(self: *Parents) GitError!?[20]u8 {
            if (!std.mem.startsWith(u8, self.rest, "parent ")) return null;
            if (self.rest.len < 48) return GitError.ObjectReadFailed;
            defer self.rest = self.rest[48..];
            return try parseHex(self.rest[7..47]);
        }
    };
};

pub const TreeEntries = struct {
    data: []const u8,

    pub const Entry = struct {
        name: []const u8,
        kind: enum { blob, submodule, tree },
        oid: [20]u8,
    };

    pub fn next(self: *TreeEntries) GitError!?Entry {
        if (self.data.len == 0) return null;
        const space = std.mem.indexOfScalar(u8, self.data, ' ') orelse return GitError.ObjectReadFailed;
        const nul = std.mem.indexOfScalarPos(u8, self.data, space, 0) orelse return GitError.ObjectReadFailed;
        const end = nul + 21;
        if (end > self.data.len) return GitError.ObjectReadFailed;

        const mode = std.fmt.parseInt(u32, self.data[0..space], 8) catch return GitError.ObjectReadFailed;
        defer self.data = self.data[end..];
        return .{
            .name = self.data[space + 1 .. nul],
            .kind = switch (mode & 0o170000) {
                0o040000 => .tree,
                0o160000 => .submodule,
                else => .blob,
            },
            .oid = self.data[nul + 1 ..][0..20].*,
        };
    }
};

pub fn tagTarget(data: []const u8) GitError![20]u8 {
    if (data.len < 47 or !std.mem.startsWith(u8, data, "object ")) return GitError.ObjectReadFailed;
    return parseHex(data[7..47]);
}

fn parseHex(hex: *const [40]u8) GitError![20]u8 {
    var oid: [20]u8 = undefined;
    _ = std.fmt.hexToBytes(&oid, hex) catch return GitError.ObjectReadFailed;
    return oid;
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

    /// The branch that's checked out, even if it has no commits. Null if HEAD is detached.
    pub fn currentBranch(self: *Repository) GitError!?[]const u8 {
        var head: ?*c.git_reference = null;
        if (c.git_reference_lookup(&head, self.raw.repo, "HEAD") < 0) return GitError.RefResolveFailed;
        defer c.git_reference_free(head);
        const target = c.git_reference_symbolic_target(head) orelse return null;
        return try self.allocator.dupe(u8, std.mem.span(target));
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
        return try obj.getType() == .commit;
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

    /// Add to `dangling` any of `commits`, and their ancestors, that no ref can reach
    pub fn findDangling(self: *Repository, allocator: std.mem.Allocator, commits: []const [20]u8, dangling: *std.AutoHashMapUnmanaged([20]u8, void)) GitError!void {
        var walker: ?*c.git_revwalk = null;
        if (c.git_revwalk_new(&walker, self.raw.repo) < 0) return GitError.HistoryReadFailed;
        defer c.git_revwalk_free(walker);

        for (commits) |commit| {
            if (c.git_revwalk_push(walker, &c.git_oid{ .id = commit }) < 0) return GitError.HistoryReadFailed;
        }
        _ = c.git_revwalk_hide_head(walker); // Fails if HEAD is unborn
        if (c.git_revwalk_hide_glob(walker, "refs/*") < 0) return GitError.HistoryReadFailed;

        var oid: c.git_oid = undefined;
        while (true) switch (c.git_revwalk_next(&oid, walker)) {
            0 => try dangling.put(allocator, oid.id, {}),
            c.GIT_ITEROVER => return,
            else => return GitError.HistoryReadFailed,
        };
    }

    pub fn walkObjects(self: *Repository) ObjectWalk {
        return ObjectWalk.init(self.allocator, &self.raw);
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

/// Finds every object that the other side needs to have what we start from, of any type
pub const ObjectWalk = struct {
    arena: std.heap.ArenaAllocator,
    repo: *RawRepository,
    visited: std.AutoHashMapUnmanaged([20]u8, void) = .empty,
    pending: std.ArrayListUnmanaged(Pending) = .empty,
    found: std.ArrayListUnmanaged(Found) = .empty,
    /// Some commits the other side has, next to those it doesn't
    edges: std.ArrayListUnmanaged([20]u8) = .empty,

    pub const Found = struct { oid: [20]u8, name: []const u8 };

    const Pending = struct {
        oid: [20]u8,
        name: []const u8 = "",
        kind: enum { any, blob, parent } = .any,
    };

    /// What the other side has. Having an object must mean having everything under it.
    pub const Known = struct {
        context: *anyopaque,
        has: *const fn (*anyopaque, *const [40]u8) error{DatabaseError}!bool,
    };

    pub const Error = GitError || error{ DatabaseError, IncompleteHistory };

    /// As many as git looks at when it picks a base for a delta
    const MAX_EDGES = 10;

    pub fn init(allocator: std.mem.Allocator, repo: *RawRepository) ObjectWalk {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator), .repo = repo };
    }

    pub fn deinit(self: *ObjectWalk) void {
        self.arena.deinit();
    }

    /// Add what's needed for one more object. If any of it is missing, adds nothing.
    pub fn add(self: *ObjectWalk, sha: []const u8, known: Known) Error!void {
        const allocator = self.arena.allocator();
        const before = self.found.items.len;
        errdefer {
            // Later calls can't rely on what this one saw
            self.pending.clearRetainingCapacity();
            self.found.shrinkRetainingCapacity(before);
            self.visited.clearRetainingCapacity();
            for (self.found.items) |found| self.visited.putAssumeCapacity(found.oid, {});
        }

        const odb = try self.repo.getOdb();
        defer c.git_odb_free(odb);

        try self.pending.append(allocator, .{ .oid = (try RawOid.fromStr(sha)).oid.id });
        while (self.pending.pop()) |item| {
            if ((try self.visited.getOrPut(allocator, item.oid)).found_existing) continue;

            const hex = std.fmt.bytesToHex(item.oid, .lower);
            if (try known.has(known.context, &hex)) {
                if (item.kind == .parent and self.edges.items.len < MAX_EDGES) try self.edges.append(allocator, item.oid);
                continue;
            }

            if (item.kind == .blob) {
                if (c.git_odb_exists(odb, &.{ .id = item.oid }) != 1) return GitError.ObjectLookupFailed;
            } else {
                var object = RawOdbObject.read(odb, &.{ .oid = .{ .id = item.oid } }) catch |err| {
                    // Past the end of a shallow clone
                    return if (item.kind == .parent) error.IncompleteHistory else err;
                };
                defer object.deinit();
                try self.queueReferenced(&object);
            }
            try self.found.append(allocator, .{ .oid = item.oid, .name = item.name });
        }
    }

    fn queueReferenced(self: *ObjectWalk, object: *const RawOdbObject) GitError!void {
        const allocator = self.arena.allocator();
        switch (try object.getType()) {
            .blob => {},
            .commit => {
                const commit = try CommitHeader.parse(object.getData());
                try self.pending.append(allocator, .{ .oid = commit.tree });
                var parents = commit.parents();
                while (try parents.next()) |parent| try self.pending.append(allocator, .{ .oid = parent, .kind = .parent });
            },
            .tag => try self.pending.append(allocator, .{ .oid = try tagTarget(object.getData()) }),
            .tree => {
                var entries = TreeEntries{ .data = object.getData() };
                while (try entries.next()) |entry| {
                    // A submodule's commit lives in the submodule's own repository
                    if (entry.kind == .submodule or self.visited.contains(entry.oid)) continue;
                    try self.pending.append(allocator, .{
                        .oid = entry.oid,
                        .name = try allocator.dupe(u8, entry.name),
                        .kind = if (entry.kind == .blob) .blob else .any,
                    });
                }
            },
        }
    }
};

// ---

const testing = std.testing;

test "ObjectWalk finds each object once" {
    const allocator = testing.allocator;
    init();
    var repo = try Repository.open(allocator, ".");
    defer repo.deinit();

    const head = try repo.resolveRef("HEAD");
    defer allocator.free(head);

    const Other = struct {
        fn has(_: *anyopaque, _: *const [40]u8) error{DatabaseError}!bool {
            return false;
        }
    };
    var context: u8 = 0;
    const known = ObjectWalk.Known{ .context = &context, .has = Other.has };

    var walk = repo.walkObjects();
    defer walk.deinit();

    try walk.add(head, known);
    const count = walk.found.items.len;
    try testing.expect(count > 1);
    try testing.expectEqual(count, walk.visited.count());

    try walk.add(head, known);
    try testing.expectError(GitError.ObjectLookupFailed, walk.add("1" ** 40, known));
    try testing.expectEqual(count, walk.found.items.len);
}

test "CommitHeader and TreeEntries" {
    const hex = "0123456789abcdef0123456789abcdef01234567";
    const commit = try CommitHeader.parse("tree " ++ hex ++ "\nparent " ++ hex ++ "\nauthor a\n\nparent " ++ hex ++ "\n");
    try testing.expectEqualStrings(hex, &std.fmt.bytesToHex(commit.tree, .lower));
    var parents = commit.parents();
    try testing.expect(try parents.next() != null);
    try testing.expect(try parents.next() == null);
    try testing.expectError(GitError.ObjectReadFailed, CommitHeader.parse("tree 123"));

    var entries = TreeEntries{ .data = "40000 d\x00" ++ "a" ** 20 ++ "160000 s\x00" ++ "b" ** 20 ++ "100644 f f\x00" ++ "c" ** 20 };
    try testing.expect((try entries.next()).?.kind == .tree);
    try testing.expect((try entries.next()).?.kind == .submodule);
    const file = (try entries.next()).?;
    try testing.expect(file.kind == .blob);
    try testing.expectEqualStrings("f f", file.name);
    try testing.expect(try entries.next() == null);
    var cut = TreeEntries{ .data = "100644 f\x00abc" };
    try testing.expectError(GitError.ObjectReadFailed, cut.next());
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
