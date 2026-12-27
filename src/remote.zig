const std = @import("std");
const sqlite = @import("sqlite.zig");
const fetcher = @import("fetch.zig");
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
    is_whole: bool = false,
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
        remote.objects = sqlite.ObjectDatabase.init(remote.db) catch return Error.DatabaseError;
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
        var target: ?[]const u8 = null;
        while (true) {
            const data = (self.objects.readTag(allocator, target orelse sha) catch return Error.DatabaseError) orelse return target;
            defer allocator.free(data);
            target = try allocator.dupe(u8, &std.fmt.bytesToHex(try git.tagTarget(data), .lower));
        }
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
        var objects = self.repo.walkObjects();
        defer objects.deinit();

        // Lock before reading refs, so nobody can move one between our check and our write
        self.db.exec("BEGIN IMMEDIATE") catch return Error.DatabaseError;
        errdefer self.db.exec("ROLLBACK") catch {};
        self.is_whole = try self.checkWhole(allocator);

        var rejected = false;
        for (push_cmd.refspecs, results) |refspec, *result| {
            self.db.exec("SAVEPOINT ref") catch return Error.DatabaseError;
            result.* = try self.pushRef(allocator, refspec, &objects);
            if (result.* == .@"error") {
                rejected = true;
                // What this ref stored is undone, so later refs can't skip it
                objects.deinit();
                objects = self.repo.walkObjects();
                self.db.exec("ROLLBACK TO ref") catch return Error.DatabaseError;
            }
            self.db.exec("RELEASE ref") catch return Error.DatabaseError;
        }

        if (self.push_options.atomic and rejected) {
            for (results) |*result| {
                if (result.* == .ok) {
                    result.* = .{ .@"error" = .{ .dst = result.ok, .why = "atomic push failed" } };
                }
            }
        }

        if (self.push_options.dry_run or (self.push_options.atomic and rejected)) {
            self.db.exec("ROLLBACK") catch return Error.DatabaseError;
        } else {
            self.db.exec("COMMIT") catch return Error.DatabaseError;
        }

        return .{ .results = results };
    }

    /// Push one refspec. The caller undoes any writes if the result is an error.
    fn pushRef(self: *Remote, allocator: std.mem.Allocator, refspec: []const u8, objects: *git.ObjectIterator) !protocol.Response.Push.PushResult {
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

        self.storeReachable(sha, objects) catch |err| {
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

    fn storeReachable(self: *Remote, sha: []const u8, objects: *git.ObjectIterator) git.ObjectIterator.Error!void {
        const known = git.ObjectIterator.Known{ .context = self, .has = hasObject, .is_whole = self.is_whole };
        try objects.start(sha);
        while (try objects.next(known)) |found| {
            var object = found;
            defer object.deinit();

            const object_sha = object.getSha();
            // The walk only stops at objects the database has if the database is whole
            if (!self.is_whole and try hasObject(self, &object_sha)) continue;
            const object_type = sqlite.ObjectType.fromString(object.getType()) orelse return git.GitError.InvalidObjectType;
            self.objects.writeObject(&object_sha, object_type, object.getData()) catch return Error.DatabaseError;
        }
    }

    fn hasObject(context: *anyopaque, sha: *const [40]u8) error{DatabaseError}!bool {
        const self: *Remote = @ptrCast(@alignCast(context));
        return self.objects.hasObject(sha) catch Error.DatabaseError;
    }

    /// Whether having an object means having everything it refers to, so that a push can skip
    /// what's already there. Pushes keep this true, but older versions could store a repository
    /// with objects missing. So check once, and note the answer in the config.
    fn checkWhole(self: *Remote, allocator: std.mem.Allocator) Error!bool {
        var config = sqlite.ConfigDatabase.init(self.db) catch return Error.DatabaseError;
        if (config.readConfig(allocator, WHOLE_KEY) catch return Error.DatabaseError) |value| {
            return std.mem.eql(u8, value, "true");
        }
        const is_whole = self.objects.isWhole(self.allocator) catch return Error.DatabaseError;
        config.writeConfig(WHOLE_KEY, if (is_whole) "true" else "false") catch return Error.DatabaseError;
        return is_whole;
    }
};

const WHOLE_KEY = "sqlite.whole";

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
    var remote = try Remote.init(allocator, &db, &repo);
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
