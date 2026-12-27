/// Moves objects between git and the database in the form git packs them: compressed, and often
/// as a delta, the difference from a similar object. See gitformat-pack(5).
const std = @import("std");
const git = @import("git.zig");
const c = git.c;
const Sha1 = std.crypto.hash.Sha1;

// ---

pub const PackError = error{ PackFailed, OutOfMemory };

pub const Oid = [20]u8;

/// An object as it's packed and stored
pub const Packed = struct {
    object_type: git.ObjectType,
    /// Uncompressed size of the object itself
    size: u64,
    /// The object that a delta applies to. Null if `data` is the whole object.
    base: ?Oid,
    /// Uncompressed size of `data`
    data_size: u64,
    /// Compressed with zlib
    data: []const u8,
};

// ---

/// A pack that git made, read through its index
pub const PackReader = struct {
    allocator: std.mem.Allocator,
    dir: std.fs.Dir,
    dir_name: [DIR_PREFIX.len + 16]u8,
    pack: []align(std.heap.page_size_min) const u8,
    entries: []Entry,
    by_oid: std.AutoHashMapUnmanaged(Oid, u32) = .empty,

    // Git clears out directories named like this if we're interrupted
    const DIR_PREFIX = "tmp_objdir-sqlite-";

    const Entry = struct { oid: Oid, offset: u64, end: u64 };

    /// Have git pack `list`, lines of `<sha> <file name>` or `-<sha>` for a commit the other
    /// side has, whose files make good bases for deltas.
    pub fn create(allocator: std.mem.Allocator, repo: *git.RawRepository, list: []const u8) PackError!PackReader {
        var path: c.git_buf = std.mem.zeroes(c.git_buf);
        if (c.git_repository_item_path(&path, repo.repo, c.GIT_REPOSITORY_ITEM_OBJECTS) < 0) return error.PackFailed;
        defer c.git_buf_dispose(&path);

        const objects_path = std.mem.span(path.ptr);
        var dir = std.fs.cwd().openDir(objects_path, .{}) catch return error.PackFailed;
        errdefer dir.close();

        var self = PackReader{ .allocator = allocator, .dir = dir, .dir_name = undefined, .pack = &.{}, .entries = &.{} };
        _ = std.fmt.bufPrint(&self.dir_name, DIR_PREFIX ++ "{x:0>16}", .{std.crypto.random.int(u64)}) catch unreachable;
        dir.makeDir(&self.dir_name) catch return error.PackFailed;
        errdefer dir.deleteTree(&self.dir_name) catch {};

        const base_name = try std.fs.path.join(allocator, &.{ objects_path, &self.dir_name, "p" });
        defer allocator.free(base_name);
        const checksum = try runGit(allocator, &.{ "git", "pack-objects", "-q", "--index-version=2", base_name }, list);
        defer allocator.free(checksum);

        const pack_name = try std.fmt.allocPrint(allocator, "{s}/p-{s}.pack", .{ self.dir_name, std.mem.trim(u8, checksum, "\n") });
        defer allocator.free(pack_name);
        self.pack = mapFile(dir, pack_name) catch return error.PackFailed;
        errdefer std.posix.munmap(self.pack);

        const index_name = try std.fmt.allocPrint(allocator, "{s}.idx", .{pack_name[0 .. pack_name.len - 5]});
        defer allocator.free(index_name);
        const index = mapFile(dir, index_name) catch return error.PackFailed;
        defer std.posix.munmap(index);
        try self.readIndex(index);
        return self;
    }

    pub fn deinit(self: *PackReader) void {
        self.by_oid.deinit(self.allocator);
        self.allocator.free(self.entries);
        std.posix.munmap(self.pack);
        self.dir.deleteTree(&self.dir_name) catch {};
        self.dir.close();
    }

    pub fn find(self: *const PackReader, oid: Oid) ?u32 {
        return self.by_oid.get(oid);
    }

    /// Read an entry. A delta's type is its base's, so it comes back as `null`.
    pub fn read(self: *const PackReader, index: u32) PackError!struct { ?git.ObjectType, Packed } {
        const entry = self.entries[index];
        const bytes = self.pack[entry.offset..entry.end];

        // Four bits of size beside the type, then seven at a time
        var position: usize = 0;
        var size: u64 = bytes[0] & 0xf;
        var shift: u6 = 4;
        while (bytes[position] & 0x80 != 0) {
            position += 1;
            if (position >= bytes.len or shift > 57) return error.PackFailed;
            size |= @as(u64, bytes[position] & 0x7f) << shift;
            shift += 7;
        }
        position += 1;

        const type_id: c.git_object_t = (bytes[0] >> 4) & 7;
        if (type_id != c.GIT_OBJECT_REF_DELTA) {
            const object_type = git.ObjectType.fromId(type_id) orelse return error.PackFailed;
            return .{ object_type, .{ .object_type = object_type, .size = size, .base = null, .data_size = size, .data = bytes[position..] } };
        }

        if (bytes.len < position + 20) return error.PackFailed;
        const data = bytes[position + 20 ..];
        // A delta starts with the size of its base, then of its result
        var start: [20]u8 = undefined;
        const got = try inflateStart(data, &start);
        var header = Varints{ .data = start[0..got] };
        _ = try header.next();
        return .{ null, .{
            .object_type = undefined,
            .size = try header.next(),
            .base = bytes[position..][0..20].*,
            .data_size = size,
            .data = data,
        } };
    }

    fn readIndex(self: *PackReader, index: []const u8) PackError!void {
        const FANOUT = 8;
        const OIDS = FANOUT + 256 * 4;
        if (index.len < OIDS or !std.mem.eql(u8, index[0..8], "\xfftOc\x00\x00\x00\x02")) return error.PackFailed;
        const count: usize = std.mem.readInt(u32, index[OIDS - 4 ..][0..4], .big);
        const offsets = OIDS + count * 24;
        const large_offsets = offsets + count * 4;
        if (index.len < large_offsets + 40) return error.PackFailed;

        self.entries = try self.allocator.alloc(Entry, count);
        errdefer self.allocator.free(self.entries);
        for (self.entries, 0..) |*entry, i| {
            const offset = std.mem.readInt(u32, index[offsets + i * 4 ..][0..4], .big);
            entry.* = .{ .oid = index[OIDS + i * 20 ..][0..20].*, .end = undefined, .offset = offset };
            if (offset & 0x8000_0000 != 0) {
                const position = large_offsets + @as(usize, offset & 0x7fff_ffff) * 8;
                if (index.len < position + 48) return error.PackFailed;
                entry.offset = std.mem.readInt(u64, index[position..][0..8], .big);
            }
        }

        std.mem.sort(Entry, self.entries, {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return a.offset < b.offset;
            }
        }.lessThan);
        try self.by_oid.ensureTotalCapacity(self.allocator, @intCast(count));
        for (self.entries, 0..) |*entry, i| {
            entry.end = if (i + 1 < count) self.entries[i + 1].offset else self.pack.len - 20;
            if (entry.offset >= entry.end or entry.end > self.pack.len) return error.PackFailed;
            self.by_oid.putAssumeCapacity(entry.oid, @intCast(i));
        }
    }
};

