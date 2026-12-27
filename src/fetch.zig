const std = @import("std");
const git = @import("git.zig");
const pack = @import("pack.zig");
const sqlite = @import("sqlite.zig");
const stats = &@import("stats.zig").stats;
const c = git.c;

// ---

const Oid = pack.Oid;
const OidSet = std.AutoHashMapUnmanaged(Oid, void);

pub const FetchError = sqlite.DatabaseError || pack.PackError || git.GitError;

/// Copies what `wants` can reach from the database into the repository, leaving out what the
/// repository already has.
pub fn fetch(allocator: std.mem.Allocator, objects: *sqlite.ObjectDatabase, repo: *git.Repository, wants: []const []const u8) FetchError!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const odb = try repo.raw.getOdb();
    defer c.git_odb_free(odb);

    var reader = sqlite.ObjectReader.init(allocator, objects);
    defer reader.deinit();

    var fetcher = Fetcher{ .allocator = arena.allocator(), .reader = &reader, .repo = repo, .odb = odb };
    try fetcher.findCommits(wants);
    try fetcher.findTrees();
    try fetcher.writeFound();
}

// ---

const Fetcher = struct {
    allocator: std.mem.Allocator,
    reader: *sqlite.ObjectReader,
    repo: *git.Repository,
    odb: *c.git_odb,

    found: std.AutoArrayHashMapUnmanaged(Oid, void) = .empty,
    seen: OidSet = .empty,
    /// Trees to look through, and the commit or tree each is likely to resemble
    trees: std.ArrayListUnmanaged(PendingTree) = .empty,
    /// The tree of each new commit
    tree_of: std.AutoHashMapUnmanaged(Oid, Oid) = .empty,
    /// Whether the repository has any of the history we were asked for
    has_history: bool = false,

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
                defer self.reader.trim();
                if ((try self.seen.getOrPut(self.allocator, oid)).found_existing) continue;

                const object = try self.read(oid);
                switch (object.object_type) {
                    .blob => try self.found.put(self.allocator, oid, {}),
                    .commit => {
                        if (!dangling.contains(oid) and self.repositoryHas(oid)) {
                            try present.append(self.allocator, oid);
                            continue;
                        }
                        try self.found.put(self.allocator, oid, {});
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
                        try self.found.put(self.allocator, oid, {});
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
            defer self.reader.trim();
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
            try self.found.put(self.allocator, pending.oid, {});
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
                    try self.found.put(self.allocator, entry.oid, {});
                }
            }
        }
    }

    fn writeFound(self: *Fetcher) FetchError!void {
        if (self.found.count() == 0) return;

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();

        var writer = try pack.PackWriter.init(self.allocator, self.found.count());
        defer writer.deinit();
        for (self.found.keys()) |oid| {
            defer _ = scratch.reset(.retain_capacity);
            defer self.reader.trim();
            const stored = try self.reader.objects.readObject(scratch.allocator(), oid) orelse return error.ReadFailed;

            const usable = if (stored.base) |base| self.found.contains(base) or (self.has_history and self.repositoryHas(base)) else true;
            if (usable) {
                try writer.add(stored);
            } else {
                const object = try self.read(oid);
                try writer.add(.{
                    .object_type = object.object_type,
                    .size = object.data.len,
                    .base = null,
                    .data_size = object.data.len,
                    .data = try pack.deflate(scratch.allocator(), object.data),
                });
            }
            stats.repo_written += 1;
        }
        try writer.finish();
    }

    /// The data is good until the reader is next trimmed
    fn read(self: *Fetcher, oid: Oid) FetchError!sqlite.ObjectReader.Object {
        return try self.reader.read(oid) orelse error.ReadFailed;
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
