const std = @import("std");
const pagecache = @import("pagecache.zig");
const NodeIndexPage = @import("nodeindexpage.zig");
const NodePage = @import("nodepage.zig");
const DirPage = @import("dirpage.zig");
const DirIndexPage = @import("dirindexpage.zig");
const Page = @import("nitrepage.zig");

pub const DatabaseFileMagic: u64 = 0x214244455254494e;
pub const FirstPageOffset: u64 = 64;

const NitreDbHeader = struct {
    version: u32 = 1,
    page_count: u32 = 0,
    node_index_root: u64 = 0,
};

const Database = struct {
    header: NitreDbHeader,
    allocator: std.mem.Allocator,
    io: std.Io,
    cache: pagecache.PageCache,
    file: std.Io.File,
};

fn readDbHeader(header: *NitreDbHeader, reader: *std.Io.Reader) !void {
    const magic = try reader.takeInt(u64, .little);
    if (magic != DatabaseFileMagic) {
        return error.InvalidHeader;
    }
    header.version = try reader.takeInt(u32, .little);
    header.page_count = try reader.takeInt(u32, .little);
    header.node_index_root = try reader.takeInt(u64, .little);
}

fn writeDbHeader(header: *NitreDbHeader, writer: *std.Io.Writer) !void {
    try writer.writeInt(u64, DatabaseFileMagic, .little);
    try writer.writeInt(u32, header.version, .little);
    try writer.writeInt(u32, header.page_count, .little);
    try writer.writeInt(u64, header.node_index_root, .little);
}

fn validateDbHeader(header: *NitreDbHeader) bool {
    return header.version == 1;
}

pub fn flushDatabase(db: *Database) !void {
    try db.cache.flush();

    var buffer: [64]u8 = undefined;
    var writer = db.file.writer(db.io, &buffer);
    try writer.seekTo(0);
    try writeDbHeader(&db.header, &writer.interface);
    try writer.flush();
}

pub fn closeDatabase(db: *Database) void {
    db.cache.deinit();
    db.file.close(db.io);
}

fn initializeNewDatabase(db: *Database) !void {
    var buffer: [512]u8 = undefined;
    var writer = db.file.writer(db.io, &buffer);
    try writeDbHeader(&db.header, &writer.interface);
    try writer.interface.flush();

    var node_root_page: NodeIndexPage = .{ .phys_num = 0 };
    try node_root_page.initEmpty(&db.cache, 0);

    db.header.page_count = 1;
}

//Inserts a node into the database and returns the node id
pub fn insertNode(db: *Database, node: *NodePage.Node) !u64 {
    var top_level = NodeIndexPage{ .phys_num = db.header.node_index_root };
    var insert_result = try top_level.insertNode(&db.cache);

    if (insert_result == .no_capacity) {
        //Allocate the new top level page
        const top_level_header = try top_level.getHeader(&db.cache);
        var next_level = NodeIndexPage{ .phys_num = db.header.page_count };
        db.header.page_count += 1;
        try next_level.initEmpty(&db.cache, top_level_header.level + 1);
        try next_level.makeRoot(&db.cache, top_level.phys_num);
        db.header.node_index_root = next_level.phys_num;
        top_level = next_level;
        insert_result = try top_level.insertNode(&db.cache);
    }

    var node_id: u64 = 0;
    var node_page = NodePage{ .phys_num = 0 };

    var loop_counter: u32 = 0;
    while (true) : (insert_result = try top_level.insertNode(&db.cache)) {
        if (loop_counter >= 10) {
            @panic("Infinite loop in insertNode");
        }
        loop_counter += 1;

        const header = try top_level.getHeader(&db.cache);
        const nodes_per_entry = NodeIndexPage.NodeCountFromLevel[header.level];
        switch (insert_result) {
            .existing_page => |entry_data| {
                node_id += nodes_per_entry * entry_data.entry_index;
                if (header.level == 0) {
                    node_page = NodePage{ .phys_num = entry_data.page_num };
                    break;
                }

                top_level = NodeIndexPage{ .phys_num = entry_data.page_num };
                continue;
            },

            .allocate_entry => |entry_index| {
                node_id += nodes_per_entry * entry_index;
                if (header.level == 0) {
                    node_page = NodePage{ .phys_num = db.header.page_count };
                    db.header.page_count += 1;
                    try node_page.initEmpty(&db.cache);
                    try top_level.allocateEntry(&db.cache, entry_index, node_page.phys_num);
                    break;
                }

                var next_level = NodeIndexPage{ .phys_num = db.header.page_count };
                db.header.page_count += 1;
                try next_level.initEmpty(&db.cache, header.level - 1);
                try top_level.allocateEntry(&db.cache, entry_index, next_level.phys_num);
                top_level = next_level;
                continue;
            },

            else => unreachable,
        }
    }

    const node_index = try node_page.insertNode(&db.cache, node);
    node_id += node_index;

    return node_id;
}

