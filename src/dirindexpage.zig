const std = @import("std");
const Page = @import("nitrepage.zig");
const PageCache = @import("pagecache.zig").PageCache;

const DirIndexPage = @This();
phys_num: Page.PhysPageNum,

pub const MaxEntries: u16 = (Page.PageSize - Page.DirIndexPageHeader.Size) / Entry.Size;

pub fn initEmpty(page: *DirIndexPage, cache: *PageCache, level: u8) !void {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];
    virt_page.dirty = true;

    virt_page.header = .{
        .data = .{
            .dir_index = .{
                .entry_count = 0,
                .level = level,
            },
        },
        .read = Page.DirIndexPageHeader.read,
        .write = Page.DirIndexPageHeader.write,
    };
}

pub fn splitIntoPage(page: *DirIndexPage, cache: *PageCache, into: Page.PhysPageNum) !void {
    const this_page_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(this_page_num);

    const this_page = &cache.pages[this_page_num];
    var this_header = &this_page.header.data.dir_index;

    var into_page = DirIndexPage{ .phys_num = into };
    try into_page.initEmpty(cache, this_header.level);

    const split_page_num = try cache.acquirePage(into);
    defer cache.releasePage(split_page_num);

    const split_page = &cache.pages[split_page_num];
    var split_header = &split_page.header.data.dir_index;

    if (this_header.entry_count < 2) {
        return;
    }

    this_page.dirty = true;

    const move_index = this_header.entry_count / 2;
    const move_count = this_header.entry_count - move_index;

    const srcStart = Page.DirIndexPageHeader.Size + Entry.Size * move_index;
    const srcEnd = srcStart + move_count * Entry.Size;

    const dstStart = Page.DirIndexPageHeader.Size;
    const dstEnd = dstStart + move_count * Entry.Size;

    @memcpy(split_page.data[dstStart..dstEnd], this_page.data[srcStart..srcEnd]);

    split_header.entry_count = move_count;
    this_header.entry_count -= move_count;
}

pub fn insertEntryAt(page: *DirIndexPage, cache: *PageCache, entry: *const Entry, entry_index: u16) !void {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    const virt_page = &cache.pages[virt_num];
    var header = &virt_page.header.data.dir_index;

    if (header.entry_count == MaxEntries) {
        return error.PageFull;
    }

    if (entry_index >= MaxEntries) {
        return error.InvalidIndex;
    }

    virt_page.dirty = true;

    //If there are entries at or after the insert index, shift them down
    if (entry_index != header.entry_count) {
        const srcRangeStart = Page.DirIndexPageHeader.Size + Entry.Size * entry_index;
        const srcRangeEnd = Page.DirIndexPageHeader.Size + Entry.Size * header.entry_count;

        const dstRangeStart = srcRangeStart + Entry.Size;
        const dstRangeEnd = srcRangeEnd + Entry.Size;

        @memmove(virt_page.data[dstRangeStart..dstRangeEnd], virt_page.data[srcRangeStart..srcRangeEnd]);
    }

    var writer = std.Io.Writer.fixed(&virt_page.data);
    writer.end = Page.DirIndexPageHeader.Size + Entry.Size * entry_index;
    entry.write(&writer);
    header.entry_count += 1;
}

pub fn getHeader(page: *DirIndexPage, cache: *PageCache) !Page.DirIndexPageHeader {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    const virt_page = &cache.pages[virt_num];

    return virt_page.header.data.dir_index;
}

pub fn getEntry(page: *DirIndexPage, cache: *PageCache, entry_index: u16) !Entry {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    const virt_page = &cache.pages[virt_num];

    var reader = std.Io.Reader.fixed(&virt_page.data);
    reader.seek = Page.DirPageHeader.Size + Entry.Size * entry_index;
    var entry: Entry = undefined;
    entry.read(&reader);
    return entry;
}

pub const Entry = struct {
    page_num: Page.PhysPageNum,

    pub const Size = 4;

    fn write(entry: *const Entry, writer: *std.Io.Writer) void {
        writer.writeInt(Page.PhysPageNum, entry.page_num, .little) catch unreachable;
    }

    fn read(entry: *Entry, reader: *std.Io.Reader) void {
        entry.page_num = reader.takeInt(Page.PhysPageNum, .little) catch unreachable;
    }
};
