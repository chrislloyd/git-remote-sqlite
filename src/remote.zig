const std = @import("std");
const sqlite = @import("sqlite.zig");
const fetcher = @import("fetch.zig");
const pack = @import("pack.zig");
const protocol = @import("protocol.zig");
const git = @import("git.zig");
const transport = @import("transport.zig");
const cmd = @import("cmd.zig");
const stats = @import("stats.zig");

// ---

/// Set by `option` commands before a push
pub const PushOptions = struct {
    atomic: bool = false,
    dry_run: bool = false,
    force: bool = false,
};

pub const Remote = struct {
    pub const Error = error{
        DatabaseError,
        InvalidArgs,
        GitDirNotSet,
    } || fetcher.FetchError || transport.RemoteUrlError;

    db: *sqlite.Database,
    objects: sqlite.ObjectDatabase,
    refs: sqlite.RefDatabase,
    allocator: std.mem.Allocator,
    repo: *git.Repository,
    push_options: PushOptions = .{},
    /// SHAs that --force-with-lease expects refs to have
    expected_refs: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// Create new SQLite remote instance
    pub fn init(allocator: std.mem.Allocator, db: *sqlite.Database, repo: *git.Repository) Error!Remote {

        var remote = Remote{
            .db = db,
            .objects = undefined,
            .refs = undefined,
            .allocator = allocator,
            .repo = repo,
        };

        // Initialize database components with automatic schema migration
        remote.objects = sqlite.ObjectDatabase.init(remote.db) catch |err| return switch (err) {
            error.OldDatabase => err,
            else => Error.DatabaseError,
        };
        remote.refs = sqlite.RefDatabase.init(remote.db) catch return Error.DatabaseError;

        return remote;
    }

    pub fn deinit(self: *Remote) void {
        self.clearExpectedRefs();
        self.expected_refs.deinit(self.allocator);
        self.objects.deinit();
    }

    pub fn capabilities(_: *Remote, _: std.mem.Allocator) !protocol.Response.Capabilities {
        return .{
            .import = false,
            .@"export" = false,
            .push = true,
            .fetch = true,
            .connect = false,
            .stateless_connect = false,
            .check_connectivity = false,
            .get = false,
            .bidi_import = false,
            .signed_tags = false,
            .object_format = false,
            .no_private_update = false,
            .progress = true,
            .option = true,
            .refspec = null,
        };
    }

    pub fn list(self: *Remote, allocator: std.mem.Allocator, for_push: ?protocol.Command.List) !protocol.Response.List {
        // Check if the git_refs table exists, if not return empty list
        const table_count_str = self.db.oneText(allocator, "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='git_refs'", &[_][]const u8{}) catch {
            // If we can't even query sqlite_master, return empty list
            return .{ .refs = try allocator.alloc(protocol.Ref, 0) };
        };
        defer if (table_count_str) |str| allocator.free(str);

        if (table_count_str == null) {
            return .{ .refs = try allocator.alloc(protocol.Ref, 0) };
        }

        const table_count = std.fmt.parseInt(i32, table_count_str.?, 10) catch 0;
        if (table_count == 0) {
            // Table doesn't exist, return empty list (database not initialized)
            return .{ .refs = try allocator.alloc(protocol.Ref, 0) };
        }

        const ref_data = try self.refs.iterateRefs(allocator);
        defer {
            for (ref_data) |ref| {
                ref.deinit(allocator);
            }
            allocator.free(ref_data);
        }

        var refs = std.ArrayList(protocol.Ref).init(allocator);

        // For empty repositories, don't advertise HEAD - let Git handle default branch
        if (ref_data.len == 0) {
            // Return empty list for empty repositories
        } else {
            for (ref_data) |ref| {
                if (ref.target) |target| {
                    // Like git, only offer HEAD to fetches
                    if (for_push == null) try refs.append(.{
                        .name = try allocator.dupe(u8, ref.name),
                        .sha1 = "",
                        .symref_target = try allocator.dupe(u8, target),
                    });
                    continue;
                }
                try refs.append(.{
                    .name = try allocator.dupe(u8, ref.name),
                    .sha1 = try allocator.dupe(u8, ref.sha),
                    .symref_target = null,
                });
                // Lets git follow annotated tags to commits it fetches
                if (for_push == null and std.mem.startsWith(u8, ref.name, "refs/tags/")) {
                    if (try self.peelTag(allocator, ref.sha)) |target| {
                        try refs.append(.{
                            .name = try std.fmt.allocPrint(allocator, "{s}^{{}}", .{ref.name}),
                            .sha1 = target,
                            .symref_target = null,
                        });
                    }
                }
            }
        }

        return .{ .refs = try refs.toOwnedSlice() };
    }

    /// What an annotated tag comes down to, or null if it's not one
    fn peelTag(self: *Remote, allocator: std.mem.Allocator, sha: []const u8) !?[]const u8 {
        var reader = sqlite.ObjectReader.init(self.allocator, &self.objects);
        defer reader.deinit();

        var oid = (try git.RawOid.fromStr(sha)).oid.id;
        var is_tag = false;
        while (true) : (is_tag = true) {
            const stored = try self.objects.readObject(reader.arena.allocator(), oid) orelse return Error.DatabaseError;
            if (stored.object_type != .tag) break;
            oid = try git.tagTarget((try reader.read(oid)).?.data);
        }
        return if (is_tag) try allocator.dupe(u8, &std.fmt.bytesToHex(oid, .lower)) else null;
    }

    pub fn fetch(self: *Remote, _: std.mem.Allocator, fetch_cmd: protocol.Command.Fetch) Error!protocol.Response.Fetch {
        // One transaction, so a push part way through can't change what we see
        self.db.exec("BEGIN TRANSACTION") catch return Error.DatabaseError;
        errdefer self.db.exec("ROLLBACK") catch {};
        try fetcher.fetch(self.allocator, &self.objects, self.repo, fetch_cmd.shas);
        self.db.exec("COMMIT") catch return Error.DatabaseError;

        return .complete;
    }

    /// Record a `<refname>:<sha>` lease for the next push
    pub fn expectRef(self: *Remote, value: []const u8) !void {
        const colon = std.mem.lastIndexOfScalar(u8, value, ':') orelse return Error.InvalidArgs;
        const name = try self.allocator.dupe(u8, value[0..colon]);
        errdefer self.allocator.free(name);
        const sha = try self.allocator.dupe(u8, value[colon + 1 ..]);
        errdefer self.allocator.free(sha);

        if (try self.expected_refs.fetchPut(self.allocator, name, sha)) |old| {
            // The map keeps the old key
            self.allocator.free(name);
            self.allocator.free(old.value);
        }
    }

    fn clearExpectedRefs(self: *Remote) void {
        var iterator = self.expected_refs.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.expected_refs.clearRetainingCapacity();
    }

    pub fn push(self: *Remote, allocator: std.mem.Allocator, push_cmd: protocol.Command.Push) !protocol.Response.Push {
        defer self.clearExpectedRefs();
        const results = try allocator.alloc(protocol.Response.Push.PushResult, push_cmd.refspecs.len);

        // Shared by the batch, so refs with common history only walk it once
        var walk = self.repo.walkObjects();
        defer walk.deinit();

        // Lock before reading refs, so nobody can move one between our check and our write
        self.db.exec("BEGIN IMMEDIATE") catch return Error.DatabaseError;
        errdefer self.db.exec("ROLLBACK") catch {};

        var rejected = false;
        for (push_cmd.refspecs, results) |refspec, *result| {
            result.* = try self.pushRef(allocator, refspec, &walk);
            if (result.* == .@"error") rejected = true;
        }

        var failure: ?[]const u8 = null;
        if (self.push_options.atomic and rejected) {
            failure = "atomic push failed";
        } else if (!self.push_options.dry_run) {
            self.storeObjects(&walk) catch |err| switch (err) {
                error.OutOfMemory => return err,
                // Git has already said why
                error.PackFailed => failure = "git couldn't pack the objects",
                else => return Error.DatabaseError,
            };
            try self.setDefaultBranch(results);
        }

        if (failure) |why| {
            for (results) |*result| {
                if (result.* == .ok) result.* = .{ .@"error" = .{ .dst = result.ok, .why = why } };
            }
        }
        if (self.push_options.dry_run or failure != null) {
            self.db.exec("ROLLBACK") catch return Error.DatabaseError;
        } else {
            self.db.exec("COMMIT") catch return Error.DatabaseError;
        }

        return .{ .results = results };
    }

    /// Pick a default branch if there isn't one, or it's gone. The branch checked out where the
    /// push came from is the best guess, as when cloning that repository.
    fn setDefaultBranch(self: *Remote, results: []const protocol.Response.Push.PushResult) !void {
        const current = try self.repo.currentBranch();
        defer if (current) |name| self.repo.allocator.free(name);
        const pushed = for (results) |result| {
            if (result == .ok and std.mem.startsWith(u8, result.ok, "refs/heads/")) break result.ok;
        } else "";
        self.refs.ensureHead(current orelse "", pushed) catch return Error.DatabaseError;
    }

    /// Move one ref, and add the objects it needs to `walk`. Changes nothing if the result is an error.
    fn pushRef(self: *Remote, allocator: std.mem.Allocator, refspec: []const u8, walk: *git.ObjectWalk) !protocol.Response.Push.PushResult {
        const parsed = git.Refspec.parse(refspec) catch {
            return .{ .@"error" = .{ .dst = refspec, .why = "Invalid refspec format" } };
        };
        const src = parsed.src;
        const dst = parsed.dst;
        const force = parsed.force or self.push_options.force;

        const old_sha = self.refs.readRef(allocator, dst) catch return Error.DatabaseError;

        // Like git, --force wins over --force-with-lease
        if (!force and !self.leaseHolds(dst, old_sha)) {
            return .{ .@"error" = .{ .dst = dst, .why = "stale info" } };
        }

        if (src.len == 0) {
            self.refs.deleteRef(dst) catch return Error.DatabaseError;
            return .{ .ok = dst };
        }

        const sha = self.repo.resolveRef(src) catch {
            return .{ .@"error" = .{ .dst = dst, .why = "Failed to resolve reference" } };
        };
        defer self.repo.allocator.free(sha);

        if (try self.rejectReason(allocator, dst, old_sha, sha, force)) |why| {
            return .{ .@"error" = .{ .dst = dst, .why = why } };
        }

        walk.add(sha, .{ .context = self, .has = hasObject }) catch |err| {
            return .{ .@"error" = .{ .dst = dst, .why = switch (err) {
                error.IncompleteHistory => "incomplete history, as in a shallow clone",
                error.ObjectLookupFailed => "missing necessary objects",
                else => @errorName(err),
            } } };
        };

        self.refs.writeRef(dst, sha, refType(dst)) catch return Error.DatabaseError;
        return .{ .ok = dst };
    }

    fn leaseHolds(self: *Remote, dst: []const u8, old_sha: ?[]const u8) bool {
        const expected = self.expected_refs.get(dst) orelse return true;
        // An all-zero SHA means the ref shouldn't exist
        const actual = old_sha orelse "0" ** sqlite.SHA_LENGTH;
        return std.mem.eql(u8, expected, actual);
    }

    /// Apply git's rules for replacing a ref. Git only enforces some of these itself, and it
    /// checks against a ref list that may be out of date by now. The reasons are ones git
    /// recognizes, so it shows its usual advice.
    fn rejectReason(self: *Remote, allocator: std.mem.Allocator, dst: []const u8, old_sha: ?[]const u8, sha: []const u8, force: bool) !?[]const u8 {
        const old = old_sha orelse {
            const conflict = self.refs.findConflict(allocator, dst) catch return Error.DatabaseError;
            const other = conflict orelse return null;
            return try std.fmt.allocPrint(allocator, "conflicts with {s}", .{other});
        };

        if (std.mem.eql(u8, old, sha)) return null;
        if (force or self.expected_refs.contains(dst)) return null;
        if (std.mem.startsWith(u8, dst, "refs/tags/")) return "already exists";
        if (!try self.repo.hasObject(old)) return "fetch first";
        if (!try self.repo.isCommit(old) or !try self.repo.isCommit(sha)) return "needs force";
        if (!try self.repo.isDescendantOf(sha, old)) return "non-fast forward";
        return null;
    }

    fn hasObject(context: *anyopaque, sha: *const [40]u8) error{DatabaseError}!bool {
        const self: *Remote = @ptrCast(@alignCast(context));
        return self.objects.hasObject(sha) catch Error.DatabaseError;
    }

    /// Store what `walk` found, as git packs it
    fn storeObjects(self: *Remote, walk: *git.ObjectWalk) !void {
        if (walk.found.items.len == 0) return;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();

        var lines = std.ArrayList(u8).init(allocator);
        for (walk.edges.items) |edge| try lines.writer().print("-{s}\n", .{std.fmt.bytesToHex(edge, .lower)});
        for (walk.found.items) |found| {
            // Names help git find similar objects. One with a line break would end the line early.
            const name = if (std.mem.indexOfScalar(u8, found.name, '\n') == null) found.name else "";
            try lines.writer().print("{s} {s}\n", .{ std.fmt.bytesToHex(found.oid, .lower), name });
        }
        var reader = try pack.PackReader.create(self.allocator, &self.repo.raw, lines.items);
        defer reader.deinit();
        if (reader.entries.len != walk.found.items.len) return error.PackFailed;

        // Bases go in before their deltas
        const Stored = struct { object_type: git.ObjectType, deltas: u32 };
        const stored = try allocator.alloc(?Stored, reader.entries.len);
        @memset(stored, null);
        var pending = std.ArrayList(u32).init(allocator);
        for (0..reader.entries.len) |first| {
            try pending.append(@intCast(first));
            while (pending.getLastOrNull()) |index| {
                if (stored[index] != null) {
                    _ = pending.pop();
                    continue;
                }
                const object_type, var object = try reader.read(index);
                var result = Stored{ .object_type = object_type orelse undefined, .deltas = 0 };
                if (object.base) |base| {
                    if (reader.find(base)) |base_index| {
                        const base_stored = stored[base_index] orelse {
                            try pending.append(base_index);
                            continue;
                        };
                        result = .{ .object_type = base_stored.object_type, .deltas = base_stored.deltas + 1 };
                    } else {
                        const base_object = try self.objects.readObject(allocator, base) orelse return error.PackFailed;
                        result = .{ .object_type = base_object.object_type, .deltas = try self.objects.countDeltas(base) + 1 };
                    }
                }
                object.object_type = result.object_type;

                const oid = reader.entries[index].oid;
                if (result.deltas > MAX_DELTAS) {
                    object = try self.readWhole(allocator, oid);
                    result.deltas = 0;
                }
                try self.objects.writeObject(oid, object);
                stored[index] = result;
            }
        }
    }

    fn readWhole(self: *Remote, allocator: std.mem.Allocator, oid: pack.Oid) !pack.Packed {
        const odb = try self.repo.raw.getOdb();
        defer git.c.git_odb_free(odb);
        var object = try git.RawOdbObject.read(odb, &.{ .oid = .{ .id = oid } });
        defer object.deinit();
        const data = object.getData();
        return .{
            .object_type = try object.getType(),
            .size = data.len,
            .base = null,
            .data_size = data.len,
            .data = try pack.deflate(allocator, data),
        };
    }
};

