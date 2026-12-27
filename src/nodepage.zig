const std = @import("std");
const Page = @import("nitrepage.zig");
const PageCache = @import("pagecache.zig").PageCache;

const NodePage = @This();
phys_num: Page.PhysPageNum,

pub const MaxNodes: u16 = (Page.PageSize - Page.NodePageHeader.Size) / Node.Size;

pub fn initEmpty(page: *const NodePage, cache: *PageCache) !void {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];
    virt_page.dirty = true;

    virt_page.header = .{
        .data = .{
            .node = .{
                .node_count = 0,
                .free_mask = std.math.maxInt(u16),
            },
        },
        .read = Page.NodePageHeader.read,
        .write = Page.NodePageHeader.write,
    };
}

//Inserts a node into the page and returns the index of that node in the page
pub fn insertNode(page: *const NodePage, cache: *PageCache, node: *const Node) !u16 {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];
    virt_page.dirty = true;
    var header = &virt_page.header.data.node;

    //Find the bit index of the first taken node slot
    const free_index: u16 = @intCast(@ctz(header.free_mask));
    //If all bits are 0, the page is full
    if (free_index >= MaxNodes) {
        return error.NodePageFull;
    }
    //Calculate available index and update page
    header.free_mask &= ~(@as(u16, 1) << @intCast(free_index));
    header.node_count += 1;

    var writer = std.Io.Writer.fixed(&virt_page.data);
    writer.end = Page.NodePageHeader.Size + Node.Size * free_index;
    node.write(&writer);

    return free_index;
}

pub fn updateNodeAt(page: *const NodePage, cache: *PageCache, index: u16, node: *const Node) !void {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];
    virt_page.dirty = true;

    var writer = std.Io.Writer.fixed(&virt_page.data);
    writer.end = Page.NodePageHeader.Size + index * Node.Size;
    node.write(&writer);
}

pub fn getNodeAt(page: *const NodePage, cache: *PageCache, index: u16) !Node {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];

    var reader = std.Io.Reader.fixed(&virt_page.data);
    reader.seek = Page.NodePageHeader.Size + index * Node.Size;
    var node: Node = undefined;
    node.read(&reader);
    return node;
}

pub fn getHeader(page: *const NodePage, cache: *PageCache) !Page.NodePageHeader {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    const virt_page = &cache.pages[virt_num];
    const header = virt_page.header.data.node;
    return header;
}

pub const NodeType = enum(u8) { file, directory };

pub const Node = struct {
    name: [256]u8,
    node_type: NodeType,
    page: Page.PhysPageNum,

    pub const Size = 288;

    pub const CompareResult = enum { less, greater, equal };

    pub fn compareByName(name: []const u8, other_name: []const u8) CompareResult {
        for (0..name.len) |i| {
            if (i == name.len or i == other_name.len) {
                if (name.len < other_name.len) {
                    return .less;
                }
                if (name.len == other_name.len) {
                    return .equal;
                }
                return .greater;
            }

            if (name[i] == other_name[i]) {
                continue;
            }

            if (name[i] < other_name[i]) {
                return .less;
            }

            return .greater;
        }

        unreachable;
    }

    fn write(node: *const Node, writer: *std.Io.Writer) void {
        const start = writer.end;
        writer.writeAll(&node.name) catch unreachable;
        writer.writeInt(u8, @backingInt(node.node_type), .little) catch unreachable;
        writer.writeInt(Page.PhysPageNum, node.page, .little) catch unreachable;

        writer.end = start + Node.Size;
    }

    fn read(node: *Node, reader: *std.Io.Reader) void {
        const start = reader.seek;

        //memcpy the name directly into the node
        @memcpy(&node.name, reader.buffer[reader.seek..][0..node.name.len]);
        reader.toss(node.name.len);

        const type_number = reader.takeInt(u8, .little) catch unreachable;
        node.node_type = @fromBackingInt(type_number);

        node.page = reader.takeInt(Page.PhysPageNum, .little) catch unreachable;

        reader.seek = start + Node.Size;
    }
};
