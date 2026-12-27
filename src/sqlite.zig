const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const git = @import("git.zig");
const pack = @import("pack.zig");
const stats = &@import("stats.zig").stats;
const c = @cImport({
    @cInclude("sqlite3.h");
});

comptime {
    const expected_sqlite_version = std.SemanticVersion{
        .major = 3,
        .minor = 35,
        .patch = 0,
    };
    const expected_sqlite_version_number = expected_sqlite_version.major * 1000000 +
        expected_sqlite_version.minor * 1000 +
        expected_sqlite_version.patch;
    const actual_sqlite_version_number = c.SQLITE_VERSION_NUMBER;
    if (actual_sqlite_version_number < expected_sqlite_version_number) {
        @compileError(std.fmt.comptimePrint(
            "unsupported sqlite version: expected {}, found {}",
            .{ expected_sqlite_version_number, actual_sqlite_version_number },
        ));
    }
}

// ---

/// Database-specific errors
pub const DatabaseError = error{
    ReadFailed,
    WriteFailed,
    InitializationFailed,
    SchemaError,
    /// Made before objects were stored packed
    OldDatabase,
};

pub const SQLiteError = error{
    /// Generic SQL error or missing database
    SQLiteError,
    /// Internal logic error in SQLite
    SQLiteInternal,
    /// Access permission denied
    SQLitePerm,
    /// Callback routine requested an abort
    SQLiteAbort,
    /// The database file is locked
    SQLiteBusy,
    /// A table in the database is locked
    SQLiteLocked,
    /// A malloc() failed
    SQLiteNoMem,
    /// Attempt to write a readonly database
    SQLiteReadOnly,
    /// Operation terminated by sqlite3_interrupt()
    SQLiteInterrupt,
    /// Some kind of disk I/O error occurred
    SQLiteIOErr,
    /// The database disk image is malformed
    SQLiteCorrupt,
    /// Unknown opcode in sqlite3_file_control()
    SQLiteNotFound,
    /// Insertion failed because database is full
    SQLiteFull,
    /// Unable to open the database file
    SQLiteCantOpen,
    /// Database lock protocol error
    SQLiteProtocol,
    /// The database schema changed
    SQLiteSchema,
    /// String or BLOB exceeds size limit
    SQLiteTooBig,
    /// Abort due to constraint violation
    SQLiteConstraint,
    /// Data type mismatch
    SQLiteMismatch,
    /// Library used incorrectly
    SQLiteMisuse,
    /// Uses OS features not supported on host
    SQLiteNoLFS,
    /// Authorization denied
    SQLiteAuth,
    /// Not used
    SQLiteFormat,
    /// 2nd parameter to sqlite3_bind out of range
    SQLiteRange,
    /// File opened that is not a database file
    SQLiteNotADB,
    /// Notifications from sqlite3_log()
    SQLiteNotice,
    /// Warnings from sqlite3_log()
    SQLiteWarning,
};

/// Convert SQLite result code to Zig error
pub fn errorFromResultCode(code: c_int) SQLiteError {
    return switch (code) {
        c.SQLITE_ERROR => error.SQLiteError,
        c.SQLITE_INTERNAL => error.SQLiteInternal,
        c.SQLITE_PERM => error.SQLitePerm,
        c.SQLITE_ABORT => error.SQLiteAbort,
        c.SQLITE_BUSY => error.SQLiteBusy,
        c.SQLITE_LOCKED => error.SQLiteLocked,
        c.SQLITE_NOMEM => error.SQLiteNoMem,
        c.SQLITE_READONLY => error.SQLiteReadOnly,
        c.SQLITE_INTERRUPT => error.SQLiteInterrupt,
        c.SQLITE_IOERR => error.SQLiteIOErr,
        c.SQLITE_CORRUPT => error.SQLiteCorrupt,
        c.SQLITE_NOTFOUND => error.SQLiteNotFound,
        c.SQLITE_FULL => error.SQLiteFull,
        c.SQLITE_CANTOPEN => error.SQLiteCantOpen,
        c.SQLITE_PROTOCOL => error.SQLiteProtocol,
        c.SQLITE_SCHEMA => error.SQLiteSchema,
        c.SQLITE_TOOBIG => error.SQLiteTooBig,
        c.SQLITE_CONSTRAINT => error.SQLiteConstraint,
        c.SQLITE_MISMATCH => error.SQLiteMismatch,
        c.SQLITE_MISUSE => error.SQLiteMisuse,
        c.SQLITE_NOLFS => error.SQLiteNoLFS,
        c.SQLITE_AUTH => error.SQLiteAuth,
        c.SQLITE_FORMAT => error.SQLiteFormat,
        c.SQLITE_RANGE => error.SQLiteRange,
        c.SQLITE_NOTADB => error.SQLiteNotADB,
        c.SQLITE_NOTICE => error.SQLiteNotice,
        c.SQLITE_WARNING => error.SQLiteWarning,
        else => error.SQLiteError,
    };
}

