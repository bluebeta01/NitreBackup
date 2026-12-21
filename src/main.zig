const std = @import("std");
const ndb = @import("nitredb2.zig");
const Io = std.Io;
const NodePage = @import("nodepage.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // Stdout is for the actual output of your application, for example if you
    // are implementing gzip, then only the compressed bytes should be sent to
    // stdout, not any debugging messages.
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    var nitreDb = try ndb.openDatabase(io, init.gpa, "/temp/test.nitredb");

    var node: NodePage.Node = .{ .name = undefined };
    @memset(&node.name, 0);
    var writer = std.Io.Writer.fixed(&node.name);
    writer.writeAll("test_test_test") catch unreachable;
    for (0..0) |_| {
        const node_id = try ndb.insertNode(&nitreDb, &node);
        std.debug.print("Node id: {}\n", .{node_id});
    }

    try ndb.flushDatabase(&nitreDb);
    ndb.closeDatabase(&nitreDb);

    try stdout_writer.flush(); // Don't forget to flush!
}