fn mapFile(dir: std.fs.Dir, name: []const u8) ![]align(std.heap.page_size_min) const u8 {
    const file = try dir.openFile(name, .{});
    defer file.close();
    const size = (try file.stat()).size;
    if (size < 32) return error.TooShort;
    return std.posix.mmap(null, size, std.posix.PROT.READ, .{ .TYPE = .PRIVATE }, file.handle, 0);
}

// ---

/// Below this many objects, have git write a file each, so small fetches don't pile up packs
const LOOSE_LIMIT = 100;

/// Hands objects to git, which checks and stores them
pub const PackWriter = struct {
    child: std.process.Child,
    allocator: std.mem.Allocator,
    buffer: std.ArrayListUnmanaged(u8) = .empty,
    hash: Sha1 = Sha1.init(.{}),
    running: bool = true,

    const FLUSH_SIZE = 256 * 1024;

    pub fn init(allocator: std.mem.Allocator, count: usize) PackError!PackWriter {
        const total = std.math.cast(u32, count) orelse return error.PackFailed;
        const argv: []const []const u8 = if (count < LOOSE_LIMIT)
            &.{ "git", "unpack-objects", "-q" }
        else
            &.{ "git", "index-pack", "--stdin", "--fix-thin" };

        var child = std.process.Child.init(argv, allocator);
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = .Ignore; // Ours goes to git
        child.spawn() catch return error.PackFailed;

        var self = PackWriter{ .child = child, .allocator = allocator };
        errdefer self.deinit();
        const writer = self.buffer.writer(allocator);
        try writer.writeAll("PACK\x00\x00\x00\x02");
        try writer.writeInt(u32, total, .big);
        return self;
    }

    pub fn deinit(self: *PackWriter) void {
        if (self.running) _ = self.child.kill() catch {};
        self.buffer.deinit(self.allocator);
    }

    pub fn add(self: *PackWriter, object: Packed) PackError!void {
        const type_id: c.git_object_t = if (object.base == null) object.object_type.id() else c.GIT_OBJECT_REF_DELTA;
        var size = object.data_size;
        var byte: u8 = @intCast((@as(u64, @intCast(type_id)) << 4) | (size & 0xf));
        size >>= 4;
        while (size > 0) : (size >>= 7) {
            try self.buffer.append(self.allocator, byte | 0x80);
            byte = @intCast(size & 0x7f);
        }
        try self.buffer.append(self.allocator, byte);
        if (object.base) |base| try self.buffer.appendSlice(self.allocator, &base);
        try self.buffer.appendSlice(self.allocator, object.data);
        if (self.buffer.items.len >= FLUSH_SIZE) try self.flush();
    }

    pub fn finish(self: *PackWriter) PackError!void {
        try self.flush();
        const stdin = self.child.stdin.?;
        stdin.writeAll(&self.hash.finalResult()) catch return error.PackFailed;
        stdin.close();
        self.child.stdin = null;
        self.running = false;
        const term = self.child.wait() catch return error.PackFailed;
        if (term != .Exited or term.Exited != 0) return error.PackFailed;
    }

    fn flush(self: *PackWriter) PackError!void {
        self.hash.update(self.buffer.items);
        self.child.stdin.?.writeAll(self.buffer.items) catch return error.PackFailed;
        self.buffer.clearRetainingCapacity();
    }
};