// ---

pub const SHA_LENGTH = 40;

comptime {
    if (SHA_LENGTH != 40) @compileError("Invalid SHA length");
}

pub const ObjectType = git.ObjectType;

// Not `type IN (...)`, which SQLite checks by making a temporary table for every insert
pub const objects_schema =
    \\CREATE TABLE IF NOT EXISTS git_objects (
    \\    id INTEGER PRIMARY KEY,
    \\    sha TEXT NOT NULL UNIQUE CHECK (
    \\        length (sha) = 40
    \\        AND sha GLOB '[0-9a-f]*'
    \\    ),
    \\    type TEXT NOT NULL CHECK (type = 'blob' OR type = 'tree' OR type = 'commit' OR type = 'tag'),
    \\    size INTEGER NOT NULL,
    \\    base_id INTEGER REFERENCES git_objects (id),
    \\    data_size INTEGER NOT NULL,
    \\    data BLOB NOT NULL
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_git_objects_type ON git_objects (type, size)
;

pub const refs_schema =
    \\CREATE TABLE IF NOT EXISTS git_refs (
    \\    name TEXT PRIMARY KEY CHECK (name GLOB 'refs/*'),
    \\    sha TEXT NOT NULL,
    \\    type TEXT NOT NULL CHECK (type IN ('branch', 'tag', 'remote')),
    \\    FOREIGN KEY (sha) REFERENCES git_objects (sha)
    \\);
    \\CREATE INDEX IF NOT EXISTS idx_git_refs_sha ON git_refs (sha);
    \\CREATE TABLE IF NOT EXISTS git_symbolic_refs (
    \\    name TEXT PRIMARY KEY,
    \\    target TEXT NOT NULL,
    \\    FOREIGN KEY (target) REFERENCES git_refs (name)
    \\)
;

pub const config_schema =
    \\CREATE TABLE IF NOT EXISTS git_config (
    \\    key TEXT PRIMARY KEY,
    \\    value TEXT NOT NULL
    \\)
;

/// Initialize all database schemas
pub fn initializeAll(db: *Database) DatabaseError!void {
    db.exec(objects_schema) catch return DatabaseError.InitializationFailed;
    db.exec(refs_schema) catch return DatabaseError.InitializationFailed;
    db.exec(config_schema) catch return DatabaseError.InitializationFailed;
}

// ---

pub const ResultSet = struct {
    stmt: *c.sqlite3_stmt,

    pub fn next(self: *ResultSet) SQLiteError!bool {
        const result = c.sqlite3_step(self.stmt);
        return switch (result) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => errorFromResultCode(result),
        };
    }

    pub fn columnInt(self: *ResultSet, index: u32) i64 {
        return c.sqlite3_column_int64(self.stmt, @intCast(index));
    }

    pub fn columnText(self: *ResultSet, index: u32) ?[]const u8 {
        const ptr = c.sqlite3_column_text(self.stmt, @intCast(index));
        if (ptr == null) return null;

        const len = c.sqlite3_column_bytes(self.stmt, @intCast(index));
        return @as([*c]const u8, @ptrCast(ptr))[0..@intCast(len)];
    }

    pub fn columnBlob(self: *ResultSet, index: u32) ?[]const u8 {
        if (c.sqlite3_column_type(self.stmt, @intCast(index)) == c.SQLITE_NULL) return null;
        // SQLite returns a null pointer for a zero-length blob
        const ptr = c.sqlite3_column_blob(self.stmt, @intCast(index)) orelse return "";

        const len = c.sqlite3_column_bytes(self.stmt, @intCast(index));
        return @as([*c]const u8, @ptrCast(ptr))[0..@intCast(len)];
    }
};

pub const Statement = struct {
    stmt: *c.sqlite3_stmt,

    pub fn bindInt(self: *Statement, index: u32, value: i64) void {
        assert(index > 0); // SQLite indices are 1-based
        _ = c.sqlite3_bind_int64(self.stmt, @intCast(index), value);
    }

    pub fn bindText(self: *Statement, index: u32, text: []const u8) void {
        assert(index > 0); // SQLite indices are 1-based
        _ = c.sqlite3_bind_text(self.stmt, @intCast(index), text.ptr, @intCast(text.len), null);
    }

    pub fn bindBlob(self: *Statement, index: u32, data: []const u8) void {
        assert(index > 0); // SQLite indices are 1-based
        _ = c.sqlite3_bind_blob(self.stmt, @intCast(index), data.ptr, @intCast(data.len), null);
    }

    pub fn execute(self: *Statement) ResultSet {
        return ResultSet{ .stmt = self.stmt };
    }

    /// Make ready to run again, and let go of any lock
    pub fn reset(self: *Statement) void {
        _ = c.sqlite3_reset(self.stmt);
        _ = c.sqlite3_clear_bindings(self.stmt);
    }

    pub fn finalize(self: *Statement) void {
        _ = c.sqlite3_finalize(self.stmt);
    }
};

