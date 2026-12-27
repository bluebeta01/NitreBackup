const std = @import("std");
const Page = @import("nitrepage.zig");
const PageCache = @import("pagecache.zig").PageCache;
const NodePage = @import("nodepage.zig");

const NodeIndexPage = @This();
phys_num: Page.PhysPageNum,

pub const MaxEntries: u16 = (Page.PageSize - Page.NodeIndexPageHeader.Size) / Entry.Size;

//Defines the number of nodes an points to further down the tree based on the level of the page
pub const NodeCountFromLevel = [_]u64{
    @as(u64, @intCast(NodePage.MaxNodes)),
    @as(u64, @intCast(NodePage.MaxNodes)) * MaxEntries,
    @as(u64, @intCast(NodePage.MaxNodes)) * MaxEntries * MaxEntries,
    @as(u64, @intCast(NodePage.MaxNodes)) * MaxEntries * MaxEntries * MaxEntries,
    @as(u64, @intCast(NodePage.MaxNodes)) * MaxEntries * MaxEntries * MaxEntries * MaxEntries,
    @as(u64, @intCast(NodePage.MaxNodes)) * MaxEntries * MaxEntries * MaxEntries * MaxEntries * MaxEntries,
};

pub fn initEmpty(page: *NodeIndexPage, cache: *PageCache, level: u8) !void {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];
    virt_page.dirty = true;

    const node_count = NodeCountFromLevel[level];

    virt_page.header = .{
        .data = .{
            .node_index = .{
                .entry_count = 0,
                .level = level,
            },
        },
        .read = Page.NodeIndexPageHeader.read,
        .write = Page.NodeIndexPageHeader.write,
    };

    var writer = std.Io.Writer.fixed(&virt_page.data);
    writer.end = Page.NodeIndexPageHeader.Size;

    //We start be assuming that all nodes below this entry are available and that the entry has no page yet associated
    const entry: Entry = .{
        .free_nodes = node_count,
        .page_num = Page.InvalidPage,
    };

    for (0..MaxEntries) |_| {
        entry.write(&writer);
    }
}

const InsertNodeResult = union(enum) {
    //This page has no entrys with free node slots
    no_capacity: void,
    //An entry is available, but the page it points to needs to be allocated. The entry index is returned
    allocate_entry: u16,
    //The node has been inserted and the page number of the next page in the hierarchy is returned
    existing_page: struct {
        page_num: Page.PhysPageNum,
        entry_index: u16,
    },
};

//Updates this page and returns the next page in the hierachy to look at to insert a node
pub fn insertNode(page: *NodeIndexPage, cache: *PageCache) !InsertNodeResult {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];
    const header = &virt_page.header.data.node_index;

    var reader = std.Io.Reader.fixed(&virt_page.data);
    reader.seek = Page.NodeIndexPageHeader.Size;

    var entry: Entry = undefined;

    //Search for an entry with capacity
    //TODO: This is a linear scan; use a bitmask with tzcnt?
    for (0..header.entry_count) |entry_index| {
        const entry_location = reader.seek;
        entry.read(&reader);

        if (entry.free_nodes > 0) {
            entry.free_nodes -= 1;
            var writer = std.Io.Writer.fixed(&virt_page.data);
            writer.end = entry_location;
            entry.write(&writer);
            virt_page.dirty = true;

            return .{
                .existing_page = .{
                    .page_num = entry.page_num,
                    .entry_index = @intCast(entry_index),
                },
            };
        }
    }

    if (header.entry_count == MaxEntries) {
        return .no_capacity;
    }

    return .{ .allocate_entry = header.entry_count };
}

//Allocates a new entry at the specified index with capacity decremented. Should be called after insertNode returns a
//request to allocate a new entry.
pub fn allocateEntry(page: *NodeIndexPage, cache: *PageCache, entry_index: u16, new_page: Page.PhysPageNum) !void {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];
    virt_page.dirty = true;
    var header = &virt_page.header.data.node_index;

    var writer = std.Io.Writer.fixed(&virt_page.data);
    writer.end = Page.NodeIndexPageHeader.Size + Entry.Size * entry_index;

    const entry: Entry = .{
        .free_nodes = NodeCountFromLevel[header.level] - 1,
        .page_num = new_page,
    };

    header.entry_count += 1;

    entry.write(&writer);
}

//Make this page the root of a tree by initializing the first entry with a capacity of 0 pointing to an existing page.
pub fn makeRoot(page: *NodeIndexPage, cache: *PageCache, new_page: Page.PhysPageNum) !void {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];
    virt_page.dirty = true;
    var header = &virt_page.header.data.node_index;
    header.entry_count = 1;

    var writer = std.Io.Writer.fixed(&virt_page.data);
    writer.end = Page.NodeIndexPageHeader.Size;

    const entry: Entry = .{
        .free_nodes = 0,
        .page_num = new_page,
    };

    entry.write(&writer);
}

pub fn getEntryAt(page: *NodeIndexPage, cache: *PageCache, index: u16) !Entry {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];
    const header = &virt_page.header.data.node_index;

    if (index >= header.entry_count) {
        return error.EntryNotFound;
    }

    var reader = std.Io.Reader.fixed(&virt_page.data);
    reader.seek = Page.NodeIndexPageHeader.Size + index * Entry.Size;
    var entry: Entry = undefined;
    entry.read(&reader);
    return entry;
}

pub fn getHeader(page: *NodeIndexPage, cache: *PageCache) !Page.NodeIndexPageHeader {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    const virt_page = &cache.pages[virt_num];
    const header = virt_page.header.data.node_index;

    return header;
}

pub const Entry = struct {
    free_nodes: u64,
    page_num: Page.PhysPageNum,

    pub const Size = 12;

    fn write(entry: *const Entry, writer: *std.Io.Writer) void {
        writer.writeInt(u64, entry.free_nodes, .little) catch unreachable;
        writer.writeInt(Page.PhysPageNum, entry.page_num, .little) catch unreachable;
    }

    fn read(entry: *Entry, reader: *std.Io.Reader) void {
        entry.free_nodes = reader.takeInt(u64, .little) catch unreachable;
        entry.page_num = reader.takeInt(Page.PhysPageNum, .little) catch unreachable;
    }
};
