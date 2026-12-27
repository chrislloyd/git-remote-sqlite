/// See gitformat-pack(5)
const std = @import("std");
const git = @import("git.zig");
const stats = &@import("stats.zig").stats;
const c = git.c;
const Sha1 = std.crypto.hash.Sha1;

// ---

pub const PackError = error{ PackWriteFailed, WrongSha } || git.GitError;

pub const Object = struct {
    oid: [20]u8,
    object_type: c.git_object_t,
    data: []const u8,
};

/// Writes objects into a repository as one pack and its index. Quicker than a file each, and
/// than libgit2's indexer, since checking and compressing objects is spread over every core.
pub const PackWriter = struct {
    allocator: std.mem.Allocator,
    dir: std.fs.Dir,
    file: std.fs.File,
    temporary_name: [18]u8,
    finished: bool = false,
    hash: Sha1 = Sha1.init(.{}),
    offset: u64 = 0,
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    pool: *std.Thread.Pool,

    const Entry = struct { oid: [20]u8, crc: u32, offset: u64 };

    pub fn init(allocator: std.mem.Allocator, repo: *git.RawRepository, count: usize) PackError!PackWriter {
        const total = std.math.cast(u32, count) orelse return error.PackWriteFailed;

        var path: c.git_buf = std.mem.zeroes(c.git_buf);
        if (c.git_repository_item_path(&path, repo.repo, c.GIT_REPOSITORY_ITEM_OBJECTS) < 0) return error.PackWriteFailed;
        defer c.git_buf_dispose(&path);
        var objects_dir = std.fs.cwd().openDir(std.mem.span(path.ptr), .{}) catch return error.PackWriteFailed;
        defer objects_dir.close();
        var dir = objects_dir.makeOpenPath("pack", .{}) catch return error.PackWriteFailed;
        errdefer dir.close();

        // Git cleans up files named like this if we're interrupted
        var name: [18]u8 = undefined;
        _ = std.fmt.bufPrint(&name, "tmp_pack_{x:0>9}", .{std.crypto.random.int(u36)}) catch unreachable;
        const file = dir.createFile(&name, .{ .exclusive = true, .mode = 0o444 }) catch return error.PackWriteFailed;
        errdefer {
            file.close();
            dir.deleteFile(&name) catch {};
        }

        const pool = try allocator.create(std.Thread.Pool);
        errdefer allocator.destroy(pool);
        pool.init(.{ .allocator = std.heap.c_allocator }) catch return error.PackWriteFailed;
        errdefer pool.deinit();

        var self = PackWriter{ .allocator = allocator, .dir = dir, .file = file, .temporary_name = name, .pool = pool };
        var header = "PACK\x00\x00\x00\x02\x00\x00\x00\x00".*;
        std.mem.writeInt(u32, header[8..12], total, .big);
        try self.write(&header);
        return self;
    }

    pub fn deinit(self: *PackWriter) void {
        self.pool.deinit();
        self.allocator.destroy(self.pool);
        self.file.close();
        if (!self.finished) self.dir.deleteFile(&self.temporary_name) catch {};
        self.dir.close();
        self.entries.deinit(self.allocator);
    }

    /// Add objects, checking that each matches its SHA. Bigger batches make better use of cores.
    pub fn add(self: *PackWriter, scratch: std.mem.Allocator, objects: []const Object) PackError!void {
        const outputs = try scratch.alloc(Output, objects.len);
        for (objects, outputs) |object, *output| {
            output.* = .{ .buffer = try scratch.alloc(u8, MAX_HEADER + c.compressBound(object.data.len)) };
        }

        var next = std.atomic.Value(usize).init(0);
        var group: std.Thread.WaitGroup = .{};
        for (0..@min(self.pool.threads.len, objects.len)) |_| {
            self.pool.spawnWg(&group, encodeAll, .{ objects, outputs, &next });
        }
        encodeAll(objects, outputs, &next);
        self.pool.waitAndWork(&group);

        for (objects, outputs) |object, output| {
            if (output.failure) |failure| return failure;
            const encoded = output.buffer[0..output.len];
            try self.entries.append(self.allocator, .{ .oid = object.oid, .crc = output.crc, .offset = self.offset });
            try self.write(encoded);
            stats.repo_written += 1;
        }
    }

    /// Put the pack in place. Nothing sees its objects until the index is there too.
    pub fn finish(self: *PackWriter) PackError!void {
        const checksum = self.hash.finalResult();
        self.file.writeAll(&checksum) catch return error.PackWriteFailed;
        self.file.sync() catch return error.PackWriteFailed;

        var pack_name: [50]u8 = undefined;
        _ = std.fmt.bufPrint(&pack_name, "pack-{s}.pack", .{std.fmt.bytesToHex(checksum, .lower)}) catch unreachable;
        var index_name = pack_name[0..49].*;
        @memcpy(index_name[45..], ".idx");
        var temporary_index = self.temporary_name;
        @memcpy(temporary_index[0..9], "tmp_idx__");

        self.writeIndex(&temporary_index, checksum) catch {
            self.dir.deleteFile(&temporary_index) catch {};
            return error.PackWriteFailed;
        };
        errdefer self.dir.deleteFile(&temporary_index) catch {};
        self.dir.rename(&self.temporary_name, &pack_name) catch return error.PackWriteFailed;
        self.finished = true;
        self.dir.rename(&temporary_index, &index_name) catch return error.PackWriteFailed;
    }

    fn write(self: *PackWriter, data: []const u8) PackError!void {
        self.file.writeAll(data) catch return error.PackWriteFailed;
        self.hash.update(data);
        self.offset += data.len;
    }

    fn writeIndex(self: *PackWriter, name: []const u8, pack_checksum: [20]u8) !void {
        const entries = self.entries.items;
        std.mem.sort(Entry, entries, {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return std.mem.order(u8, &a.oid, &b.oid) == .lt;
            }
        }.lessThan);

        var index = std.ArrayList(u8).init(self.allocator);
        defer index.deinit();
        const writer = index.writer();
        try writer.writeAll("\xfftOc\x00\x00\x00\x02");

        var fanout = [_]u32{0} ** 256;
        for (entries) |entry| fanout[entry.oid[0]] += 1;
        var total: u32 = 0;
        for (fanout) |count| {
            total += count;
            try writer.writeInt(u32, total, .big);
        }
        for (entries) |entry| try writer.writeAll(&entry.oid);
        for (entries) |entry| try writer.writeInt(u32, entry.crc, .big);

        // Offsets past 2 GB go in a second table
        const LARGE = 1 << 31;
        var large: u32 = 0;
        for (entries) |entry| {
            if (entry.offset < LARGE) {
                try writer.writeInt(u32, @intCast(entry.offset), .big);
            } else {
                try writer.writeInt(u32, LARGE | large, .big);
                large += 1;
            }
        }
        for (entries) |entry| if (entry.offset >= LARGE) try writer.writeInt(u64, entry.offset, .big);

        try writer.writeAll(&pack_checksum);
        var checksum: [20]u8 = undefined;
        Sha1.hash(index.items, &checksum, .{});
        try writer.writeAll(&checksum);

        const file = try self.dir.createFile(name, .{ .exclusive = true, .mode = 0o444 });
        defer file.close();
        try file.writeAll(index.items);
        try file.sync();
    }
};