const BUSY_TIMEOUT_MS = 30_000;

pub const Database = struct {
    db: *c.sqlite3,
    allocator: std.mem.Allocator,

    /// Open SQLite database, creating file if needed
    pub fn open(allocator: std.mem.Allocator, path: [:0]const u8) SQLiteError!Database {
        assert(path.len > 0);
        var db: ?*c.sqlite3 = undefined;

        const result = c.sqlite3_open(path.ptr, &db);
        if (result != c.SQLITE_OK) {
            if (db) |valid_db| {
                _ = c.sqlite3_close(valid_db);
            }
            return errorFromResultCode(result);
        }
        assert(db != null);
        // Wait for another push to finish rather than fail
        _ = c.sqlite3_busy_timeout(db, BUSY_TIMEOUT_MS);
        return Database{ .db = db.?, .allocator = allocator };
    }

    /// Close database connection
    pub fn close(self: *const Database) void {
        _ = c.sqlite3_close(self.db);
    }

    /// Execute non-query SQL statement
    pub fn exec(self: *Database, comptime sql: [:0]const u8) SQLiteError!void {
        assert(sql.len > 0);
        var err_msg: [*c]u8 = undefined;

        const result = c.sqlite3_exec(self.db, sql.ptr, null, null, &err_msg);
        if (result != c.SQLITE_OK) {
            defer c.sqlite3_free(err_msg);
            return errorFromResultCode(result);
        }
    }

    /// Prepare statement for execution (caller must call finalize())
    pub fn prepare(self: *Database, comptime sql: [:0]const u8) SQLiteError!Statement {
        assert(sql.len > 0);
        var stmt: ?*c.sqlite3_stmt = undefined;

        const result = c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null);
        if (result != c.SQLITE_OK) {
            return errorFromResultCode(result);
        }
        assert(stmt != null);
        return Statement{ .stmt = stmt.? };
    }

    /// Execute simple statement with automatic cleanup
    pub fn executeStatement(self: *Database, comptime sql: [:0]const u8) SQLiteError!void {
        var stmt = try self.prepare(sql);
        defer stmt.finalize();
        var results = stmt.execute();
        _ = try results.next();
    }

    /// Execute statement with parameters
    pub fn execParams(self: *Database, comptime sql: [:0]const u8, params: []const []const u8) SQLiteError!void {
        var stmt = try self.prepare(sql);
        defer stmt.finalize();
        
        for (params, 1..) |param, i| {
            stmt.bindText(@intCast(i), param);
        }
        
        var results = stmt.execute();
        _ = try results.next();
    }

    /// Query for single text value (returns allocated string or null)
    pub fn oneText(self: *Database, allocator: std.mem.Allocator, comptime sql: [:0]const u8, params: []const []const u8) (SQLiteError || error{OutOfMemory})!?[]const u8 {
        var stmt = try self.prepare(sql);
        defer stmt.finalize();
        
        for (params, 1..) |param, i| {
            stmt.bindText(@intCast(i), param);
        }
        
        var results = stmt.execute();
        if (try results.next()) {
            const value = results.columnText(0) orelse return null;
            return try allocator.dupe(u8, value);
        }
        return null;
    }

    /// Query for multiple text values from first column
    pub fn allText(self: *Database, allocator: std.mem.Allocator, comptime sql: [:0]const u8, params: []const []const u8) (SQLiteError || error{OutOfMemory})![][]const u8 {
        var stmt = try self.prepare(sql);
        defer stmt.finalize();
        
        for (params, 1..) |param, i| {
            stmt.bindText(@intCast(i), param);
        }
        
        var results = stmt.execute();
        var list = std.ArrayList([]const u8).init(allocator);
        errdefer {
            for (list.items) |item| {
                allocator.free(item);
            }
            list.deinit();
        }
        
        while (try results.next()) {
            const value = results.columnText(0) orelse continue;
            try list.append(try allocator.dupe(u8, value));
        }
        
        return try list.toOwnedSlice();
    }
};

// ---