// ---

/// Run git with `input`, and return what it prints
fn runGit(allocator: std.mem.Allocator, argv: []const []const u8, input: []const u8) PackError![]const u8 {
    var child = std.process.Child.init(argv, allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.spawn() catch return error.PackFailed;
    var running = true;
    defer if (running) {
        _ = child.kill() catch {};
    };

    // Git reads all of its input before it prints, so this can't deadlock
    child.stdin.?.writeAll(input) catch return error.PackFailed;
    child.stdin.?.close();
    child.stdin = null;
    const output = child.stdout.?.readToEndAlloc(allocator, 1024 * 1024) catch return error.PackFailed;
    errdefer allocator.free(output);
    running = false;
    const term = child.wait() catch return error.PackFailed;
    if (term != .Exited or term.Exited != 0) return error.PackFailed;
    return output;
}

// ---

/// Zlib counts in 32 bits, so bigger objects take a few calls
const MAX_ZLIB_CHUNK = 1 << 30;

pub fn inflate(allocator: std.mem.Allocator, data: []const u8, size: u64) PackError![]u8 {
    const result = try allocator.alloc(u8, std.math.cast(usize, size) orelse return error.PackFailed);
    errdefer allocator.free(result);
    var stream = std.mem.zeroes(c.z_stream);
    if (c.inflateInit_(&stream, c.zlibVersion(), @sizeOf(c.z_stream)) != c.Z_OK) return error.PackFailed;
    defer _ = c.inflateEnd(&stream);

    // One spare byte at the end, to notice data that's longer than it should be
    var spare: [1]u8 = undefined;
    var input = data;
    var output = result;
    while (true) {
        const out = if (output.len > 0) output else &spare;
        const in_size: c_uint = @intCast(@min(input.len, MAX_ZLIB_CHUNK));
        const out_size: c_uint = @intCast(@min(out.len, MAX_ZLIB_CHUNK));
        stream.next_in = @constCast(input.ptr);
        stream.avail_in = in_size;
        stream.next_out = out.ptr;
        stream.avail_out = out_size;
        const status = c.inflate(&stream, c.Z_NO_FLUSH);
        input = input[in_size - stream.avail_in ..];
        const written = out_size - stream.avail_out;
        if (written > output.len) return error.PackFailed;
        output = output[written..];
        switch (status) {
            c.Z_OK => {},
            c.Z_STREAM_END => return if (output.len == 0) result else error.PackFailed,
            else => return error.PackFailed,
        }
    }
}

pub fn deflate(allocator: std.mem.Allocator, data: []const u8) PackError![]const u8 {
    var stream = std.mem.zeroes(c.z_stream);
    if (c.deflateInit_(&stream, c.Z_DEFAULT_COMPRESSION, c.zlibVersion(), @sizeOf(c.z_stream)) != c.Z_OK) return error.PackFailed;
    defer _ = c.deflateEnd(&stream);

    const buffer = try allocator.alloc(u8, c.deflateBound(&stream, @intCast(data.len)));
    errdefer allocator.free(buffer);
    var input = data;
    var output = buffer;
    while (true) {
        const in_size: c_uint = @intCast(@min(input.len, MAX_ZLIB_CHUNK));
        const out_size: c_uint = @intCast(@min(output.len, MAX_ZLIB_CHUNK));
        stream.next_in = @constCast(input.ptr);
        stream.avail_in = in_size;
        stream.next_out = output.ptr;
        stream.avail_out = out_size;
        const status = c.deflate(&stream, if (in_size == input.len) c.Z_FINISH else c.Z_NO_FLUSH);
        input = input[in_size - stream.avail_in ..];
        output = output[out_size - stream.avail_out ..];
        switch (status) {
            c.Z_OK => {},
            c.Z_STREAM_END => return buffer[0 .. buffer.len - output.len],
            else => return error.PackFailed,
        }
    }
}

/// Fill `output` with the first bytes, and return how many there were
fn inflateStart(data: []const u8, output: []u8) PackError!usize {
    var stream = std.mem.zeroes(c.z_stream);
    if (c.inflateInit_(&stream, c.zlibVersion(), @sizeOf(c.z_stream)) != c.Z_OK) return error.PackFailed;
    defer _ = c.inflateEnd(&stream);
    stream.next_in = @constCast(data.ptr);
    stream.avail_in = @intCast(@min(data.len, 4096));
    stream.next_out = output.ptr;
    stream.avail_out = @intCast(output.len);
    return switch (c.inflate(&stream, c.Z_SYNC_FLUSH)) {
        c.Z_OK, c.Z_STREAM_END, c.Z_BUF_ERROR => output.len - stream.avail_out,
        else => error.PackFailed,
    };
}

const Varints = struct {
    data: []const u8,

    fn next(self: *Varints) PackError!u64 {
        var value: u64 = 0;
        var shift: u6 = 0;
        for (self.data, 1..) |byte, used| {
            if (shift > 56) return error.PackFailed;
            value |= @as(u64, byte & 0x7f) << shift;
            shift += 7;
            if (byte & 0x80 == 0) {
                self.data = self.data[used..];
                return value;
            }
        }
        return error.PackFailed;
    }
};

pub fn applyDelta(allocator: std.mem.Allocator, base: []const u8, delta: []const u8) PackError![]u8 {
    var header = Varints{ .data = delta };
    if (try header.next() != base.len) return error.PackFailed;
    const result = try allocator.alloc(u8, std.math.cast(usize, try header.next()) orelse return error.PackFailed);
    errdefer allocator.free(result);

    const code = header.data;
    var in: usize = 0;
    var out: usize = 0;
    while (in < code.len) {
        const instruction = code[in];
        in += 1;
        if (instruction & 0x80 != 0) {
            // Copy from the base. Each set bit says a byte of the offset or length follows.
            var fields = [_]u8{0} ** 7;
            for (&fields, 0..) |*field, bit| {
                if (instruction & (@as(u8, 1) << @intCast(bit)) == 0) continue;
                if (in >= code.len) return error.PackFailed;
                field.* = code[in];
                in += 1;
            }
            const offset: usize = std.mem.readInt(u32, fields[0..4], .little);
            var len: usize = std.mem.readInt(u24, fields[4..7], .little);
            if (len == 0) len = 0x10000;
            if (offset + len > base.len or out + len > result.len) return error.PackFailed;
            @memcpy(result[out..][0..len], base[offset..][0..len]);
            out += len;
        } else {
            // Insert bytes from the delta. Zero is reserved.
            const len: usize = instruction;
            if (len == 0 or in + len > code.len or out + len > result.len) return error.PackFailed;
            @memcpy(result[out..][0..len], code[in..][0..len]);
            in += len;
            out += len;
        }
    }
    if (out != result.len) return error.PackFailed;
    return result;
}

// ---

const testing = std.testing;

test "applyDelta copies and inserts" {
    const allocator = testing.allocator;
    // Base of 11, result of 8: copy 5 from 6, insert "abc"
    const result = try applyDelta(allocator, "hello world", "\x0b\x08\x91\x06\x05\x03abc");
    defer allocator.free(result);
    try testing.expectEqualStrings("worldabc", result);

    const bad = [_][]const u8{
        "", // No sizes
        "\x0a\x08\x91\x06\x05\x03abc", // Wrong base
        "\x0b\x08\x91\x07\x05\x03abc", // Copy past the end of the base
        "\x0b\x07\x91\x06\x05\x03abc", // Longer than it says
        "\x0b\x09\x91\x06\x05\x03abc", // Shorter than it says
        "\x0b\x08\x91\x06\x05\x04abc", // Insert past the end of the delta
        "\x0b\x08\x00", // Reserved
    };
    for (bad) |delta| try testing.expectError(error.PackFailed, applyDelta(allocator, "hello world", delta));
}

test "inflate undoes deflate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const u8{ "", "a", "hello " ** 100 }) |data| {
        const compressed = try deflate(allocator, data);
        try testing.expectEqualStrings(data, try inflate(allocator, compressed, data.len));
        try testing.expectError(error.PackFailed, inflate(allocator, compressed, data.len + 1));
    }
}

test "inflate only accepts the size it's told" {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "a", "hello" ** 5000 }) |data| {
        const compressed = try deflate(arena.allocator(), data);
        const result = try inflate(allocator, compressed, data.len);
        defer allocator.free(result);
        try testing.expectEqualStrings(data, result);
        try testing.expectError(error.PackFailed, inflate(allocator, compressed, data.len + 1));
        if (data.len > 0) try testing.expectError(error.PackFailed, inflate(allocator, compressed, data.len - 1));
        try testing.expectError(error.PackFailed, inflate(allocator, compressed[0 .. compressed.len - 1], data.len));
    }
}
