const std = @import("std");
const Page = @This();

header: PageHeader,
dirty: bool,
data: [PageSize]u8,

pub const PageSize = 4096;
pub const InvalidPage: PhysPageNum = std.math.maxInt(u32);

pub const VirtPageNum = u32;
pub const PhysPageNum = u32;

pub const PageType = enum(u8) { node, node_index, version_history, dir, dir_index };

const HeaderWriteOp = *const fn (*const HeaderData, *std.Io.Writer) anyerror!void;
const HeaderReadOp = *const fn (*HeaderData, *std.Io.Reader) anyerror!void;

const PageHeader = struct {
    data: HeaderData,
    read: HeaderReadOp,
    write: HeaderWriteOp,
};

const HeaderData = union(PageType) {
    node: NodePageHeader,
    node_index: NodeIndexPageHeader,
    version_history: VersionHistoryPageHeader,
    dir: DirPageHeader,
    dir_index: DirIndexPageHeader,
};

pub const NodePageHeader = struct {
    node_count: u8 = 0,
    free_mask: u16 = 0,

    pub fn write(header: *const HeaderData, writer: *std.Io.Writer) !void {
        try writer.writeInt(u8, @backingInt(PageType.node), .little);
        try writer.writeInt(u8, header.node.node_count, .little);
        try writer.writeInt(u16, header.node.free_mask, .little);
    }

    pub fn read(header: *HeaderData, reader: *std.Io.Reader) !void {
        _ = try reader.takeInt(u8, .little);
        header.node.node_count = try reader.takeInt(u8, .little);
        header.node.free_mask = try reader.takeInt(u16, .little);
    }

    pub const Size = 64;
};

pub const NodeIndexPageHeader = struct {
    entry_count: u16 = 0,
    level: u8 = 0,
    capacity_mask: [6]u64 = @splat(std.math.maxInt(u64)),

    pub fn write(header: *const HeaderData, writer: *std.Io.Writer) !void {
        try writer.writeInt(u8, @backingInt(PageType.node_index), .little);
        try writer.writeInt(u16, header.node_index.entry_count, .little);
        try writer.writeInt(u8, header.node_index.level, .little);

        for (header.node_index.capacity_mask) |mask| {
            try writer.writeInt(u64, mask, .little);
        }
    }

    pub fn read(header: *HeaderData, reader: *std.Io.Reader) !void {
        _ = try reader.takeInt(u8, .little);
        header.node_index.entry_count = try reader.takeInt(u16, .little);
        header.node_index.level = try reader.takeInt(u8, .little);

        for (&header.node_index.capacity_mask) |*mask| {
            mask.* = try reader.takeInt(u64, .little);
        }
    }

    pub const Size = 64;
};

const VersionHistoryPageHeader = struct {};

pub const DirPageHeader = struct {
    entry_count: u16 = 0,

    pub fn write(header: *const HeaderData, writer: *std.Io.Writer) !void {
        try writer.writeInt(u8, @backingInt(PageType.dir), .little);
        try writer.writeInt(u16, header.dir.entry_count, .little);
    }

    pub fn read(header: *HeaderData, reader: *std.Io.Reader) !void {
        _ = try reader.takeInt(u8, .little);
        header.dir.entry_count = try reader.takeInt(u16, .little);
    }

    pub const Size = 64;
};

pub const DirIndexPageHeader = struct {
    entry_count: u16 = 0,
    level: u8 = 0,

    pub fn write(header: *const HeaderData, writer: *std.Io.Writer) !void {
        try writer.writeInt(u8, @backingInt(PageType.dir_index), .little);
        try writer.writeInt(u16, header.dir_index.entry_count, .little);
        try writer.writeInt(u8, header.dir_index.level, .little);
    }

    pub fn read(header: *HeaderData, reader: *std.Io.Reader) !void {
        _ = try reader.takeInt(u8, .little);
        header.dir_index.entry_count = try reader.takeInt(u16, .little);
        header.dir_index.level = try reader.takeInt(u8, .little);
    }

    pub const Size = 64;
};

pub fn invalidHeaderRead(header: *HeaderData, reader: *std.Io.Reader) !void {
    _ = header;
    _ = reader;
    @panic("Attempted to read uninitialized page header");
}

pub fn invalidHeaderWrite(header: *const HeaderData, writer: *std.Io.Writer) !void {
    _ = header;
    _ = writer;
    @panic("Attempted to write uninitialized page header");
}

pub fn parseHeader(header: *PageHeader, reader: *std.Io.Reader) !void {
    const page_type: PageType = @fromBackingInt(try reader.takeInt(u8, .little));
    reader.seek = 0;

    switch (page_type) {
        .node_index => {
            header.read = NodeIndexPageHeader.read;
            header.write = NodeIndexPageHeader.write;
            header.data = .{ .node_index = .{} };
            try NodeIndexPageHeader.read(&header.data, reader);
        },
        .node => {
            header.read = NodePageHeader.read;
            header.write = NodePageHeader.write;
            header.data = .{ .node = .{} };
            try NodePageHeader.read(&header.data, reader);
        },
        .dir => {
            header.read = DirPageHeader.read;
            header.write = DirPageHeader.write;
            header.data = .{ .dir = .{} };
            try DirPageHeader.read(&header.data, reader);
        },
        .dir_index => {
            header.read = DirIndexPageHeader.read;
            header.write = DirIndexPageHeader.write;
            header.data = .{ .dir_index = .{} };
            try DirIndexPageHeader.read(&header.data, reader);
        },
        else => unreachable,
    }
}