/// SQLite implementation for git config storage
pub const ConfigDatabase = struct {
    db: *Database,

    const Self = @This();

    pub const Config = struct {
        key: []const u8,
        value: []const u8,

        pub fn deinit(self: Config, allocator: std.mem.Allocator) void {
            allocator.free(self.key);
            allocator.free(self.value);
        }
    };

    pub fn init(db: *Database) DatabaseError!Self {
        db.exec(config_schema) catch return DatabaseError.InitializationFailed;
        return .{ .db = db };
    }

    /// Write config value
    pub fn writeConfig(self: *Self, key: []const u8, value: []const u8) DatabaseError!void {
        self.db.execParams("INSERT OR REPLACE INTO git_config (key, value) VALUES (?, ?)", &[_][]const u8{ key, value }) catch return DatabaseError.WriteFailed;
    }

    /// Read config value
    pub fn readConfig(self: *Self, allocator: std.mem.Allocator, key: []const u8) DatabaseError!?[]const u8 {
        return self.db.oneText(allocator, "SELECT value FROM git_config WHERE key = ?", &[_][]const u8{key}) catch return DatabaseError.ReadFailed;
    }

    /// Unset config key
    pub fn unsetConfig(self: *Self, key: []const u8) DatabaseError!void {
        self.db.execParams("DELETE FROM git_config WHERE key = ?", &[_][]const u8{key}) catch return DatabaseError.WriteFailed;
    }

    /// Iterate over all config entries
    pub fn iterateConfig(self: *Self, allocator: std.mem.Allocator) DatabaseError![]Config {
        var stmt = self.db.prepare("SELECT key, value FROM git_config ORDER BY key") catch return DatabaseError.ReadFailed;
        defer stmt.finalize();

        var entries = std.ArrayList(Config).init(allocator);
        errdefer {
            for (entries.items) |entry| {
                entry.deinit(allocator);
            }
            entries.deinit();
        }
        var results = stmt.execute();

        while (results.next() catch return DatabaseError.ReadFailed) {
            const key = results.columnText(0) orelse continue;
            const value = results.columnText(1) orelse continue;

            entries.append(Config{
                .key = allocator.dupe(u8, key) catch return DatabaseError.ReadFailed,
                .value = allocator.dupe(u8, value) catch return DatabaseError.ReadFailed,
            }) catch return DatabaseError.ReadFailed;
        }

        return entries.toOwnedSlice() catch return DatabaseError.ReadFailed;
    }
};


