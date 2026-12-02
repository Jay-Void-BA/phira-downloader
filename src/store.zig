const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Session = struct {
    token: []const u8,
    refresh_token: []const u8 = "",
    user_id: ?i32 = null,
};

pub const DownloadedChart = struct {
    id: i32,
    name: []const u8,
    level: []const u8,
    difficulty: f64,
    charter: []const u8,
    composer: []const u8,
    file_name: []const u8,
    size: u64,
    downloaded_at: i64,

    pub fn clone(self: DownloadedChart, gpa: Allocator) Allocator.Error!DownloadedChart {
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        const level = try gpa.dupe(u8, self.level);
        errdefer gpa.free(level);
        const charter = try gpa.dupe(u8, self.charter);
        errdefer gpa.free(charter);
        const composer = try gpa.dupe(u8, self.composer);
        errdefer gpa.free(composer);
        const file_name = try gpa.dupe(u8, self.file_name);
        errdefer gpa.free(file_name);

        return .{
            .id = self.id,
            .name = name,
            .level = level,
            .difficulty = self.difficulty,
            .charter = charter,
            .composer = composer,
            .file_name = file_name,
            .size = self.size,
            .downloaded_at = self.downloaded_at,
        };
    }

    pub fn deinit(self: *const DownloadedChart, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.level);
        gpa.free(self.charter);
        gpa.free(self.composer);
        gpa.free(self.file_name);
    }
};

pub const PackageInfo = struct {
    file_name: []const u8,
    size: u64,
    modified_at: i64,

    pub fn deinit(self: *const PackageInfo, gpa: Allocator) void {
        gpa.free(self.file_name);
    }
};

