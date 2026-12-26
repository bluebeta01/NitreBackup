const std = @import("std");
const ndb = @import("nitredb2.zig");
const Io = std.Io;
const NodePage = @import("nodepage.zig");
const Page = @import("nitrepage.zig");

pub fn fillRandom(io: Io, buffer: []u8) void {
    std.Io.random(io, buffer);
    for (buffer) |*char| {
        char.* = char.* % 26;
        char.* += 'A';
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // Stdout is for the actual output of your application, for example if you
    // are implementing gzip, then only the compressed bytes should be sent to
    // stdout, not any debugging messages.
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;

    var nitreDb = try ndb.openDatabase(io, init.gpa, "/temp/test.nitredb");

    const dir_count = 1_000;
    const file_per_dir = 1_000;

    var directory_time: i64 = 0;

    for (0..dir_count) |_| {
        var dir_node: NodePage.Node = .{ .name = undefined, .node_type = .directory, .page = Page.InvalidPage };
        @memset(&dir_node.name, 0);
        fillRandom(io, dir_node.name[0..20]);
        const dir_node_id = try ndb.insertNode(&nitreDb, &dir_node);

        for (0..file_per_dir) |_| {
            var node: NodePage.Node = .{ .name = undefined, .node_type = .file, .page = Page.InvalidPage };
            @memset(&node.name, 0);
            fillRandom(io, node.name[0..20]);
            const node_id = try ndb.insertNode(&nitreDb, &node);
            const node_info = try ndb.nodeIdToLocalIndex(&nitreDb, node_id);

            {
                const t1 = std.Io.Clock.now(std.Io.Clock.awake, io);
                try ndb.addNodeToDirectory(&nitreDb, dir_node_id, &node, node_info.?.page, node_info.?.index);
                const t2 = std.Io.Clock.now(std.Io.Clock.awake, io);
                const duration = t1.durationTo(t2);
                directory_time += @intCast(duration.toNanoseconds());
            }
        }
    }

    std.debug.print("Directory add time: {}\n", .{@as(f64, @floatFromInt(directory_time)) / 1_000_000_000});

    //try ndb.printDirs(&nitreDb, nitreDb.header.node_index_root);

    try ndb.flushDatabase(&nitreDb);
    ndb.closeDatabase(&nitreDb);

    try stdout_writer.flush(); // Don't forget to flush!
}