/// SQLite implementation for git objects storage
pub const ObjectDatabase = struct {
    db: *Database,
    // Prepared on first use, since these run once per object
    has_statement: ?Statement = null,
    id_statement: ?Statement = null,
    read_statement: ?Statement = null,
    write_statement: ?Statement = null,

    const Self = @This();

    pub fn init(db: *Database) DatabaseError!Self {
        const table = db.oneText(db.allocator, "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'git_objects'", &.{}) catch return DatabaseError.ReadFailed;
        if (table) |name| {
            db.allocator.free(name);
            var statement = db.prepare("SELECT base_id FROM git_objects LIMIT 0") catch return DatabaseError.OldDatabase;
            statement.finalize();
        }
        db.exec(objects_schema) catch return DatabaseError.InitializationFailed;
        return .{ .db = db };
    }

    pub fn deinit(self: *Self) void {
        for ([_]*?Statement{ &self.has_statement, &self.id_statement, &self.read_statement, &self.write_statement }) |statement| {
            if (statement.*) |*existing| existing.finalize();
            statement.* = null;
        }
    }

    fn prepared(self: *Self, statement: *?Statement, comptime sql: [:0]const u8) SQLiteError!*Statement {
        if (statement.* == null) statement.* = try self.db.prepare(sql);
        return &statement.*.?;
    }

    /// Store an object, whose base has to be there already
    pub fn writeObject(self: *Self, oid: pack.Oid, object: pack.Packed) DatabaseError!void {
        stats.db_written += 1;
        // A delta without its base is useless
        const base_id = if (object.base) |base| try self.findId(base) orelse return DatabaseError.WriteFailed else null;

        // Not with RETURNING, which makes and drops a temporary table every time
        const stmt = self.prepared(&self.write_statement,
            \\INSERT INTO git_objects (sha, type, size, base_id, data_size, data) VALUES (?, ?, ?, ?, ?, ?)
        ) catch return DatabaseError.WriteFailed;
        defer stmt.reset();

        const sha = std.fmt.bytesToHex(oid, .lower);
        stmt.bindText(1, &sha);
        stmt.bindText(2, @tagName(object.object_type));
        stmt.bindInt(3, std.math.cast(i64, object.size) orelse return DatabaseError.WriteFailed);
        if (base_id) |id| stmt.bindInt(4, id);
        stmt.bindInt(5, std.math.cast(i64, object.data_size) orelse return DatabaseError.WriteFailed);
        stmt.bindBlob(6, object.data);

        var results = stmt.execute();
        if (results.next() catch return DatabaseError.WriteFailed) return DatabaseError.WriteFailed;
    }

    fn findId(self: *Self, oid: pack.Oid) DatabaseError!?i64 {
        const stmt = self.prepared(&self.id_statement, "SELECT id FROM git_objects WHERE sha = ?") catch return DatabaseError.WriteFailed;
        defer stmt.reset();

        const sha = std.fmt.bytesToHex(oid, .lower);
        stmt.bindText(1, &sha);
        var results = stmt.execute();
        return if (results.next() catch return DatabaseError.WriteFailed) results.columnInt(0) else null;
    }

    /// Check if an object exists
    pub fn hasObject(self: *Self, sha: []const u8) DatabaseError!bool {
        stats.db_checked += 1;
        const stmt = self.prepared(&self.has_statement, "SELECT 1 FROM git_objects WHERE sha = ?") catch return DatabaseError.ReadFailed;
        defer stmt.reset();

        stmt.bindText(1, sha);
        var results = stmt.execute();
        return results.next() catch return DatabaseError.ReadFailed;
    }

    /// Read an object as it's stored. The caller frees the data.
    pub fn readObject(self: *Self, allocator: std.mem.Allocator, oid: pack.Oid) DatabaseError!?pack.Packed {
        stats.db_read += 1;
        const stmt = self.prepared(&self.read_statement,
            \\SELECT o.type, o.size, o.data_size, o.data, b.sha
            \\FROM git_objects o LEFT JOIN git_objects b ON b.id = o.base_id
            \\WHERE o.sha = ?
        ) catch return DatabaseError.ReadFailed;
        defer stmt.reset();

        const sha = std.fmt.bytesToHex(oid, .lower);
        stmt.bindText(1, &sha);
        var results = stmt.execute();
        if (!(results.next() catch return DatabaseError.ReadFailed)) return null;

        const type_name = results.columnText(0) orelse return DatabaseError.ReadFailed;
        const data = results.columnBlob(3) orelse return DatabaseError.ReadFailed;
        var base: ?pack.Oid = null;
        if (results.columnText(4)) |base_sha| {
            base = undefined;
            _ = std.fmt.hexToBytes(&base.?, base_sha) catch return DatabaseError.ReadFailed;
        }
        return .{
            .object_type = std.meta.stringToEnum(ObjectType, type_name) orelse return DatabaseError.ReadFailed,
            .size = std.math.cast(u64, results.columnInt(1)) orelse return DatabaseError.ReadFailed,
            .base = base,
            .data_size = std.math.cast(u64, results.columnInt(2)) orelse return DatabaseError.ReadFailed,
            .data = allocator.dupe(u8, data) catch return DatabaseError.ReadFailed,
        };
    }

    /// How many deltas an object is made of
    pub fn countDeltas(self: *Self, oid: pack.Oid) DatabaseError!u32 {
        var stmt = self.db.prepare(
            \\WITH RECURSIVE chain (base_id) AS (
            \\    SELECT base_id FROM git_objects WHERE sha = ?
            \\    UNION ALL
            \\    SELECT o.base_id FROM chain JOIN git_objects o ON o.id = chain.base_id
            \\)
            \\SELECT count(base_id) FROM chain
        ) catch return DatabaseError.ReadFailed;
        defer stmt.finalize();

        const sha = std.fmt.bytesToHex(oid, .lower);
        stmt.bindText(1, &sha);
        var results = stmt.execute();
        if (!(results.next() catch return DatabaseError.ReadFailed)) return DatabaseError.ReadFailed;
        return std.math.cast(u32, results.columnInt(0)) orelse DatabaseError.ReadFailed;
    }

    /// Get total object count
    pub fn countObjects(self: *Self, allocator: std.mem.Allocator) DatabaseError!u64 {
        const count_str = (self.db.oneText(allocator, "SELECT COUNT(*) FROM git_objects", &[_][]const u8{}) catch return DatabaseError.ReadFailed) orelse return 0;
        defer allocator.free(count_str);

        return std.fmt.parseInt(u64, count_str, 10) catch return DatabaseError.ReadFailed;
    }
};


