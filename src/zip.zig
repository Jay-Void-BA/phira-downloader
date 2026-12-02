const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const ZipError = error{
    TooLargeForZip32,
    NameTooLong,
    TooManyEntries,
};

const EntryMeta = struct {
    name: []u8,
    crc32: u32,
    size: u32,
    local_header_offset: u32,
    dos_time: u16,
    dos_date: u16,
};

/// Minimal, zero-dependency ZIP archive writer (Store mode + CRC-32 + UTF-8 flags).
/// Ideal for bundling already-compressed Phira `.pez`/`.zip` chart packages without
/// wasting CPU re-compressing compressed archives.
pub const ZipWriter = struct {
    gpa: Allocator,
    io: Io,
    file: Io.File,
    offset: u64 = 0,
    entries: std.ArrayList(EntryMeta) = .empty,

    pub fn init(gpa: Allocator, io: Io, file: Io.File) ZipWriter {
        return .{
            .gpa = gpa,
            .io = io,
            .file = file,
        };
    }

    pub fn deinit(self: *ZipWriter) void {
        for (self.entries.items) |entry| {
            self.gpa.free(entry.name);
        }
        self.entries.deinit(self.gpa);
    }

    fn writeAll(self: *ZipWriter, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        try self.file.writePositionalAll(self.io, bytes, self.offset);
        self.offset += bytes.len;
    }

    pub fn addBytes(self: *ZipWriter, name: []const u8, data: []const u8, unix_secs: i64) !void {
        if (name.len > std.math.maxInt(u16)) return ZipError.NameTooLong;
        if (data.len > std.math.maxInt(u32)) return ZipError.TooLargeForZip32;
        if (self.offset > std.math.maxInt(u32)) return ZipError.TooLargeForZip32;
        if (self.entries.items.len >= std.math.maxInt(u16)) return ZipError.TooManyEntries;

        const crc = std.hash.Crc32.hash(data);
        const dos = toDosDateTime(unix_secs);
        const local_offset: u32 = @intCast(self.offset);
        const size32: u32 = @intCast(data.len);

        var header: [30]u8 = undefined;
        writeLocalHeader(&header, crc, size32, @intCast(name.len), dos.time, dos.date);
        try self.writeAll(&header);
        try self.writeAll(name);
        try self.writeAll(data);

        try self.entries.append(self.gpa, .{
            .name = try self.gpa.dupe(u8, name),
            .crc32 = crc,
            .size = size32,
            .local_header_offset = local_offset,
            .dos_time = dos.time,
            .dos_date = dos.date,
        });
    }

    pub fn addFile(self: *ZipWriter, entry_name: []const u8, src_path: []const u8, unix_secs: i64) !u64 {
        if (entry_name.len > std.math.maxInt(u16)) return ZipError.NameTooLong;
        if (self.offset > std.math.maxInt(u32)) return ZipError.TooLargeForZip32;
        if (self.entries.items.len >= std.math.maxInt(u16)) return ZipError.TooManyEntries;

        var src = try Io.Dir.cwd().openFile(self.io, src_path, .{});
        defer src.close(self.io);

        const st = try src.stat(self.io);
        if (st.size > std.math.maxInt(u32)) return ZipError.TooLargeForZip32;
        if (self.offset + 30 + entry_name.len + st.size > std.math.maxInt(u32)) {
            return ZipError.TooLargeForZip32;
        }

        // Pass 1: compute CRC-32 cleanly in 64 KiB chunks.
        var hasher = std.hash.Crc32.init();
        var buf: [64 * 1024]u8 = undefined;
        var pos: u64 = 0;
        while (pos < st.size) {
            const want: usize = @intCast(@min(@as(u64, buf.len), st.size - pos));
            const n = try src.readPositionalAll(self.io, buf[0..want], pos);
            if (n == 0) break;
            hasher.update(buf[0..n]);
            pos += n;
        }
        const crc = hasher.final();
        const size32: u32 = @intCast(pos);
        const dos = toDosDateTime(unix_secs);
        const local_offset: u32 = @intCast(self.offset);

        var header: [30]u8 = undefined;
        writeLocalHeader(&header, crc, size32, @intCast(entry_name.len), dos.time, dos.date);
        try self.writeAll(&header);
        try self.writeAll(entry_name);

        // Pass 2: stream bytes into archive.
        var wpos: u64 = 0;
        while (wpos < pos) {
            const want: usize = @intCast(@min(@as(u64, buf.len), pos - wpos));
            const n = try src.readPositionalAll(self.io, buf[0..want], wpos);
            if (n == 0) break;
            try self.writeAll(buf[0..n]);
            wpos += n;
        }

        try self.entries.append(self.gpa, .{
            .name = try self.gpa.dupe(u8, entry_name),
            .crc32 = crc,
            .size = size32,
            .local_header_offset = local_offset,
            .dos_time = dos.time,
            .dos_date = dos.date,
        });
        return pos;
    }

    pub fn finish(self: *ZipWriter) !u64 {
        if (self.offset > std.math.maxInt(u32)) return ZipError.TooLargeForZip32;
        const cd_offset: u32 = @intCast(self.offset);

        for (self.entries.items) |entry| {
            var cd: [46]u8 = undefined;
            std.mem.writeInt(u32, cd[0..4], 0x02014b50, .little);
            std.mem.writeInt(u16, cd[4..6], 0x0314, .little); // UNIX + 2.0
            std.mem.writeInt(u16, cd[6..8], 20, .little); // version needed
            std.mem.writeInt(u16, cd[8..10], 0x0800, .little); // UTF-8
            std.mem.writeInt(u16, cd[10..12], 0, .little); // store
            std.mem.writeInt(u16, cd[12..14], entry.dos_time, .little);
            std.mem.writeInt(u16, cd[14..16], entry.dos_date, .little);
            std.mem.writeInt(u32, cd[16..20], entry.crc32, .little);
            std.mem.writeInt(u32, cd[20..24], entry.size, .little);
            std.mem.writeInt(u32, cd[24..28], entry.size, .little);
            std.mem.writeInt(u16, cd[28..30], @intCast(entry.name.len), .little);
            std.mem.writeInt(u16, cd[30..32], 0, .little); // extra len
            std.mem.writeInt(u16, cd[32..34], 0, .little); // comment len
            std.mem.writeInt(u16, cd[34..36], 0, .little); // disk start
            std.mem.writeInt(u16, cd[36..38], 0, .little); // internal attr
            std.mem.writeInt(u32, cd[38..42], 0o100644 << 16, .little); // external attr
            std.mem.writeInt(u32, cd[42..46], entry.local_header_offset, .little);
            try self.writeAll(&cd);
            try self.writeAll(entry.name);
        }

        const cd_size: u32 = @intCast(self.offset - cd_offset);
        const count: u16 = @intCast(self.entries.items.len);

        var eocd: [22]u8 = undefined;
        std.mem.writeInt(u32, eocd[0..4], 0x06054b50, .little);
        std.mem.writeInt(u16, eocd[4..6], 0, .little);
        std.mem.writeInt(u16, eocd[6..8], 0, .little);
        std.mem.writeInt(u16, eocd[8..10], count, .little);
        std.mem.writeInt(u16, eocd[10..12], count, .little);
        std.mem.writeInt(u32, eocd[12..16], cd_size, .little);
        std.mem.writeInt(u32, eocd[16..20], cd_offset, .little);
        std.mem.writeInt(u16, eocd[20..22], 0, .little);
        try self.writeAll(&eocd);

        return self.offset;
    }
};