//Compares an dir index entry against a node name
pub fn compareIntermediateDirEntry(cache: *pagecache.PageCache, page: *DirIndexPage, entry_index: u16, name: []const u8) !NodePage.Node.CompareResult {
    const header = try page.getHeader(cache);
    const entry = try page.getEntry(cache, entry_index);

    //The page pointed to by the entry is the next level of an index hierarchy. Recurse
    if (header.level > 0) {
        var next_page = DirIndexPage{ .phys_num = entry.page_num };
        const next_page_header = try next_page.getHeader(cache);
        //Should never happend because the data structure should be cleaned up when entries are deleted so there are no empty pages.
        std.debug.assert(next_page_header.entry_count > 0);
        return try compareIntermediateDirEntry(cache, &next_page, next_page_header.entry_count - 1, name);
    }

    var dir_page = DirPage{ .phys_num = entry.page_num };
    const dir_page_header = try dir_page.getHeader(cache);
    std.debug.assert(dir_page_header.entry_count > 0);
    const dir_entry = try dir_page.getEntry(cache, dir_page_header.entry_count - 1);
    var node_page = NodePage{ .phys_num = dir_entry.page_num };
    const node = try node_page.getNodeAt(cache, dir_entry.node_index);
    return node.nameCompare(name);
}

//Find the dir index entry that contains a node with the provided name, or the next largest node if not found
pub fn findIntermediateDirEntryIndex(cache: *pagecache.PageCache, page: *DirIndexPage, name: []const u8) !u16 {
    const header = try page.getHeader(cache);
    std.debug.assert(header.entry_count > 0);

    var start: u16 = 0;
    var end: u16 = header.entry_count;

    while (start != end) {
        const mid = ((end - start) >> 1) + start;

        const comp = try compareIntermediateDirEntry(cache, page, mid, name);

        switch (comp) {
            .equal => return mid,
            .less => {
                start = mid + 1;
                continue;
            },
            .greater => {
                end = mid;
                continue;
            },
        }
    }

    //If the search goes beyond the available entires, return the last entry, since it will contain the closest value
    if (start >= header.entry_count) {
        return header.entry_count - 1;
    }

    return start;
}

//Searches for a dir entry by node name and returns its index.
//If the entry isn't found, the index where the dir entry WOULD go is returned.
//TODO: This function can return an index outside its valid range. This should be communicated by the return type.
pub fn findDirEntryIndex(cache: *pagecache.PageCache, page: *DirPage, name: []const u8) !u16 {
    const header = try page.getHeader(cache);
    if (header.entry_count == 0) {
        return 0;
    }

    var start: u16 = 0;
    var end: u16 = header.entry_count;

    while (start != end) {
        const mid = ((end - start) >> 1) + start;
        const dir_entry = try page.getEntry(cache, mid);
        var node_page = NodePage{ .phys_num = dir_entry.page_num };
        const node = try node_page.getNodeAt(cache, dir_entry.node_index);
        const comp = node.nameCompare(name);
        switch (comp) {
            .equal => return mid,
            .less => {
                start = mid + 1;
                continue;
            },
            .greater => {
                end = mid;
                continue;
            },
        }
    }

    return start;
}

const SplitResult = union(enum) {
    no_split,
    split: struct {
        lower_page: u64,
        upper_page: u64,
    },
};

//Converts a node id to a page number and index. Returns null if the node id doesn't exist
pub fn nodeIdToLocalIndex(db: *Database, node_id: u64) !?struct { page: u64, index: u16 } {
    var index_page = NodeIndexPage{ .phys_num = db.header.node_index_root };
    var node_page: NodePage = undefined;

    var id_counter = node_id;

    while (true) {
        const header = try index_page.getHeader(&db.cache);
        const entry_index = id_counter / NodeIndexPage.NodeCountFromLevel[header.level];
        const entry = try index_page.getEntryAt(&db.cache, @intCast(entry_index));

        if (entry.page_num == Page.InvalidPage) {
            return null;
        }

        id_counter -= NodeIndexPage.NodeCountFromLevel[header.level] * entry_index;

        if (header.level == 0) {
            node_page = .{ .phys_num = entry.page_num };
            break;
        }

        index_page = NodeIndexPage{ .phys_num = entry.page_num };
    }

    const header = try node_page.getHeader(&db.cache);

    if (id_counter >= header.node_count) {
        return null;
    }

    return .{ .page = node_page.phys_num, .index = @intCast(id_counter) };
}