/// Reads whole objects, remembering recent ones since many are deltas of each other
pub const ObjectReader = struct {
    arena: std.heap.ArenaAllocator,
    objects: *ObjectDatabase,
    recent: std.AutoHashMapUnmanaged(pack.Oid, Object) = .empty,
    recent_bytes: usize = 0,

    pub const Object = struct { object_type: ObjectType, data: []const u8 };

    const MAX_BYTES = 96 * 1024 * 1024;

    pub fn init(allocator: std.mem.Allocator, objects: *ObjectDatabase) ObjectReader {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator), .objects = objects };
    }

    pub fn deinit(self: *ObjectReader) void {
        self.arena.deinit();
    }

    /// Let go of everything read so far, if there's a lot of it
    pub fn trim(self: *ObjectReader) void {
        if (self.recent_bytes < MAX_BYTES) return;
        self.recent = .empty;
        self.recent_bytes = 0;
        _ = self.arena.reset(.retain_capacity);
    }

    /// Null if the database doesn't have it. The data is good until `trim`.
    pub fn read(self: *ObjectReader, oid: pack.Oid) (DatabaseError || pack.PackError)!?Object {
        const allocator = self.arena.allocator();

        // Follow bases back to something whole
        const Delta = struct { oid: pack.Oid, stored: pack.Packed };
        var deltas = std.ArrayList(Delta).init(allocator);
        var next = oid;
        var object: Object = while (true) {
            if (self.recent.get(next)) |object| break object;
            const stored = try self.objects.readObject(allocator, next) orelse {
                return if (deltas.items.len == 0) null else DatabaseError.ReadFailed;
            };
            const base = stored.base orelse {
                const object = Object{ .object_type = stored.object_type, .data = try pack.inflate(allocator, stored.data, stored.size) };
                try self.remember(next, object);
                break object;
            };
            try deltas.append(.{ .oid = next, .stored = stored });
            next = base;
        };

        while (deltas.pop()) |delta| {
            const instructions = try pack.inflate(allocator, delta.stored.data, delta.stored.data_size);
            object.data = try pack.applyDelta(allocator, object.data, instructions);
            try self.remember(delta.oid, object);
        }
        return object;
    }

    fn remember(self: *ObjectReader, oid: pack.Oid, object: Object) error{OutOfMemory}!void {
        try self.recent.put(self.arena.allocator(), oid, object);
        self.recent_bytes += object.data.len;
    }
};