/// Each push can add to a chain of deltas, and long ones are slow to read. Git allows 50 in one pack.
const MAX_DELTAS = 100;

fn refType(name: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "refs/tags/")) return "tag";
    if (std.mem.startsWith(u8, name, "refs/remotes/")) return "remote";
    return "branch";
}

// ---

/// Entry point for git-remote-sqlite - handles Git remote helper protocol
pub fn run(allocator: std.mem.Allocator, process: cmd.Process) !void {
    if (process.argv.len < 2) {
        return Remote.Error.InvalidArgs;
    }

    // Git calls: git-remote-sqlite <remote-name> <url>
    // Skip the remote name (process.argv[0]) and use the URL (process.argv[1])
    const parsed_url = transport.parseUrl(allocator, process.argv[1]) catch return transport.RemoteUrlError.UnsupportedProtocol;

    if (!std.mem.eql(u8, parsed_url.protocol, "sqlite")) {
        return transport.RemoteUrlError.UnsupportedProtocol;
    }

    // Convert path to null-terminated for SQLite
    const null_terminated_path = try allocator.dupeZ(u8, parsed_url.path);
    defer allocator.free(null_terminated_path);

    var db = try sqlite.Database.open(allocator, null_terminated_path);
    defer db.close();

    const git_dir = process.env.get("GIT_DIR") orelse return Remote.Error.GitDirNotSet;
    git.init();
    var repo = try git.Repository.open(allocator, git_dir);
    defer repo.deinit();
    var remote = Remote.init(allocator, &db, &repo) catch |err| switch (err) {
        error.OldDatabase => {
            try process.stderr.print(
                \\git-remote-sqlite: {s} was made by an older version, which stored objects differently.
                \\To move it, clone it with that version, then push the clone to a new database.
                \\
            , .{parsed_url.path});
            std.process.exit(1);
        },
        else => return err,
    };
    defer remote.deinit();

    var protocol_handler = transport.ProtocolHandler.init(allocator, process.stdin, process.stdout, process.stderr);
    defer protocol_handler.deinit();

    try protocol_handler.run(&remote);

    if (process.env.get("GIT_REMOTE_SQLITE_STATS")) |path| try stats.write(path);
}

