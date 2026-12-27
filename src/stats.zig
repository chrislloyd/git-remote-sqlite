const std = @import("std");

// ---

/// Objects touched by this process. Unlike time, these don't vary by machine.
pub const Stats = struct {
    db_checked: u64 = 0,
    db_read: u64 = 0,
    db_written: u64 = 0,
    repo_read: u64 = 0,
    repo_written: u64 = 0,
};

pub var stats: Stats = .{};

/// Append the counts as a line of JSON to the file named by GIT_REMOTE_SQLITE_STATS
pub fn write(path: []const u8) !void {
    const file = try std.fs.cwd().createFile(path, .{ .truncate = false });
    defer file.close();
    try file.seekFromEnd(0);
    try std.json.stringify(stats, .{}, file.writer());
    try file.writeAll("\n");
}