fn writeLocalHeader(buf: *[30]u8, crc: u32, size: u32, name_len: u16, dos_time: u16, dos_date: u16) void {
    std.mem.writeInt(u32, buf[0..4], 0x04034b50, .little);
    std.mem.writeInt(u16, buf[4..6], 20, .little);
    std.mem.writeInt(u16, buf[6..8], 0x0800, .little); // UTF-8 filename flag
    std.mem.writeInt(u16, buf[8..10], 0, .little); // Store
    std.mem.writeInt(u16, buf[10..12], dos_time, .little);
    std.mem.writeInt(u16, buf[12..14], dos_date, .little);
    std.mem.writeInt(u32, buf[14..18], crc, .little);
    std.mem.writeInt(u32, buf[18..22], size, .little);
    std.mem.writeInt(u32, buf[22..26], size, .little);
    std.mem.writeInt(u16, buf[26..28], name_len, .little);
    std.mem.writeInt(u16, buf[28..30], 0, .little);
}

const DosDateTime = struct {
    time: u16,
    date: u16,
};

fn toDosDateTime(unix_secs: i64) DosDateTime {
    const secs: u64 = if (unix_secs > 0) @intCast(unix_secs) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();

    const year: u16 = if (yd.year < 1980) 0 else @intCast(@min(yd.year - 1980, 127));
    const month: u16 = md.month.numeric();
    const day: u16 = @as(u16, md.day_index) + 1;

    const hour: u16 = ds.getHoursIntoDay();
    const min: u16 = ds.getMinutesIntoHour();
    const sec2: u16 = ds.getSecondsIntoMinute() / 2;

    return .{
        .time = (hour << 11) | (min << 5) | sec2,
        .date = (year << 9) | (month << 5) | day,
    };
}

test "ZipWriter creates valid standard zip archive" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var out_file = try tmp.dir.createFile(io, "bundle.zip", .{ .read = true });
    defer out_file.close(io);

    var zw = ZipWriter.init(gpa, io, out_file);
    defer zw.deinit();

    try zw.addBytes("hello.txt", "Hello Phira!", 1796212800);
    try zw.addBytes("export.json", "{\"version\":\"0.8.3\"}", 1796212800);
    const total = try zw.finish();
    try std.testing.expect(total > 100);

    var rbuf: [4096]u8 = undefined;
    var reader = out_file.reader(io, &rbuf);
    var iter = try std.zip.Iterator.init(&reader);

    var count: usize = 0;
    while (try iter.next()) |entry| {
        try std.testing.expectEqual(std.zip.CompressionMethod.store, entry.compression_method);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}