pub fn addNodeToDirectory(db: *Database, dir_node_id: u64, node: *NodePage.Node, node_page: u64, node_index: u16) !void {
    const lookup_result = try nodeIdToLocalIndex(db, dir_node_id);
    if (lookup_result == null) {
        return error.NodeNotFound;
    }

    var dir_node_page = NodePage{ .phys_num = lookup_result.?.page };
    var dir_node = try dir_node_page.getNodeAt(&db.cache, lookup_result.?.index);

    if (dir_node.page == Page.InvalidPage) {
        const page_num = db.header.page_count;
        db.header.page_count += 1;
        var new_page = DirPage{ .phys_num = page_num };
        try new_page.initEmpty(&db.cache);
        dir_node.page = page_num;
        try dir_node_page.updateNodeAt(&db.cache, lookup_result.?.index, &dir_node);
    }

    const split_result = try insertNodeDirEntry(db, dir_node.page, node, node_page, node_index);

    switch (split_result) {
        .no_split => return,
        .split => |split_info| {
            const virt_page = try db.cache.acquirePage(dir_node.page);
            const header = db.cache.pages[virt_page].header;
            db.cache.releasePage(virt_page);

            var level: u8 = 0;
            if (header.data == .dir_index) {
                level = header.data.dir_index.level + 1;
            }

            var new_page = DirIndexPage{ .phys_num = db.header.page_count };
            db.header.page_count += 1;
            try new_page.initEmpty(&db.cache, level);

            const entry_0 = DirIndexPage.Entry{ .page_num = split_info.lower_page };
            const entry_1 = DirIndexPage.Entry{ .page_num = split_info.upper_page };

            try new_page.insertEntryAt(&db.cache, &entry_0, 0);
            try new_page.insertEntryAt(&db.cache, &entry_1, 1);

            dir_node.page = new_page.phys_num;

            try dir_node_page.updateNodeAt(&db.cache, lookup_result.?.index, &dir_node);
        },
    }
}

//TODO: this function can be split out into two functions that know the type of the page they're called on, rather than doing a switch
//on the page type. It's the callers job to know which one to call, since in most cases it will be clear what type of page it's dealing with
pub fn insertNodeDirEntry(db: *Database, page_num: u64, node: *const NodePage.Node, node_page: u64, node_index: u16) !SplitResult {
    const virt_num = try db.cache.acquirePage(page_num);
    const header = db.cache.pages[virt_num].header;
    db.cache.releasePage(virt_num);

    switch (header.data) {
        .dir => |data| {
            var dir_page = DirPage{ .phys_num = page_num };
            var entry_index = try findDirEntryIndex(&db.cache, &dir_page, &node.name);
            const entry = DirPage.Entry{ .node_index = node_index, .page_num = node_page };

            //Check if we can insert without the need to split
            if (data.entry_count < DirPage.MaxEntries) {
                try dir_page.insertEntryAt(&db.cache, &entry, entry_index);
                return .no_split;
            }

            //The page needs to be split
            const new_page_num = db.header.page_count;
            db.header.page_count += 1;
            try dir_page.splitIntoPage(&db.cache, new_page_num);

            //Calculate which page the entry should go into
            const old_header = try dir_page.getHeader(&db.cache);
            if (entry_index <= old_header.entry_count) {
                //The entry goes in the page that was split
                try dir_page.insertEntryAt(&db.cache, &entry, entry_index);
                return .{
                    .split = .{
                        .lower_page = page_num,
                        .upper_page = new_page_num,
                    },
                };
            }

            //The entry goes in the page that was created. We can calculate the index where it should go in the new page
            entry_index -= old_header.entry_count;
            var new_page = DirPage{ .phys_num = new_page_num };
            try new_page.insertEntryAt(&db.cache, &entry, entry_index);
            return .{
                .split = .{
                    .lower_page = page_num,
                    .upper_page = new_page_num,
                },
            };
        },
        .dir_index => |data| {
            var index_page = DirIndexPage{ .phys_num = page_num };
            var entry_index = try findIntermediateDirEntryIndex(&db.cache, &index_page, &node.name);
            const entry = try index_page.getEntry(&db.cache, entry_index);
            const result = try insertNodeDirEntry(db, entry.page_num, node, node_page, node_index);
            switch (result) {
                .no_split => return .no_split,
                .split => |split_info| {
                    //A split occured during the recursion and now we need to add a new entry to this page, possibly splitting it too
                    const new_entry = DirIndexPage.Entry{ .page_num = split_info.upper_page };

                    //Check if we can insert without the need to split
                    if (data.entry_count < DirIndexPage.MaxEntries) {
                        try index_page.insertEntryAt(&db.cache, &new_entry, entry_index + 1);
                        return .no_split;
                    }

                    //The page needs to be split
                    const new_page_num = db.header.page_count;
                    db.header.page_count += 1;
                    try index_page.splitIntoPage(&db.cache, new_page_num);

                    //Calculate which page the entry should go into
                    const old_header = try index_page.getHeader(&db.cache);
                    if (entry_index <= old_header.entry_count) {
                        //The entry goes in the page that was split
                        try index_page.insertEntryAt(&db.cache, &new_entry, entry_index + 1);
                        return .{
                            .split = .{
                                .lower_page = page_num,
                                .upper_page = new_page_num,
                            },
                        };
                    }

                    //The entry goes in the page that was created. We can calculate the index where it should go in the new page
                    entry_index -= old_header.entry_count;
                    var new_page = DirIndexPage{ .phys_num = new_page_num };
                    try new_page.insertEntryAt(&db.cache, &new_entry, entry_index + 1);
                    return .{
                        .split = .{
                            .lower_page = page_num,
                            .upper_page = new_page_num,
                        },
                    };
                },
            }
        },
        else => unreachable,
    }
}