// ---

/// Type and size, in as many bytes as a 64-bit size could take
const MAX_HEADER = 10;

const Output = struct {
    buffer: []u8,
    len: usize = 0,
    crc: u32 = 0,
    failure: ?PackError = null,
};

fn encodeAll(objects: []const Object, outputs: []Output, next: *std.atomic.Value(usize)) void {
    while (true) {
        const i = next.fetchAdd(1, .monotonic);
        if (i >= objects.len) return;
        encode(objects[i], &outputs[i]) catch |err| {
            outputs[i].failure = err;
        };
    }
}

fn encode(object: Object, output: *Output) PackError!void {
    var oid: c.git_oid = undefined;
    if (c.git_odb_hash(&oid, object.data.ptr, object.data.len, object.object_type) < 0) return error.ObjectReadFailed;
    if (!std.mem.eql(u8, &oid.id, &object.oid)) return error.WrongSha;

    // Four bits of size beside the type, then seven at a time
    var size = object.data.len;
    var len: usize = 0;
    output.buffer[0] = @intCast((@as(usize, @intCast(object.object_type)) << 4) | (size & 0xf));
    size >>= 4;
    while (size > 0) : (size >>= 7) {
        output.buffer[len] |= 0x80;
        len += 1;
        output.buffer[len] = @intCast(size & 0x7f);
    }
    len += 1;

    var compressed: c.uLongf = @intCast(output.buffer.len - len);
    if (c.compress2(output.buffer.ptr + len, &compressed, object.data.ptr, object.data.len, c.Z_BEST_SPEED) != c.Z_OK) return error.PackWriteFailed;
    output.len = len + compressed;
    output.crc = std.hash.crc.Crc32.hash(output.buffer[0..output.len]);
}
