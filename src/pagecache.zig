const std = @import("std");
const Page = @import("nitrepage.zig");
const Ndb = @import("nitredb2.zig");

const Translation = struct { p: Page.PhysPageNum, v: Page.VirtPageNum };

const TableEntry = union(enum) {
    direct: Translation,
    indirect: std.ArrayList(Translation),
    empty: void,
};

const TranslationTable = struct {
    entries: []TableEntry,
    virt_to_phys: []?Page.VirtPageNum,
    capacity: u32,

    fn init(allocator: std.mem.Allocator, capacity: u32) !TranslationTable {
        var power_two_capacity = capacity;
        var mask = capacity;
        while (mask != 0) {
            mask >>= 1;
            power_two_capacity |= mask;
        }
        power_two_capacity += 1;

        const entries = try allocator.alloc(TableEntry, power_two_capacity);
        errdefer allocator.free(entries);

        const virt_to_phys = try allocator.alloc(?Page.VirtPageNum, capacity);
        errdefer allocator.free(virt_to_phys);
        for (virt_to_phys) |*entry| {
            entry.* = null;
        }

        for (entries) |*entry| {
            entry.* = .empty;
        }

        return .{
            .entries = entries,
            .virt_to_phys = virt_to_phys,
            .capacity = power_two_capacity,
        };
    }

    fn deinit(table: *TranslationTable, allocator: std.mem.Allocator) void {
        for (table.entries) |*entry| {
            switch (entry.*) {
                .empty => continue,
                .direct => continue,
                .indirect => |*list| {
                    list.deinit(allocator);
                },
            }
        }

        allocator.free(table.entries);
        allocator.free(table.virt_to_phys);
    }

    fn virtualToPhysical(table: *TranslationTable, virtual: Page.VirtPageNum) ?Page.PhysPageNum {
        return table.virt_to_phys[virtual];
    }

    fn physicalToVirtual(table: *TranslationTable, physical: Page.PhysPageNum) ?Page.VirtPageNum {
        const index = physical & (table.capacity - 1);
        const page_number: ?Page.VirtPageNum = switch (table.entries[index]) {
            .direct => |translation| val: {
                if (translation.p == physical) {
                    break :val translation.v;
                }
                break :val null;
            },
            .indirect => |translations| val: {
                for (translations.items) |t| {
                    if (t.p == physical) {
                        break :val t.v;
                    }
                }
                break :val null;
            },
            .empty => null,
        };

        return page_number;
    }

    fn removeTranslation(table: *TranslationTable, virtual: Page.VirtPageNum) void {
        const phys = table.virt_to_phys[virtual] orelse return;
        table.virt_to_phys[virtual] = null;
        const index = phys & (table.capacity - 1);
        switch (table.entries[index]) {
            .direct => {
                table.entries[index] = .empty;
            },
            .indirect => |*translations| {
                var removeIdx: ?u32 = null;
                for (translations.items, 0..translations.items.len) |t, i| {
                    if (t.p == phys) {
                        removeIdx = @intCast(i);
                        break;
                    }
                }
                if (removeIdx == null) {
                    @panic("Remove page translation failed; translation not found");
                }
                _ = translations.swapRemove(removeIdx.?);
            },
            .empty => {
                @panic("Remove page translation failed; translation not found");
            },
        }
    }

    fn addTranslation(table: *TranslationTable, allocator: std.mem.Allocator, physical: Page.PhysPageNum, virtual: Page.VirtPageNum) !void {
        table.virt_to_phys[virtual] = physical;
        const index = physical & (table.capacity - 1);
        switch (table.entries[index]) {
            .direct => |translation| {
                var list = try std.ArrayList(Translation).initCapacity(allocator, 5);
                try list.append(allocator, translation);
                try list.append(allocator, .{
                    .p = physical,
                    .v = virtual,
                });
                table.entries[index] = .{ .indirect = list };
            },
            .indirect => |*translations| {
                try translations.append(allocator, .{
                    .p = physical,
                    .v = virtual,
                });
            },
            .empty => {
                table.entries[index] = .{
                    .direct = .{
                        .p = physical,
                        .v = virtual,
                    },
                };
            },
        }
    }
};