fn printDirPage(db: *Database, page_num: u64) !void {
    const virt_num = try db.cache.acquirePage(page_num);
    const header = db.cache.pages[virt_num].header;
    db.cache.releasePage(virt_num);

    switch (header.data) {
        .dir => |header_data| {
            var page = DirPage{ .phys_num = page_num };
            for (0..header_data.entry_count) |i| {
                const entry = try page.getEntry(&db.cache, @intCast(i));
                var node_page = NodePage{ .phys_num = entry.page_num };
                const node = try node_page.getNodeAt(&db.cache, entry.node_index);
                std.debug.print("  {s}\n", .{&node.name});
            }
        },
        .dir_index => |header_data| {
            var page = DirIndexPage{ .phys_num = page_num };
            for (0..header_data.entry_count) |i| {
                const entry = try page.getEntry(&db.cache, @intCast(i));
                try printDirPage(db, entry.page_num);
            }
        },
        else => unreachable,
    }
}

pub fn printDirs(db: *Database, page_num: u64) !void {
    const virt_num = try db.cache.acquirePage(page_num);
    const header = db.cache.pages[virt_num].header;
    db.cache.releasePage(virt_num);

    switch (header.data) {
        .node => |header_data| {
            var page = NodePage{ .phys_num = page_num };
            for (0..header_data.node_count) |i| {
                const node = try page.getNodeAt(&db.cache, @intCast(i));
                if (node.node_type != .directory) {
                    continue;
                }
                std.debug.print("{s}\n", .{&node.name});
                try printDirPage(db, node.page);
            }
        },
        .node_index => |header_data| {
            var page = NodeIndexPage{ .phys_num = page_num };
            for (0..header_data.entry_count) |i| {
                const entry = try page.getEntryAt(&db.cache, @intCast(i));
                try printDirs(db, entry.page_num);
            }
        },
        else => unreachable,
    }
}

pub fn openDatabase(io: std.Io, allocator: std.mem.Allocator, filepath: []const u8) !Database {
    const file = try std.Io.Dir.createFileAbsolute(io, filepath, .{ .truncate = false, .read = true });
    errdefer file.close(io);
    var read_buffer: [128]u8 = undefined;
    var reader = file.reader(io, &read_buffer);
    const file_length = try file.length(io);

    var cache = try pagecache.PageCache.init(256, allocator, file, io);
    errdefer cache.deinit();

    var db: Database = .{
        .header = .{},
        .allocator = allocator,
        .io = io,
        .cache = cache,
        .file = file,
    };

    //Validate the database
    if (file_length > 0) {
        try readDbHeader(&db.header, &reader.interface);
        if (!validateDbHeader(&db.header)) {
            return error.InvalidDatabaseHeader;
        }
    } else {
        try initializeNewDatabase(&db);
    }

    return db;
}