/// SQLite implementation for git refs storage
pub const RefDatabase = struct {
    db: *Database,

    const Self = @This();

    pub const Ref = struct {
        name: []const u8,
        sha: []const u8,
        ref_type: []const u8,
        /// The ref this one points to, if it's symbolic
        target: ?[]const u8 = null,

        pub fn deinit(self: Ref, allocator: std.mem.Allocator) void {
            if (self.target) |target| allocator.free(target);
            allocator.free(self.name);
            allocator.free(self.sha);
            allocator.free(self.ref_type);
        }
    };

    pub fn init(db: *Database) DatabaseError!Self {
        db.exec(refs_schema) catch return DatabaseError.InitializationFailed;
        return .{ .db = db };
    }

    /// Write a reference (regular or symbolic)
    pub fn writeRef(self: *Self, name: []const u8, value: []const u8, ref_type: []const u8) DatabaseError!void {
        if (std.mem.startsWith(u8, value, "ref: ")) {
            const target = value[5..];
            self.db.execParams("INSERT OR REPLACE INTO git_symbolic_refs (name, target) VALUES (?, ?)", &[_][]const u8{ name, target }) catch return DatabaseError.WriteFailed;
        } else {
            self.db.execParams("INSERT OR REPLACE INTO git_refs (name, sha, type) VALUES (?, ?, ?)", &[_][]const u8{ name, value, ref_type }) catch return DatabaseError.WriteFailed;
        }
    }

    /// Read reference SHA
    pub fn readRef(self: *Self, allocator: std.mem.Allocator, name: []const u8) DatabaseError!?[]const u8 {
        return self.db.oneText(allocator, "SELECT sha FROM git_refs WHERE name = ?", &[_][]const u8{name}) catch return DatabaseError.ReadFailed;
    }

    /// Iterate over all references (including symbolic refs resolved to their target SHA)
    pub fn iterateRefs(self: *Self, allocator: std.mem.Allocator) DatabaseError![]Ref {
        var refs = std.ArrayList(Ref).init(allocator);
        errdefer {
            for (refs.items) |ref| {
                ref.deinit(allocator);
            }
            refs.deinit();
        }

        // First, get all regular refs
        var stmt = self.db.prepare("SELECT name, sha, type FROM git_refs ORDER BY name") catch return DatabaseError.ReadFailed;
        defer stmt.finalize();
        var results = stmt.execute();

        while (results.next() catch return DatabaseError.ReadFailed) {
            const name = results.columnText(0) orelse continue;
            const sha = results.columnText(1) orelse continue;
            const ref_type = results.columnText(2) orelse continue;

            refs.append(Ref{
                .name = allocator.dupe(u8, name) catch return DatabaseError.ReadFailed,
                .sha = allocator.dupe(u8, sha) catch return DatabaseError.ReadFailed,
                .ref_type = allocator.dupe(u8, ref_type) catch return DatabaseError.ReadFailed,
            }) catch return DatabaseError.ReadFailed;
        }

        // Then, get symbolic refs and resolve them to their target SHA
        var symref_stmt = self.db.prepare("SELECT s.name, r.sha, 'symbolic', s.target FROM git_symbolic_refs s JOIN git_refs r ON s.target = r.name ORDER BY s.name") catch return DatabaseError.ReadFailed;
        defer symref_stmt.finalize();
        var symref_results = symref_stmt.execute();

        while (symref_results.next() catch return DatabaseError.ReadFailed) {
            const name = symref_results.columnText(0) orelse continue;
            const sha = symref_results.columnText(1) orelse continue;
            const ref_type = symref_results.columnText(2) orelse continue;
            const target = symref_results.columnText(3) orelse continue;

            refs.append(Ref{
                .name = allocator.dupe(u8, name) catch return DatabaseError.ReadFailed,
                .sha = allocator.dupe(u8, sha) catch return DatabaseError.ReadFailed,
                .ref_type = allocator.dupe(u8, ref_type) catch return DatabaseError.ReadFailed,
                .target = allocator.dupe(u8, target) catch return DatabaseError.ReadFailed,
            }) catch return DatabaseError.ReadFailed;
        }

        return refs.toOwnedSlice() catch return DatabaseError.ReadFailed;
    }

    /// Find a ref that can't exist beside `name`, like refs/heads/a and refs/heads/a/b
    pub fn findConflict(self: *Self, allocator: std.mem.Allocator, name: []const u8) DatabaseError!?[]const u8 {
        return self.db.oneText(allocator,
            \\SELECT name FROM git_refs
            \\WHERE substr(name, 1, length(?1) + 1) = ?1 || '/'
            \\   OR substr(?1, 1, length(name) + 1) = name || '/'
        , &[_][]const u8{name}) catch return DatabaseError.ReadFailed;
    }

    /// Delete a reference
    pub fn deleteRef(self: *Self, name: []const u8) DatabaseError!void {
        self.db.execParams("DELETE FROM git_refs WHERE name = ?", &[_][]const u8{name}) catch return DatabaseError.WriteFailed;
    }

    /// Make sure HEAD points to a branch, if there are any. Prefers `first`, then `second`.
    pub fn ensureHead(self: *Self, first: []const u8, second: []const u8) DatabaseError!void {
        self.db.execParams(
            \\INSERT OR REPLACE INTO git_symbolic_refs (name, target)
            \\SELECT 'HEAD', name FROM git_refs
            \\WHERE name GLOB 'refs/heads/*' AND NOT EXISTS (
            \\    SELECT 1 FROM git_symbolic_refs s JOIN git_refs r ON r.name = s.target WHERE s.name = 'HEAD'
            \\)
            \\ORDER BY name = ?1 DESC, name = ?2 DESC, name LIMIT 1
        , &[_][]const u8{ first, second }) catch return DatabaseError.WriteFailed;
    }

};


// ---

const testing = std.testing;

test "Database open and close" {
    const allocator = testing.allocator;
    var db = try Database.open(allocator, ":memory:");
    defer db.close();
    
    // Just verify that the database was opened successfully by testing a basic operation
    try db.exec("CREATE TABLE test (id INTEGER)");
}

test "ConfigDatabase set and get" {
    const allocator = testing.allocator;
    var db = try Database.open(allocator, ":memory:");
    defer db.close();

    var config_db = try ConfigDatabase.init(&db);

    try config_db.writeConfig("user.name", "John Doe");
    const result = try config_db.readConfig(allocator, "user.name");
    defer if (result) |r| allocator.free(r);

    try testing.expect(result != null);
    try testing.expectEqualStrings("John Doe", result.?);
}

test "ConfigDatabase get non-existent key" {
    const allocator = testing.allocator;
    var db = try Database.open(allocator, ":memory:");
    defer db.close();

    var config_db = try ConfigDatabase.init(&db);

    const result = try config_db.readConfig(allocator, "non.existent");
    try testing.expect(result == null);
}

test "ConfigDatabase listAll" {
    const allocator = testing.allocator;
    var db = try Database.open(allocator, ":memory:");
    defer db.close();

    var config_db = try ConfigDatabase.init(&db);

    try config_db.writeConfig("core.editor", "vim");
    try config_db.writeConfig("user.name", "Jane");

    const entries = try config_db.iterateConfig(allocator);
    defer {
        for (entries) |entry| {
            entry.deinit(allocator);
        }
        allocator.free(entries);
    }

    try testing.expect(entries.len == 2);
    try testing.expectEqualStrings("core.editor", entries[0].key);
    try testing.expectEqualStrings("vim", entries[0].value);
    try testing.expectEqualStrings("user.name", entries[1].key);
    try testing.expectEqualStrings("Jane", entries[1].value);
}

