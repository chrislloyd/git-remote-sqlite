const std = @import("std");
const git = @import("git.zig");
const pack = @import("pack.zig");
const sqlite = @import("sqlite.zig");
const c = git.c;

// ---

const Oid = [20]u8;
const OidSet = std.AutoHashMapUnmanaged(Oid, void);

pub const FetchError = error{ DatabaseError, OutOfMemory } || pack.PackError;

/// Below this many objects, write them loose like git does, so small fetches don't pile up packs
const LOOSE_LIMIT = 100;

/// How much commit and tree data to hold on to between finding objects and writing them
const KEEP_LIMIT = 64 * 1024 * 1024;

/// How much to read before compressing it all at once
const BATCH_SIZE = 8 * 1024 * 1024;
const BATCH_COUNT = 10_000;

/// Copies what `wants` can reach from the database into the repository, leaving out what the
/// repository already has.
pub fn fetch(allocator: std.mem.Allocator, objects: *sqlite.ObjectDatabase, repo: *git.Repository, wants: []const []const u8) FetchError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const odb = try repo.raw.getOdb();
    defer c.git_odb_free(odb);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var fetcher = Fetcher{ .allocator = arena.allocator(), .scratch = &scratch, .objects = objects, .repo = repo, .odb = odb };
    try fetcher.findCommits(wants);
    try fetcher.findTrees();
    try fetcher.writeFound();
}

// ---

