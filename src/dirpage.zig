const std = @import("std");
const Page = @import("nitrepage.zig");
const PageCache = @import("pagecache.zig").PageCache;

const DirPage = @This();
phys_num: u64,

pub const MaxEntries: u32 = (Page.PageSize - Page.DirPageHeader.Size) / Entry.Size;

pub fn initEmpty(page: *DirPage, cache: *PageCache) !void {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];
    virt_page.dirty = true;

    virt_page.header = .{
        .data = .{
            .dir = .{
                .entry_count = 0,
            },
        },
        .read = Page.DirPageHeader.read,
        .write = Page.DirPageHeader.write,
    };
}

pub fn getHeader(page: *DirPage, cache: *PageCache) !Page.DirPageHeader {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    const virt_page = &cache.pages[virt_num];

    return virt_page.header.data.dir;
}

pub fn getEntry(page: *DirPage, cache: *PageCache, entry_index: u16) !Entry {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    const virt_page = &cache.pages[virt_num];

    var reader = std.Io.Reader.fixed(&virt_page.data);
    reader.seek = Page.DirPageHeader.Size + Entry.Size * entry_index;
    var entry: Entry = undefined;
    entry.read(&reader);
    return entry;
}

pub fn insertEntryAt(page: *DirPage, cache: *PageCache, entry: *const Entry, entry_index: u16) !void {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    const virt_page = &cache.pages[virt_num];
    var header = &virt_page.header.data.dir;

    if (header.entry_count == MaxEntries) {
        return error.PageFull;
    }

    if (entry_index >= MaxEntries) {
        return error.InvalidIndex;
    }

    virt_page.dirty = true;

    //If there are entries at or after the insert index, shift them down
    if (entry_index != header.entry_count) {
        const srcRangeStart = Page.DirPageHeader.Size + Entry.Size * entry_index;
        const srcRangeEnd = Page.DirPageHeader.Size + Entry.Size * header.entry_count;

        const dstRangeStart = srcRangeStart + Entry.Size;
        const dstRangeEnd = srcRangeEnd + Entry.Size;

        @memmove(virt_page.data[dstRangeStart..dstRangeEnd], virt_page.data[srcRangeStart..srcRangeEnd]);
    }

    var writer = std.Io.Writer.fixed(&virt_page.data);
    writer.end = Page.DirPageHeader.Size + Entry.Size * entry_index;
    entry.write(&writer);
    header.entry_count += 1;
}

pub fn splitIntoPage(page: *DirPage, cache: *PageCache, into: u64) !void {
    var into_page = DirPage{ .phys_num = into };
    try into_page.initEmpty(cache);

    const this_page_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(this_page_num);

    const split_page_num = try cache.acquirePage(into);
    defer cache.releasePage(split_page_num);

    const this_page = &cache.pages[this_page_num];
    var this_header = &this_page.header.data.dir;

    const split_page = &cache.pages[split_page_num];
    var split_header = &split_page.header.data.dir;

    if (this_header.entry_count < 2) {
        return;
    }

    this_page.dirty = true;

    const move_index = this_header.entry_count / 2;
    const move_count = this_header.entry_count - move_index;

    const srcStart = Page.DirPageHeader.Size + Entry.Size * move_index;
    const srcEnd = srcStart + move_count * Entry.Size;

    const dstStart = Page.DirPageHeader.Size;
    const dstEnd = dstStart + move_count * Entry.Size;

    @memcpy(split_page.data[dstStart..dstEnd], this_page.data[srcStart..srcEnd]);

    split_header.entry_count = move_count;
    this_header.entry_count -= move_count;
}

pub const Entry = struct {
    page_num: u64,
    node_index: u16,

    //The page_num is stored as a 6 byte integer
    pub const Size = 8;

    fn write(entry: *const Entry, writer: *std.Io.Writer) void {
        const entry_value = (entry.page_num << 16) | entry.node_index;
        writer.writeInt(u64, entry_value, .little) catch unreachable;
    }

    fn read(entry: *Entry, reader: *std.Io.Reader) void {
        const entry_value = reader.takeInt(u64, .little) catch unreachable;

        entry.page_num = entry_value >> 16;
        entry.node_index = @intCast(entry_value & 0xFFFF);
    }
};