pub const Store = struct {
    gpa: Allocator,
    io: Io,
    data_dir: []u8,
    charts_dir: []u8,
    packages_dir: []u8,
    session_path: []u8,
    index_path: []u8,
    mutex: Io.Mutex = .init,
    downloads: std.ArrayList(DownloadedChart) = .empty,

    pub fn init(gpa: Allocator, io: Io, data_dir: []const u8) !Store {
        const owned_dir = try gpa.dupe(u8, data_dir);
        errdefer gpa.free(owned_dir);

        const charts_dir = try std.fs.path.join(gpa, &.{ owned_dir, "charts" });
        errdefer gpa.free(charts_dir);

        const packages_dir = try std.fs.path.join(gpa, &.{ owned_dir, "packages" });
        errdefer gpa.free(packages_dir);

        const session_path = try std.fs.path.join(gpa, &.{ owned_dir, "session.json" });
        errdefer gpa.free(session_path);

        const index_path = try std.fs.path.join(gpa, &.{ owned_dir, "downloads.json" });
        errdefer gpa.free(index_path);

        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(io, owned_dir);
        try cwd.createDirPath(io, charts_dir);
        try cwd.createDirPath(io, packages_dir);

        var store: Store = .{
            .gpa = gpa,
            .io = io,
            .data_dir = owned_dir,
            .charts_dir = charts_dir,
            .packages_dir = packages_dir,
            .session_path = session_path,
            .index_path = index_path,
        };
        store.loadDownloads() catch {};
        return store;
    }

    pub fn deinit(self: *Store) void {
        for (self.downloads.items) |*item| item.deinit(self.gpa);
        self.downloads.deinit(self.gpa);
        self.gpa.free(self.index_path);
        self.gpa.free(self.session_path);
        self.gpa.free(self.packages_dir);
        self.gpa.free(self.charts_dir);
        self.gpa.free(self.data_dir);
    }

    pub fn loadSession(self: *Store, gpa: Allocator) !?Session {
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, self.session_path, gpa, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer gpa.free(bytes);

        const parsed = std.json.parseFromSlice(Session, gpa, bytes, .{
            .ignore_unknown_fields = true,
        }) catch return null;
        defer parsed.deinit();

        if (parsed.value.token.len == 0) return null;
        const token = try gpa.dupe(u8, parsed.value.token);
        errdefer gpa.free(token);
        const refresh = try gpa.dupe(u8, parsed.value.refresh_token);
        return .{
            .token = token,
            .refresh_token = refresh,
            .user_id = parsed.value.user_id,
        };
    }

    pub fn saveSession(self: *Store, session: Session) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const payload = try std.json.Stringify.valueAlloc(self.gpa, session, .{ .whitespace = .indent_2 });
        defer self.gpa.free(payload);

        try Io.Dir.cwd().writeFile(self.io, .{
            .sub_path = self.session_path,
            .data = payload,
        });
    }

    pub fn clearSession(self: *Store) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        Io.Dir.cwd().deleteFile(self.io, self.session_path) catch {};
    }

    fn loadDownloads(self: *Store) !void {
        const bytes = Io.Dir.cwd().readFileAlloc(self.io, self.index_path, self.gpa, .limited(8 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.gpa.free(bytes);

        const parsed = std.json.parseFromSlice([]DownloadedChart, self.gpa, bytes, .{
            .ignore_unknown_fields = true,
        }) catch return;
        defer parsed.deinit();

        for (parsed.value) |item| {
            const full_path = try std.fs.path.join(self.gpa, &.{ self.charts_dir, item.file_name });
            defer self.gpa.free(full_path);

            const st = Io.Dir.cwd().statFile(self.io, full_path, .{}) catch continue;
            var cloned = try item.clone(self.gpa);
            cloned.size = st.size;
            try self.downloads.append(self.gpa, cloned);
        }
    }

    fn persistDownloadsLocked(self: *Store) !void {
        const payload = try std.json.Stringify.valueAlloc(self.gpa, self.downloads.items, .{ .whitespace = .indent_2 });
        defer self.gpa.free(payload);

        try Io.Dir.cwd().writeFile(self.io, .{
            .sub_path = self.index_path,
            .data = payload,
        });
    }

    pub fn upsertDownload(self: *Store, chart: DownloadedChart) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const cloned = try chart.clone(self.gpa);
        for (self.downloads.items) |*existing| {
            if (existing.id == chart.id) {
                if (!std.mem.eql(u8, existing.file_name, chart.file_name)) {
                    if (std.fs.path.join(self.gpa, &.{ self.charts_dir, existing.file_name })) |old_path| {
                        defer self.gpa.free(old_path);
                        Io.Dir.cwd().deleteFile(self.io, old_path) catch {};
                    } else |_| {}
                }
                existing.deinit(self.gpa);
                existing.* = cloned;
                try self.persistDownloadsLocked();
                return;
            }
        }
        try self.downloads.append(self.gpa, cloned);
        try self.persistDownloadsLocked();
    }

    pub fn removeDownload(self: *Store, chart_id: i32) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.downloads.items, 0..) |item, idx| {
            if (item.id == chart_id) {
                if (std.fs.path.join(self.gpa, &.{ self.charts_dir, item.file_name })) |full_path| {
                    defer self.gpa.free(full_path);
                    Io.Dir.cwd().deleteFile(self.io, full_path) catch {};
                } else |_| {}
                var removed = self.downloads.orderedRemove(idx);
                removed.deinit(self.gpa);
                try self.persistDownloadsLocked();
                return true;
            }
        }
        return false;
    }

    pub fn getDownloaded(self: *Store, gpa: Allocator, chart_id: i32) !?DownloadedChart {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.downloads.items) |item| {
            if (item.id == chart_id) {
                return try item.clone(gpa);
            }
        }
        return null;
    }

    pub fn listDownloads(self: *Store, gpa: Allocator) ![]DownloadedChart {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var out = try gpa.alloc(DownloadedChart, self.downloads.items.len);
        var count: usize = 0;
        errdefer {
            for (out[0..count]) |*it| it.deinit(gpa);
            gpa.free(out);
        }
        for (self.downloads.items) |item| {
            out[count] = try item.clone(gpa);
            count += 1;
        }
        return out;
    }

    pub fn chartPath(self: *Store, gpa: Allocator, file_name: []const u8) ![]u8 {
        return std.fs.path.join(gpa, &.{ self.charts_dir, file_name });
    }

    pub fn packagePath(self: *Store, gpa: Allocator, file_name: []const u8) ![]u8 {
        return std.fs.path.join(gpa, &.{ self.packages_dir, file_name });
    }

    pub fn listPackages(self: *Store, gpa: Allocator) ![]PackageInfo {
        var dir = try Io.Dir.cwd().openDir(self.io, self.packages_dir, .{ .iterate = true });
        defer dir.close(self.io);

        var list: std.ArrayList(PackageInfo) = .empty;
        errdefer {
            for (list.items) |*item| item.deinit(gpa);
            list.deinit(gpa);
        }

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".zip")) continue;
            const st = dir.statFile(self.io, entry.name, .{}) catch continue;
            try list.append(gpa, .{
                .file_name = try gpa.dupe(u8, entry.name),
                .size = st.size,
                .modified_at = st.mtime.toSeconds(),
            });
        }

        std.mem.sort(PackageInfo, list.items, {}, struct {
            fn lessThan(_: void, a: PackageInfo, b: PackageInfo) bool {
                return a.modified_at > b.modified_at;
            }
        }.lessThan);

        return try list.toOwnedSlice(gpa);
    }
};