const Fetcher = struct {
    allocator: std.mem.Allocator,
    scratch: *std.heap.ArenaAllocator,
    objects: *sqlite.ObjectDatabase,
    repo: *git.Repository,
    odb: *c.git_odb,

    found: std.ArrayListUnmanaged(Found) = .empty,
    kept_bytes: usize = 0,
    seen: OidSet = .empty,
    /// Trees to look through, and the commit or tree each is likely to resemble
    trees: std.ArrayListUnmanaged(PendingTree) = .empty,
    /// The tree of each new commit
    tree_of: std.AutoHashMapUnmanaged(Oid, Oid) = .empty,
    /// Whether the repository has any of the history we were asked for
    has_history: bool = false,

    const Found = struct {
        oid: Oid,
        object_type: sqlite.ObjectType,
        data: ?[]const u8,
    };

    const PendingTree = struct {
        oid: Oid,
        base: union(enum) { none, commit: Oid, tree: Oid },
    };

    /// Walk history back from `wants` to commits the repository already has
    fn findCommits(self: *Fetcher, wants: []const []const u8) FetchError!void {
        var pending: std.ArrayListUnmanaged(Oid) = .empty;
        for (wants) |want| try pending.append(self.allocator, try parseOid(want));

        var present: std.ArrayListUnmanaged(Oid) = .empty;
        var dangling: OidSet = .empty;
        while (true) {
            while (pending.pop()) |oid| {
                defer _ = self.scratch.reset(.retain_capacity);
                if ((try self.seen.getOrPut(self.allocator, oid)).found_existing) continue;

                const object = try self.read(oid);
                switch (object.object_type) {
                    .blob => try self.add(oid, object),
                    .commit => {
                        if (!dangling.contains(oid) and self.repositoryHas(oid)) {
                            try present.append(self.allocator, oid);
                            continue;
                        }
                        try self.add(oid, object);
                        const commit = try git.CommitHeader.parse(object.data);
                        try self.tree_of.put(self.allocator, oid, commit.tree);

                        var parents = commit.parents();
                        var first: ?Oid = null;
                        while (try parents.next()) |parent| {
                            if (first == null) first = parent;
                            try pending.append(self.allocator, parent);
                        }
                        try self.trees.append(self.allocator, .{
                            .oid = commit.tree,
                            .base = if (first) |parent| .{ .commit = parent } else .none,
                        });
                    },
                    .tag => {
                        try self.add(oid, object);
                        try pending.append(self.allocator, try git.tagTarget(object.data));
                    },
                    .tree => {
                        _ = self.seen.remove(oid); // Left for findTrees
                        try self.trees.append(self.allocator, .{ .oid = oid, .base = .none });
                    },
                }
            }

            if (present.items.len == 0) return;

            // Having a commit doesn't mean having everything under it, as after an interrupted
            // fetch. Only what refs can reach is sure to be whole.
            self.repo.findDangling(self.allocator, present.items, &dangling) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => for (present.items) |oid| try dangling.put(self.allocator, oid, {}),
            };
            for (present.items) |oid| {
                if (dangling.contains(oid)) {
                    _ = self.seen.remove(oid);
                    try pending.append(self.allocator, oid);
                } else {
                    self.has_history = true;
                }
            }
            present.clearRetainingCapacity();
        }
    }

    /// Find each new commit's trees and blobs, skipping what's unchanged since its parent. The
    /// parent is either in the repository or among the new commits, so nothing gets missed.
    fn findTrees(self: *Fetcher) FetchError!void {
        // Keys point into the base tree, which lasts for one iteration
        var base_entries: std.StringHashMapUnmanaged(git.TreeEntries.Entry) = .empty;

        while (self.trees.pop()) |pending| {
            defer _ = self.scratch.reset(.retain_capacity);
            // Without shared history everything is new, and `seen` is enough
            const base: ?Oid = if (!self.has_history) null else switch (pending.base) {
                .none => null,
                .commit => |oid| self.tree_of.get(oid) orelse (try git.CommitHeader.parse((try self.read(oid)).data)).tree,
                .tree => |oid| oid,
            };
            if (base) |oid| if (std.mem.eql(u8, &oid, &pending.oid)) continue;
            if ((try self.seen.getOrPut(self.allocator, pending.oid)).found_existing) continue;

            base_entries.clearRetainingCapacity();
            if (base) |oid| {
                var entries = git.TreeEntries{ .data = (try self.read(oid)).data };
                while (try entries.next()) |entry| try base_entries.put(self.allocator, entry.name, entry);
            }

            const object = try self.read(pending.oid);
            try self.add(pending.oid, object);
            var entries = git.TreeEntries{ .data = object.data };
            while (try entries.next()) |entry| {
                if (entry.kind == .submodule) continue;
                const old = base_entries.get(entry.name);
                if (old) |other| if (std.mem.eql(u8, &other.oid, &entry.oid)) continue;

                if (entry.kind == .tree) {
                    const resembles = old != null and old.?.kind == .tree;
                    try self.trees.append(self.allocator, .{
                        .oid = entry.oid,
                        .base = if (resembles) .{ .tree = old.?.oid } else .none,
                    });
                } else {
                    if ((try self.seen.getOrPut(self.allocator, entry.oid)).found_existing) continue;
                    // A blob has nothing under it, so having it is enough
                    if (self.has_history and self.repositoryHas(entry.oid)) continue;
                    try self.found.append(self.allocator, .{ .oid = entry.oid, .object_type = .blob, .data = null });
                }
            }
        }
    }

    fn writeFound(self: *Fetcher) FetchError!void {
        if (self.found.items.len == 0) return;

        if (self.found.items.len < LOOSE_LIMIT) {
            for (self.found.items) |found| {
                defer _ = self.scratch.reset(.retain_capacity);
                const data = found.data orelse (try self.read(found.oid)).data;
                const written = try git.writeObjectRaw(&self.repo.raw, found.object_type.toString(), data);
                if (!std.mem.eql(u8, &written.oid.id, &found.oid)) return error.WrongSha;
            }
            return;
        }

        var writer = try pack.PackWriter.init(self.allocator, &self.repo.raw, self.found.items.len);
        defer writer.deinit();

        var batch: std.ArrayListUnmanaged(pack.Object) = .empty;
        var batch_bytes: usize = 0;
        for (self.found.items) |found| {
            const data = found.data orelse (try self.read(found.oid)).data;
            try batch.append(self.allocator, .{
                .oid = found.oid,
                .object_type = try git.objectTypeId(found.object_type.toString()),
                .data = data,
            });
            batch_bytes += data.len;
            if (batch_bytes >= BATCH_SIZE or batch.items.len >= BATCH_COUNT) {
                try writer.add(self.scratch.allocator(), batch.items);
                _ = self.scratch.reset(.retain_capacity);
                batch.clearRetainingCapacity();
                batch_bytes = 0;
            }
        }
        try writer.add(self.scratch.allocator(), batch.items);
        try writer.finish();
    }

    fn add(self: *Fetcher, oid: Oid, object: sqlite.ObjectDatabase.Object) FetchError!void {
        const keep = self.kept_bytes < KEEP_LIMIT;
        if (keep) self.kept_bytes += object.data.len;
        try self.found.append(self.allocator, .{
            .oid = oid,
            .object_type = object.object_type,
            .data = if (keep) try self.allocator.dupe(u8, object.data) else null,
        });
    }

    /// The data is only good until scratch is next reset
    fn read(self: *Fetcher, oid: Oid) FetchError!sqlite.ObjectDatabase.Object {
        const sha = std.fmt.bytesToHex(oid, .lower);
        const object = self.objects.readObject(self.scratch.allocator(), &sha) catch return error.DatabaseError;
        return object orelse error.DatabaseError;
    }

    fn repositoryHas(self: *Fetcher, oid: Oid) bool {
        const raw = c.git_oid{ .id = oid };
        return c.git_odb_exists_ext(self.odb, &raw, c.GIT_ODB_LOOKUP_NO_REFRESH) == 1;
    }
};

fn parseOid(sha: []const u8) FetchError!Oid {
    var oid: Oid = undefined;
    if (sha.len != 40) return error.ObjectLookupFailed;
    _ = std.fmt.hexToBytes(&oid, sha) catch return error.ObjectLookupFailed;
    return oid;
}