pub const PageCache = struct {
    pages: []Page,
    page_acquired: std.DynamicBitSetUnmanaged,
    translation_table: TranslationTable,
    next_acquisition_index: u32,
    cache_size: u32,
    allocator: std.mem.Allocator,
    file: std.Io.File,
    io: std.Io,

    pub fn init(capacity: u32, allocator: std.mem.Allocator, file: std.Io.File, io: std.Io) !PageCache {
        const data = try allocator.alloc(Page, capacity);
        errdefer allocator.free(data);

        var acquired = try std.DynamicBitSetUnmanaged.initFull(allocator, capacity);
        errdefer acquired.deinit(allocator);
        acquired.unsetAll();

        const table = try TranslationTable.init(allocator, capacity * 2);
        errdefer table.deinit(allocator);

        return .{
            .pages = data,
            .page_acquired = acquired,
            .translation_table = table,
            .next_acquisition_index = 0,
            .cache_size = 0,
            .allocator = allocator,
            .file = file,
            .io = io,
        };
    }

    pub fn flush(cache: *PageCache) !void {
        for (cache.pages, 0..cache.pages.len) |*page, i| {
            if (page.dirty) {
                try cache.flushPage(@intCast(i));
                page.dirty = false;
            }
        }
    }

    pub fn deinit(self: *PageCache) void {
        self.allocator.free(self.pages);
        self.page_acquired.deinit(self.allocator);
        self.translation_table.deinit(self.allocator);
    }

    pub fn acquirePage(cache: *PageCache, physical: Page.PhysPageNum) !Page.VirtPageNum {
        if (physical == Page.InvalidPage) {
            return error.InvalidPage;
        }
        const existing_virt = cache.translation_table.physicalToVirtual(physical);
        if (existing_virt != null) {
            const acquired = cache.page_acquired.isSet(existing_virt.?);
            if (acquired) {
                return error.PageAlreadyAcquired;
            }
            cache.page_acquired.set(existing_virt.?);
            return existing_virt.?;
        }

        const virt_num = try cache.acquireVirtualPage();
        try cache.translation_table.addTranslation(cache.allocator, physical, virt_num);

        //Initialize the virtual page with default data
        cache.pages[virt_num] = .{
            .header = .{
                .data = .{ .node_index = .{} },
                .read = Page.invalidHeaderRead,
                .write = Page.invalidHeaderWrite,
            },
            .dirty = false,
            .data = @splat(0xcc),
        };

        //Check if the physical page exists in the file, keeping the default data if it doesn't
        if (try cache.file.length(cache.io) < Ndb.FirstPageOffset + physical * Page.PageSize + Page.PageSize) {
            return virt_num;
        }

        //Build a reader with the backing buffer as the vritual page's memory buffer
        var file_reader = cache.file.reader(cache.io, &cache.pages[virt_num].data);
        try file_reader.seekTo(Ndb.FirstPageOffset + physical * Page.PageSize);
        try file_reader.interface.fill(Page.PageSize);

        //Build the memory reader for the virtual page's data for header parsing
        var mem_reader = std.Io.Reader.fixed(&cache.pages[virt_num].data);
        try Page.parseHeader(&cache.pages[virt_num].header, &mem_reader);

        return virt_num;
    }

    pub fn releasePage(cache: *PageCache, virtual: Page.VirtPageNum) void {
        cache.page_acquired.unset(virtual);
    }

    fn flushPage(cache: *PageCache, virtual: Page.VirtPageNum) !void {
        const phys = cache.translation_table.virtualToPhysical(virtual) orelse return;
        const page = &cache.pages[virtual];
        var mem_writer = std.Io.Writer.fixed(&page.data);
        try page.header.write(&page.header.data, &mem_writer);

        var write_buffer: [256]u8 = undefined;
        var writer = cache.file.writer(cache.io, &write_buffer);
        try writer.seekTo(Ndb.FirstPageOffset + Page.PageSize * phys);
        try writer.interface.writeAll(&page.data);
        try writer.flush();
    }

    fn acquireVirtualPage(cache: *PageCache) !Page.VirtPageNum {
        var index = cache.next_acquisition_index;
        var limit = cache.pages.len;
        while (limit > 0) {
            if (!cache.page_acquired.isSet(index)) {
                //If the virtual page is already mapped to a physical page, flush if it's dirty and remove the translation
                //so the virtual page can be reused.
                const phys_num = cache.translation_table.virtualToPhysical(index);
                if (phys_num != null) {
                    const virt_page = &cache.pages[index];
                    if (virt_page.dirty) {
                        try cache.flushPage(index);
                    }
                    cache.translation_table.removeTranslation(index);
                }

                cache.next_acquisition_index = index + 1;
                if (cache.next_acquisition_index == cache.pages.len) {
                    cache.next_acquisition_index = 0;
                }

                cache.page_acquired.set(index);
                return index;
            }

            limit -= 1;
            index += 1;
            if (index == cache.pages.len) {
                index = 0;
            }
        }

        return error.AllPagesAcquired;
    }
};