// Tests

// ---

const testing = std.testing;

// Helper function to create a temporary git repository for tests
fn createTestRepo(allocator: std.mem.Allocator) !git.Repository {
    git.init();
    
    // Try to use current directory first (works when running from project root)
    if (git.Repository.open(allocator, ".")) |repo| {
        return repo;
    } else |_| {
        // TODO: Create a temporary git repository for tests when the working directory isn't a git repo
        // For now, fail the test since a repository is a necessary condition
        return git.GitError.RepoOpenFailed;
    }
}

test "capabilities" {
    const allocator = testing.allocator;

    var db = try sqlite.Database.open(allocator, ":memory:");
    defer db.close();

    // Create a test repository
    var repo = try createTestRepo(allocator);
    defer repo.deinit();

    var remote = try Remote.init(allocator, &db, &repo);

    const response = try remote.capabilities(allocator);
    const caps = response;
    try testing.expect(caps.import == false);
    try testing.expect(caps.@"export" == false);
    try testing.expect(caps.push == true);
    try testing.expect(caps.fetch == true);
    try testing.expect(caps.progress == true);
    try testing.expect(caps.option == true);
    try testing.expect(caps.refspec == null);
}

test "push - invalid refspec" {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var db = try sqlite.Database.open(allocator, ":memory:");
    defer db.close();

    // Create a test repository
    var repo = try createTestRepo(allocator);
    defer repo.deinit();

    var remote = try Remote.init(allocator, &db, &repo);

    const push_cmd = protocol.Command.Push{
        .refspecs = &.{"invalid::refspec"},
    };

    const result = try remote.push(arena.allocator(), push_cmd);

    try testing.expect(result.results.len == 1);
    switch (result.results[0]) {
        .ok => unreachable,
        .@"error" => |error_info| {
            try testing.expectEqualStrings("Invalid refspec format", error_info.why.?);
        },
    }
}