test "ObjectReader reads whole objects and deltas" {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var db = try Database.open(allocator, ":memory:");
    defer db.close();
    var object_db = try ObjectDatabase.init(&db);
    defer object_db.deinit();

    const empty = [_]u8{0xe} ** 20;
    const whole = [_]u8{0xa} ** 20;
    const delta = [_]u8{0xb} ** 20;
    const missing = [_]u8{0xc} ** 20;
    const instructions = "\x0b\x08\x91\x06\x05\x03abc";
    const stored_delta = pack.Packed{
        .object_type = .blob,
        .size = 8,
        .base = whole,
        .data_size = instructions.len,
        .data = try pack.deflate(arena.allocator(), instructions),
    };

    try testing.expectError(DatabaseError.WriteFailed, object_db.writeObject(delta, stored_delta));
    try db.exec("DELETE FROM git_objects");
    for ([_]pack.Oid{ empty, whole }, [_][]const u8{ "", "hello world" }) |oid, data| {
        try object_db.writeObject(oid, .{
            .object_type = .blob,
            .size = data.len,
            .base = null,
            .data_size = data.len,
            .data = try pack.deflate(arena.allocator(), data),
        });
    }
    try object_db.writeObject(delta, stored_delta);
    try testing.expect(try object_db.hasObject("0a" ** 20));
    try testing.expectEqual(0, try object_db.countDeltas(whole));
    try testing.expectEqual(1, try object_db.countDeltas(delta));

    var reader = ObjectReader.init(allocator, &object_db);
    defer reader.deinit();
    try testing.expectEqualStrings("worldabc", (try reader.read(delta)).?.data);
    try testing.expectEqualStrings("hello world", (try reader.read(whole)).?.data);
    try testing.expectEqualStrings("", (try reader.read(empty)).?.data);
    try testing.expect(try reader.read(missing) == null);
}

test "ObjectDatabase refuses an old database" {
    const allocator = testing.allocator;
    var db = try Database.open(allocator, ":memory:");
    defer db.close();
    try db.exec("CREATE TABLE git_objects (sha TEXT PRIMARY KEY, type TEXT NOT NULL, data BLOB NOT NULL)");
    try testing.expectError(DatabaseError.OldDatabase, ObjectDatabase.init(&db));
}

test "RefDatabase setRef and getRef" {
    const allocator = testing.allocator;
    var db = try Database.open(allocator, ":memory:");
    defer db.close();

    var ref_db = try RefDatabase.init(&db);

    const ref_name = "refs/heads/main";
    const sha = "abc123def456789";
    const ref_type = "branch";

    try ref_db.writeRef(ref_name, sha, ref_type);

    const result = try ref_db.readRef(allocator, ref_name);
    defer if (result) |r| allocator.free(r);

    try testing.expect(result != null);
    try testing.expectEqualStrings(sha, result.?);
}


test "RefDatabase listRefs includes symbolic refs resolved to SHA" {
    const allocator = testing.allocator;
    var db = try Database.open(allocator, ":memory:");
    defer db.close();

    var ref_db = try RefDatabase.init(&db);

    // Add a regular ref
    const ref_name = "refs/heads/main";
    const sha = "abc123def456789";
    try ref_db.writeRef(ref_name, sha, "branch");

    // Add a symbolic ref pointing to the regular ref
    const symbolic_name = "HEAD";
    try ref_db.writeRef(symbolic_name, "ref: refs/heads/main", "symbolic");

    // List all refs
    const refs = try ref_db.iterateRefs(allocator);
    defer {
        for (refs) |ref| {
            ref.deinit(allocator);
        }
        allocator.free(refs);
    }

    // Should have 2 refs: the regular ref and the symbolic ref resolved to same SHA
    try testing.expect(refs.len == 2);
    
    // Find HEAD in the results
    var head_found = false;
    var main_found = false;
    for (refs) |ref| {
        if (std.mem.eql(u8, ref.name, "HEAD")) {
            head_found = true;
            try testing.expectEqualStrings(sha, ref.sha); // HEAD should resolve to same SHA as main
            try testing.expectEqualStrings("symbolic", ref.ref_type);
        } else if (std.mem.eql(u8, ref.name, "refs/heads/main")) {
            main_found = true;
            try testing.expectEqualStrings(sha, ref.sha);
            try testing.expectEqualStrings("branch", ref.ref_type);
        }
    }
    
    try testing.expect(head_found);
    try testing.expect(main_found);
}