pub fn sanitizeFileName(gpa: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var prev_space = false;
    var i: usize = 0;
    while (i < raw.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(raw[i]) catch 1;
        const end = @min(i + seq_len, raw.len);
        const slice = raw[i..end];
        i = end;

        if (slice.len == 1) {
            const c = slice[0];
            if (c < 0x20 or c == 0x7f) continue;
            const forbidden = switch (c) {
                '/', '\\', ':', '*', '?', '"', '<', '>', '|' => true,
                else => false,
            };
            const ch: u8 = if (forbidden) '_' else c;
            if (ch == ' ') {
                if (prev_space or out.items.len == 0) continue;
                prev_space = true;
            } else {
                prev_space = false;
            }
            if (out.items.len + 1 > 80) break;
            try out.append(gpa, ch);
        } else {
            if (out.items.len + slice.len > 80) break;
            prev_space = false;
            try out.appendSlice(gpa, slice);
        }
    }

    while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '.')) {
        _ = out.pop();
    }
    var start: usize = 0;
    while (start < out.items.len and (out.items[start] == ' ' or out.items[start] == '.')) {
        start += 1;
    }
    if (start > 0) {
        const rest_len = out.items.len - start;
        std.mem.copyForwards(u8, out.items[0..rest_len], out.items[start..]);
        out.shrinkRetainingCapacity(rest_len);
    }
    if (out.items.len == 0) {
        try out.appendSlice(gpa, "chart");
    }
    return try out.toOwnedSlice(gpa);
}

pub fn isSafeSegment(name: []const u8) bool {
    if (name.len == 0 or name.len > 200) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    if (std.mem.findPosLinear(u8, name, 0, "..") != null) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0) return false;
    }
    return true;
}

pub fn formatIso8601(buf: *[20]u8, unix_secs: i64) []const u8 {
    const secs: u64 = if (unix_secs > 0) @intCast(unix_secs) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        @as(u8, md.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch unreachable;
}

pub fn formatCompactTimestamp(buf: *[15]u8, unix_secs: i64) []const u8 {
    const secs: u64 = if (unix_secs > 0) @intCast(unix_secs) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        @as(u8, md.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch unreachable;
}

pub fn urlEncode(gpa: Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const hex = "0123456789ABCDEF";
    for (input) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(gpa, c);
        } else {
            try out.appendSlice(gpa, &.{ '%', hex[c >> 4], hex[c & 0x0f] });
        }
    }
    return try out.toOwnedSlice(gpa);
}

pub fn urlDecode(gpa: Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '+') {
            try out.append(gpa, ' ');
            i += 1;
        } else if (input[i] == '%' and i + 2 < input.len) {
            const hi = std.fmt.charToDigit(input[i + 1], 16) catch {
                try out.append(gpa, input[i]);
                i += 1;
                continue;
            };
            const lo = std.fmt.charToDigit(input[i + 2], 16) catch {
                try out.append(gpa, input[i]);
                i += 1;
                continue;
            };
            try out.append(gpa, (hi << 4) | lo);
            i += 3;
        } else {
            try out.append(gpa, input[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(gpa);
}

test "sanitizeFileName cleans illegal characters and preserves utf8" {
    const gpa = std.testing.allocator;
    const s1 = try sanitizeFileName(gpa, "  ../A:B*C?\"D<E>F|G/H\\I..  ");
    defer gpa.free(s1);
    try std.testing.expectEqualStrings("_A_B_C__D_E_F_G_H_I", s1);

    const s2 = try sanitizeFileName(gpa, "谱面 / 测试:15");
    defer gpa.free(s2);
    try std.testing.expectEqualStrings("谱面 _ 测试_15", s2);

    const s3 = try sanitizeFileName(gpa, "   ...   ");
    defer gpa.free(s3);
    try std.testing.expectEqualStrings("chart", s3);
}

test "isSafeSegment blocks traversal" {
    try std.testing.expect(isSafeSegment("phira-pack-20261202.zip"));
    try std.testing.expect(!isSafeSegment(""));
    try std.testing.expect(!isSafeSegment(".."));
    try std.testing.expect(!isSafeSegment("../secret.zip"));
    try std.testing.expect(!isSafeSegment("a/b.zip"));
    try std.testing.expect(!isSafeSegment("a\\b.zip"));
}

test "formatIso8601 and urlEncode/urlDecode" {
    var buf: [20]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", formatIso8601(&buf, 0));
    try std.testing.expectEqualStrings("2026-12-02T12:00:00Z", formatIso8601(&buf, 1796212800));

    const gpa = std.testing.allocator;
    const enc = try urlEncode(gpa, "hello 世界 & 1+2");
    defer gpa.free(enc);
    const dec = try urlDecode(gpa, enc);
    defer gpa.free(dec);
    try std.testing.expectEqualStrings("hello 世界 & 1+2", dec);
}