test "push - valid refspec behavior" {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var db = try sqlite.Database.open(allocator, ":memory:");
    defer db.close();

    // Create a test repository
    var repo = try createTestRepo(allocator);
    defer repo.deinit();

    var remote = try Remote.init(allocator, &db, &repo);

    // Test with valid refspec - ref resolution should fail
    const push_cmd = protocol.Command.Push{
        .refspecs = &.{"refs/heads/nonexistent:refs/heads/main"},
    };

    const result = try remote.push(arena.allocator(), push_cmd);

    try testing.expect(result.results.len == 1);
    switch (result.results[0]) {
        .ok => |ref_name| {
            // If it succeeds, verify the ref name
            try testing.expectEqualStrings("refs/heads/main", ref_name);
        },
        .@"error" => |error_info| {
            // Should fail due to ref resolution
            const error_message = error_info.why.?;
            try testing.expect(std.mem.indexOf(u8, error_message, "Failed to resolve reference") != null);
        },
    }
}

test "push - database transaction handling" {
    const allocator = testing.allocator;

    var db = try sqlite.Database.open(allocator, ":memory:");
    defer db.close();

    // Create a test repository
    var repo = try createTestRepo(allocator);
    defer repo.deinit();

    _ = try Remote.init(allocator, &db, &repo);

    // Test that we can begin and rollback transactions
    try db.exec("BEGIN TRANSACTION");
    try db.exec("ROLLBACK");

    // Test that we can begin and commit transactions
    try db.exec("BEGIN TRANSACTION");
    try db.exec("COMMIT");
}
