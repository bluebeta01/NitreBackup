const std = @import("std");
const Page = @import("nitrepage.zig");
const PageCache = @import("pagecache.zig").PageCache;

const DirIndexPage = @This();
phys_num: u64,

pub const MaxEntries: u32 = (Page.PageSize - Page.DirIndexPageHeader.Size) / Entry.Size;

pub fn initEmpty(page: *DirIndexPage, cache: *PageCache) !void {
    const virt_num = try cache.acquirePage(page.phys_num);
    defer cache.releasePage(virt_num);

    var virt_page = &cache.pages[virt_num];
    virt_page.dirty = true;

    virt_page.header = .{
        .data = .{
            .dir_index = .{
                .entry_count = 0,
                .level = 0,
            },
        },
        .read = Page.DirIndexPageHeader.read,
        .write = Page.DirIndexPageHeader.write,
    };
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
    page_num: u64,

    pub const Size = 8;

    fn write(entry: *const Entry, writer: *std.Io.Writer) void {
        writer.writeInt(u64, entry.page_num, .little) catch unreachable;
    }

    fn read(entry: *Entry, reader: *std.Io.Reader) void {
        entry.page_num = reader.takeInt(u64, .little) catch unreachable;
    }
};
