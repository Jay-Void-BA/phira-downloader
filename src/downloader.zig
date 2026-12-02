const std = @import("std");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;
const store_mod = @import("store.zig");
const phira_mod = @import("phira.zig");

pub const MAX_POOL_WORKERS: u32 = 16;
pub const MAX_CHUNKS: u32 = 16;
const MIN_CHUNK_FILE_SIZE: u64 = 256 * 1024;
const MIN_CHUNK_SIZE: u64 = 128 * 1024;

pub const TaskStatus = enum {
    queued,
    downloading,
    done,
    failed,
    cancelled,

    pub fn asStr(self: TaskStatus) []const u8 {
        return switch (self) {
            .queued => "queued",
            .downloading => "downloading",
            .done => "done",
            .failed => "failed",
            .cancelled => "cancelled",
        };
    }
};

pub const ByteRange = struct {
    start: u64,
    end: u64, // inclusive

    pub fn len(self: ByteRange) u64 {
        return self.end - self.start + 1;
    }
};

pub fn splitByteRanges(gpa: Allocator, total_size: u64, desired_chunks: u32) ![]ByteRange {
    if (total_size == 0) return try gpa.alloc(ByteRange, 0);
    const max_by_size: u32 = @intCast(@max(@as(u64, 1), total_size / MIN_CHUNK_SIZE));
    const count: u32 = std.math.clamp(desired_chunks, 1, @min(MAX_CHUNKS, max_by_size));
    const ranges = try gpa.alloc(ByteRange, count);
    const base = total_size / count;
    const rem = total_size % count;
    var cursor: u64 = 0;
    for (0..count) |i| {
        const part_len = base + @as(u64, if (i < rem) 1 else 0);
        ranges[i] = .{
            .start = cursor,
            .end = cursor + part_len - 1,
        };
        cursor += part_len;
    }
    return ranges;
}

pub const EnqueueInput = struct {
    id: i32,
    name: []const u8 = "",
    level: []const u8 = "",
    difficulty: f64 = 0,
    charter: []const u8 = "",
    composer: []const u8 = "",
    illustration: []const u8 = "",
    file: []const u8 = "",
};

pub const TaskSnapshot = struct {
    id: i32,
    name: []const u8,
    level: []const u8,
    difficulty: f64,
    charter: []const u8,
    composer: []const u8,
    illustration: []const u8,
    status: []const u8,
    downloaded_bytes: u64,
    total_bytes: u64,
    speed_bps: u64,
    active_chunks: u32,
    total_chunks: u32,
    file_name: []const u8,
    error_msg: []const u8,
    updated_at: i64,

    pub fn deinit(self: *const TaskSnapshot, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.level);
        gpa.free(self.charter);
        gpa.free(self.composer);
        gpa.free(self.illustration);
        gpa.free(self.file_name);
        gpa.free(self.error_msg);
    }
};

fn Atomic64(comptime T: type) type {
    if (@bitSizeOf(usize) >= 64) {
        return std.atomic.Value(T);
    }
    return struct {
        const Self = @This();
        lock: std.atomic.Value(u32) = .init(0),
        raw: T,

        pub fn init(val: T) Self {
            return .{ .raw = val };
        }

        inline fn acquireLock(self: *Self) void {
            while (self.lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
                std.atomic.spinLoopHint();
            }
        }

        inline fn releaseLock(self: *Self) void {
            self.lock.store(0, .release);
        }

        pub fn load(self: *Self, comptime _: std.builtin.AtomicOrder) T {
            self.acquireLock();
            defer self.releaseLock();
            return self.raw;
        }

        pub fn store(self: *Self, val: T, comptime _: std.builtin.AtomicOrder) void {
            self.acquireLock();
            defer self.releaseLock();
            self.raw = val;
        }

        pub fn fetchAdd(self: *Self, delta: T, comptime _: std.builtin.AtomicOrder) T {
            self.acquireLock();
            defer self.releaseLock();
            const old = self.raw;
            self.raw = old +% delta;
            return old;
        }

        pub fn fetchSub(self: *Self, delta: T, comptime _: std.builtin.AtomicOrder) T {
            self.acquireLock();
            defer self.releaseLock();
            const old = self.raw;
            self.raw = old -% delta;
            return old;
        }
    };
}

const DownloadTask = struct {
    id: i32,
    name: []u8,
    level: []u8,
    difficulty: f64,
    charter: []u8,
    composer: []u8,
    illustration: []u8,
    file_url: []u8,
    file_name: []u8,
    error_msg: []u8,
    status: TaskStatus,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    downloaded_bytes: Atomic64(u64) = .init(0),
    total_bytes: Atomic64(u64) = .init(0),
    active_chunks: std.atomic.Value(u32) = .init(0),
    total_chunks: std.atomic.Value(u32) = .init(1),
    started_ms: Atomic64(i64) = .init(0),
    finished_ms: Atomic64(i64) = .init(0),
    updated_at: i64,

    fn deinit(self: *DownloadTask, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.level);
        gpa.free(self.charter);
        gpa.free(self.composer);
        gpa.free(self.illustration);
        gpa.free(self.file_url);
        gpa.free(self.file_name);
        gpa.free(self.error_msg);
        gpa.destroy(self);
    }

    fn setError(self: *DownloadTask, gpa: Allocator, msg: []const u8) void {
        gpa.free(self.error_msg);
        self.error_msg = gpa.dupe(u8, msg) catch gpa.dupe(u8, "") catch unreachable;
    }
};

pub const DownloadManager = struct {
    gpa: Allocator,
    io: Io,
    phira: *phira_mod.PhiraClient,
    store: *store_mod.Store,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    shutdown: std.atomic.Value(bool) = .init(false),
    max_workers: std.atomic.Value(u32),
    chunks_per_file: std.atomic.Value(u32),
    active_workers: u32 = 0,
    tasks: std.ArrayList(*DownloadTask) = .empty,
    threads: std.ArrayList(std.Thread) = .empty,

    pub fn init(
        gpa: Allocator,
        io: Io,
        phira: *phira_mod.PhiraClient,
        store: *store_mod.Store,
        workers: u32,
        chunks: u32,
    ) DownloadManager {
        return .{
            .gpa = gpa,
            .io = io,
            .phira = phira,
            .store = store,
            .max_workers = .init(std.math.clamp(workers, 1, MAX_POOL_WORKERS)),
            .chunks_per_file = .init(std.math.clamp(chunks, 1, MAX_CHUNKS)),
        };
    }

    pub fn start(self: *DownloadManager) !void {
        const want = self.max_workers.load(.acquire);
        try self.ensureThreadsLocked(want);
    }

    fn ensureThreadsLocked(self: *DownloadManager, want: u32) !void {
        while (self.threads.items.len < want) {
            const th = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, workerLoop, .{self});
            try self.threads.append(self.gpa, th);
        }
    }

    pub fn deinit(self: *DownloadManager) void {
        self.shutdown.store(true, .release);
        {
            self.mutex.lockUncancelable(self.io);
            for (self.tasks.items) |task| {
                task.cancel_flag.store(true, .release);
            }
            self.cond.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
        for (self.threads.items) |th| {
            th.join();
        }
        self.threads.deinit(self.gpa);

        for (self.tasks.items) |task| {
            task.deinit(self.gpa);
        }
        self.tasks.deinit(self.gpa);
    }

    pub fn setConfig(self: *DownloadManager, workers: ?u32, chunks: ?u32) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (workers) |w| {
            const clamped = std.math.clamp(w, 1, MAX_POOL_WORKERS);
            self.max_workers.store(clamped, .release);
            try self.ensureThreadsLocked(clamped);
            self.cond.broadcast(self.io);
        }
        if (chunks) |c| {
            const clamped = std.math.clamp(c, 1, MAX_CHUNKS);
            self.chunks_per_file.store(clamped, .release);
        }
    }

    pub fn getWorkers(self: *DownloadManager) u32 {
        return self.max_workers.load(.acquire);
    }

    pub fn getChunks(self: *DownloadManager) u32 {
        return self.chunks_per_file.load(.acquire);
    }

    pub fn enqueue(self: *DownloadManager, input: EnqueueInput) !bool {
        if (input.id <= 0) return false;
        const now_s = Io.Clock.real.now(self.io).toSeconds();

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.tasks.items) |existing| {
            if (existing.id == input.id) {
                if (existing.status == .queued or existing.status == .downloading) {
                    return false;
                }
                // Re-queue existing finished/failed/cancelled task
                existing.cancel_flag.store(false, .release);
                existing.downloaded_bytes.store(0, .release);
                existing.total_bytes.store(0, .release);
                existing.active_chunks.store(0, .release);
                existing.total_chunks.store(self.chunks_per_file.load(.acquire), .release);
                existing.started_ms.store(0, .release);
                existing.finished_ms.store(0, .release);
                existing.setError(self.gpa, "");
                existing.status = .queued;
                existing.updated_at = now_s;
                self.cond.signal(self.io);
                return true;
            }
        }

        const task = try self.gpa.create(DownloadTask);
        errdefer self.gpa.destroy(task);

        const default_name = if (input.name.len > 0)
            try self.gpa.dupe(u8, input.name)
        else
            try std.fmt.allocPrint(self.gpa, "Chart #{d}", .{input.id});
        errdefer self.gpa.free(default_name);

        task.* = .{
            .id = input.id,
            .name = default_name,
            .level = try self.gpa.dupe(u8, input.level),
            .difficulty = input.difficulty,
            .charter = try self.gpa.dupe(u8, input.charter),
            .composer = try self.gpa.dupe(u8, input.composer),
            .illustration = try self.gpa.dupe(u8, input.illustration),
            .file_url = try self.gpa.dupe(u8, input.file),
            .file_name = try self.gpa.dupe(u8, ""),
            .error_msg = try self.gpa.dupe(u8, ""),
            .status = .queued,
            .total_chunks = .init(self.chunks_per_file.load(.acquire)),
            .updated_at = now_s,
        };

        try self.tasks.append(self.gpa, task);
        self.cond.signal(self.io);
        return true;
    }

    pub fn cancel(self: *DownloadManager, chart_id: i32) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.tasks.items) |task| {
            if (task.id == chart_id) {
                task.cancel_flag.store(true, .release);
                if (task.status == .queued) {
                    task.status = .cancelled;
                    task.updated_at = Io.Clock.real.now(self.io).toSeconds();
                }
                return true;
            }
        }
        return false;
    }

    pub fn retry(self: *DownloadManager, chart_id: i32) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.tasks.items) |task| {
            if (task.id == chart_id) {
                if (task.status == .queued or task.status == .downloading) return false;
                task.cancel_flag.store(false, .release);
                task.downloaded_bytes.store(0, .release);
                task.total_bytes.store(0, .release);
                task.active_chunks.store(0, .release);
                task.total_chunks.store(self.chunks_per_file.load(.acquire), .release);
                task.started_ms.store(0, .release);
                task.finished_ms.store(0, .release);
                task.setError(self.gpa, "");
                task.status = .queued;
                task.updated_at = Io.Clock.real.now(self.io).toSeconds();
                self.cond.signal(self.io);
                return true;
            }
        }
        return false;
    }

    pub fn removeTask(self: *DownloadManager, chart_id: i32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var i: usize = 0;
        while (i < self.tasks.items.len) {
            const task = self.tasks.items[i];
            if (task.id == chart_id and task.status != .downloading) {
                _ = self.tasks.orderedRemove(i);
                task.deinit(self.gpa);
            } else {
                i += 1;
            }
        }
    }

    pub fn clearFinished(self: *DownloadManager) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.tasks.items.len) {
            const task = self.tasks.items[i];
            if (task.status == .done or task.status == .failed or task.status == .cancelled) {
                _ = self.tasks.orderedRemove(i);
                task.deinit(self.gpa);
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    pub fn snapshot(self: *DownloadManager, gpa: Allocator) ![]TaskSnapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const now_ms = Io.Clock.real.now(self.io).toMilliseconds();
        var out = try gpa.alloc(TaskSnapshot, self.tasks.items.len);
        var count: usize = 0;
        errdefer {
            for (out[0..count]) |*s| s.deinit(gpa);
            gpa.free(out);
        }

        // Return newest tasks first for UX clarity.
        var idx: usize = self.tasks.items.len;
        while (idx > 0) {
            idx -= 1;
            const t = self.tasks.items[idx];
            const dl = t.downloaded_bytes.load(.monotonic);
            const started = t.started_ms.load(.monotonic);
            const fin = t.finished_ms.load(.monotonic);
            const end_ms = if (fin > 0) fin else now_ms;
            const elapsed_ms: i64 = if (started > 0 and end_ms > started) end_ms - started else 0;
            const speed: u64 = if (elapsed_ms > 50 and dl > 0)
                @intCast(@divTrunc(@as(u128, dl) * 1000, @as(u128, @intCast(elapsed_ms))))
            else
                0;

            out[count] = .{
                .id = t.id,
                .name = try gpa.dupe(u8, t.name),
                .level = try gpa.dupe(u8, t.level),
                .difficulty = t.difficulty,
                .charter = try gpa.dupe(u8, t.charter),
                .composer = try gpa.dupe(u8, t.composer),
                .illustration = try gpa.dupe(u8, t.illustration),
                .status = t.status.asStr(),
                .downloaded_bytes = dl,
                .total_bytes = t.total_bytes.load(.monotonic),
                .speed_bps = speed,
                .active_chunks = t.active_chunks.load(.monotonic),
                .total_chunks = t.total_chunks.load(.monotonic),
                .file_name = try gpa.dupe(u8, t.file_name),
                .error_msg = try gpa.dupe(u8, t.error_msg),
                .updated_at = t.updated_at,
            };
            count += 1;
        }
        return out;
    }

    fn workerLoop(self: *DownloadManager) void {
        while (true) {
            const task = self.pickNextTask() orelse return;
            self.executeTask(task);
            self.mutex.lockUncancelable(self.io);
            self.active_workers -= 1;
            self.cond.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
    }

    fn pickNextTask(self: *DownloadManager) ?*DownloadTask {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        while (!self.shutdown.load(.acquire)) {
            const limit = self.max_workers.load(.acquire);
            if (self.active_workers < limit) {
                for (self.tasks.items) |task| {
                    if (task.status == .queued) {
                        task.status = .downloading;
                        task.started_ms.store(Io.Clock.real.now(self.io).toMilliseconds(), .release);
                        task.updated_at = Io.Clock.real.now(self.io).toSeconds();
                        self.active_workers += 1;
                        return task;
                    }
                }
            }
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
        return null;
    }

    fn executeTask(self: *DownloadManager, task: *DownloadTask) void {
        self.executeTaskInner(task) catch |err| {
            const now_ts = Io.Clock.real.now(self.io);
            task.finished_ms.store(now_ts.toMilliseconds(), .release);
            task.active_chunks.store(0, .release);

            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            task.updated_at = now_ts.toSeconds();
            if (task.cancel_flag.load(.acquire) or err == error.Cancelled) {
                task.status = .cancelled;
                task.setError(self.gpa, "已取消");
            } else {
                task.status = .failed;
                var ebuf: [128]u8 = undefined;
                const msg = std.fmt.bufPrint(&ebuf, "下载失败: {s}", .{@errorName(err)}) catch "下载失败";
                task.setError(self.gpa, msg);
            }
        };
    }

    fn executeTaskInner(self: *DownloadManager, task: *DownloadTask) !void {
        if (task.cancel_flag.load(.acquire)) return error.Cancelled;

        // Fetch full chart metadata if caller only supplied chart ID.
        const need_meta = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk task.file_url.len == 0;
        };
        if (need_meta) {
            const meta = try self.phira.fetchChartMeta(self.gpa, task.id);
            defer meta.deinit(self.gpa);

            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.gpa.free(task.name);
            self.gpa.free(task.level);
            self.gpa.free(task.charter);
            self.gpa.free(task.composer);
            self.gpa.free(task.illustration);
            self.gpa.free(task.file_url);
            task.name = try self.gpa.dupe(u8, meta.name);
            task.level = try self.gpa.dupe(u8, meta.level);
            task.difficulty = meta.difficulty;
            task.charter = try self.gpa.dupe(u8, meta.charter);
            task.composer = try self.gpa.dupe(u8, meta.composer);
            task.illustration = try self.gpa.dupe(u8, meta.illustration);
            task.file_url = try self.gpa.dupe(u8, meta.file);
        }

        const file_url = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk try self.gpa.dupe(u8, task.file_url);
        };
        defer self.gpa.free(file_url);

        const chart_name = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            break :blk try self.gpa.dupe(u8, task.name);
        };
        defer self.gpa.free(chart_name);

        const safe_name = try store_mod.sanitizeFileName(self.gpa, chart_name);
        defer self.gpa.free(safe_name);

        const final_name = try std.fmt.allocPrint(self.gpa, "{d}_{s}.pez", .{ task.id, safe_name });
        defer self.gpa.free(final_name);

        const final_path = try self.store.chartPath(self.gpa, final_name);
        defer self.gpa.free(final_path);

        const part_path = try std.fmt.allocPrint(self.gpa, "{s}.part", .{final_path});
        defer self.gpa.free(part_path);

        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        var client = self.phira.makeHttpClient(arena_state.allocator());
        defer client.deinit();

        const resolved = try self.phira.resolveDownloadTarget(self.gpa, &client, file_url);
        defer resolved.deinit(self.gpa);

        if (task.cancel_flag.load(.acquire)) return error.Cancelled;
        if (resolved.total_size) |sz| {
            task.total_bytes.store(sz, .release);
        }

        const cwd = Io.Dir.cwd();
        var part_file = try cwd.createFile(self.io, part_path, .{
            .read = true,
            .truncate = true,
        });
        var keep_part = false;
        defer {
            part_file.close(self.io);
            if (!keep_part) {
                cwd.deleteFile(self.io, part_path) catch {};
            }
        }

        const desired_chunks = self.chunks_per_file.load(.acquire);
        const final_size: u64 = if (resolved.supports_range and resolved.total_size != null and resolved.total_size.? >= MIN_CHUNK_FILE_SIZE and desired_chunks > 1)
            try self.downloadChunked(&client, resolved.final_url, resolved.total_size.?, desired_chunks, part_file, task)
        else
            try self.downloadSingleStream(&client, resolved.final_url, part_file, task);

        if (task.cancel_flag.load(.acquire)) return error.Cancelled;

        part_file.close(self.io);
        keep_part = true;
        errdefer cwd.deleteFile(self.io, part_path) catch {};

        try Io.Dir.rename(cwd, part_path, cwd, final_path, self.io);

        const now_ts = Io.Clock.real.now(self.io);
        const now_s = now_ts.toSeconds();
        task.total_bytes.store(final_size, .release);
        task.downloaded_bytes.store(final_size, .release);
        task.finished_ms.store(now_ts.toMilliseconds(), .release);
        task.active_chunks.store(0, .release);

        var saved_level: []u8 = undefined;
        var saved_charter: []u8 = undefined;
        var saved_composer: []u8 = undefined;
        var saved_diff: f64 = 0;

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.gpa.free(task.file_name);
            task.file_name = try self.gpa.dupe(u8, final_name);
            saved_level = try self.gpa.dupe(u8, task.level);
            saved_charter = try self.gpa.dupe(u8, task.charter);
            saved_composer = try self.gpa.dupe(u8, task.composer);
            saved_diff = task.difficulty;
        }
        defer self.gpa.free(saved_level);
        defer self.gpa.free(saved_charter);
        defer self.gpa.free(saved_composer);

        try self.store.upsertDownload(.{
            .id = task.id,
            .name = chart_name,
            .level = saved_level,
            .difficulty = saved_diff,
            .charter = saved_charter,
            .composer = saved_composer,
            .file_name = final_name,
            .size = final_size,
            .downloaded_at = now_s,
        });

        self.mutex.lockUncancelable(self.io);
        task.status = .done;
        task.updated_at = now_s;
        self.mutex.unlock(self.io);
    }

    const ChunkWorkerCtx = struct {
        io: Io,
        client: *http.Client,
        url: []const u8,
        range: ByteRange,
        file: Io.File,
        task: *DownloadTask,
        err: ?anyerror = null,
    };

    fn downloadChunked(
        self: *DownloadManager,
        client: *http.Client,
        url: []const u8,
        total_size: u64,
        desired_chunks: u32,
        file: Io.File,
        task: *DownloadTask,
    ) !u64 {
        try file.setLength(self.io, total_size);

        const ranges = try splitByteRanges(self.gpa, total_size, desired_chunks);
        defer self.gpa.free(ranges);

        task.total_chunks.store(@intCast(ranges.len), .release);
        task.active_chunks.store(0, .release);

        const ctxs = try self.gpa.alloc(ChunkWorkerCtx, ranges.len);
        defer self.gpa.free(ctxs);
        const threads = try self.gpa.alloc(?std.Thread, ranges.len);
        defer self.gpa.free(threads);
        @memset(threads, null);

        for (ranges, 0..) |r, i| {
            ctxs[i] = .{
                .io = self.io,
                .client = client,
                .url = url,
                .range = r,
                .file = file,
                .task = task,
            };
        }

        var spawn_err: ?anyerror = null;
        for (0..ranges.len) |i| {
            threads[i] = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, chunkWorkerMain, .{&ctxs[i]}) catch |err| {
                spawn_err = err;
                task.cancel_flag.store(true, .release);
                break;
            };
        }

        for (threads) |maybe_th| {
            if (maybe_th) |th| th.join();
        }

        if (spawn_err) |e| return e;
        if (task.cancel_flag.load(.acquire)) return error.Cancelled;
        for (ctxs) |ctx| {
            if (ctx.err) |e| return e;
        }
        return total_size;
    }

    fn chunkWorkerMain(ctx: *ChunkWorkerCtx) void {
        _ = ctx.task.active_chunks.fetchAdd(1, .monotonic);
        defer _ = ctx.task.active_chunks.fetchSub(1, .monotonic);

        var attempt: u32 = 0;
        while (attempt < 3) : (attempt += 1) {
            if (ctx.task.cancel_flag.load(.acquire)) {
                ctx.err = error.Cancelled;
                return;
            }
            if (downloadRangeOnce(ctx)) {
                ctx.err = null;
                return;
            } else |err| {
                if (err == error.Cancelled or ctx.task.cancel_flag.load(.acquire)) {
                    ctx.err = error.Cancelled;
                    return;
                }
                ctx.err = err;
                if (attempt + 1 < 3) {
                    ctx.io.sleep(.fromMilliseconds(400 * @as(i64, attempt + 1)), .real) catch {};
                }
            }
        }
    }

    fn downloadRangeOnce(ctx: *ChunkWorkerCtx) !void {
        const uri = try std.Uri.parse(ctx.url);
        var range_buf: [64]u8 = undefined;
        const range_val = std.fmt.bufPrint(&range_buf, "bytes={d}-{d}", .{ ctx.range.start, ctx.range.end }) catch unreachable;
        const extra_headers: []const http.Header = &.{
            .{ .name = "Range", .value = range_val },
        };

        var req = try ctx.client.request(.GET, uri, .{
            .redirect_behavior = @enumFromInt(3),
            .headers = .{
                .authorization = .omit,
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = extra_headers,
        });
        defer req.deinit();

        try req.sendBodiless();
        var redirect_buf: [4096]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);

        if (response.head.status != .partial_content and !(response.head.status == .ok and ctx.range.start == 0)) {
            return error.UnexpectedHttpStatus;
        }

        var transfer_buf: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buf);

        var buf: [32 * 1024]u8 = undefined;
        var written: u64 = 0;
        const expected = ctx.range.len();

        errdefer {
            if (written > 0) {
                _ = ctx.task.downloaded_bytes.fetchSub(written, .monotonic);
            }
        }

        while (written < expected) {
            if (ctx.task.cancel_flag.load(.acquire)) {
                if (req.connection) |conn| conn.closing = true;
                return error.Cancelled;
            }
            const want: usize = @intCast(@min(@as(u64, buf.len), expected - written));
            const n = reader.readSliceShort(buf[0..want]) catch {
                if (req.connection) |conn| conn.closing = true;
                return response.bodyErr() orelse error.ReadFailed;
            };
            if (n == 0) break;
            try ctx.file.writePositionalAll(ctx.io, buf[0..n], ctx.range.start + written);
            written += n;
            _ = ctx.task.downloaded_bytes.fetchAdd(n, .monotonic);
        }

        if (written != expected) {
            if (req.connection) |conn| conn.closing = true;
            return error.IncompleteChunk;
        }
        if (response.head.status == .ok) {
            if (req.connection) |conn| conn.closing = true;
        }
    }

    fn downloadSingleStream(
        self: *DownloadManager,
        client: *http.Client,
        url: []const u8,
        file: Io.File,
        task: *DownloadTask,
    ) !u64 {
        task.total_chunks.store(1, .release);
        task.active_chunks.store(1, .release);
        defer task.active_chunks.store(0, .release);

        var attempt: u32 = 0;
        var last_err: anyerror = error.DownloadFailed;
        while (attempt < 3) : (attempt += 1) {
            if (task.cancel_flag.load(.acquire)) return error.Cancelled;
            task.downloaded_bytes.store(0, .release);
            if (self.downloadStreamOnce(client, url, file, task)) |bytes_written| {
                return bytes_written;
            } else |err| {
                if (err == error.Cancelled or task.cancel_flag.load(.acquire)) return error.Cancelled;
                last_err = err;
                if (attempt + 1 < 3) {
                    self.io.sleep(.fromMilliseconds(400 * @as(i64, attempt + 1)), .real) catch {};
                }
            }
        }
        return last_err;
    }

    fn downloadStreamOnce(
        self: *DownloadManager,
        client: *http.Client,
        url: []const u8,
        file: Io.File,
        task: *DownloadTask,
    ) !u64 {
        const uri = try std.Uri.parse(url);
        var req = try client.request(.GET, uri, .{
            .redirect_behavior = @enumFromInt(5),
            .headers = .{
                .authorization = .omit,
                .accept_encoding = .{ .override = "identity" },
            },
        });
        defer req.deinit();

        try req.sendBodiless();
        var redirect_buf: [4096]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);
        if (response.head.status != .ok and response.head.status != .partial_content) {
            return error.UnexpectedHttpStatus;
        }
        if (response.head.content_length) |cl| {
            task.total_bytes.store(cl, .release);
        }

        var transfer_buf: [16 * 1024]u8 = undefined;
        const reader = response.reader(&transfer_buf);

        var buf: [32 * 1024]u8 = undefined;
        var offset: u64 = 0;
        while (true) {
            if (task.cancel_flag.load(.acquire)) {
                if (req.connection) |conn| conn.closing = true;
                return error.Cancelled;
            }
            const n = reader.readSliceShort(&buf) catch {
                if (req.connection) |conn| conn.closing = true;
                return response.bodyErr() orelse error.ReadFailed;
            };
            if (n == 0) break;
            try file.writePositionalAll(self.io, buf[0..n], offset);
            offset += n;
            task.downloaded_bytes.store(offset, .monotonic);
        }
        if (offset == 0) return error.EmptyFile;
        try file.setLength(self.io, offset);
        return offset;
    }
};

test "splitByteRanges partitions full file cleanly without gaps or overlaps" {
    const gpa = std.testing.allocator;

    const r1 = try splitByteRanges(gpa, 1_000_003, 4);
    defer gpa.free(r1);
    try std.testing.expectEqual(@as(usize, 4), r1.len);
    var total: u64 = 0;
    for (r1, 0..) |r, i| {
        if (i == 0) try std.testing.expectEqual(@as(u64, 0), r.start);
        if (i > 0) try std.testing.expectEqual(r1[i - 1].end + 1, r.start);
        total += r.len();
    }
    try std.testing.expectEqual(@as(u64, 1_000_003), total);
    try std.testing.expectEqual(@as(u64, 1_000_002), r1[3].end);

    const r2 = try splitByteRanges(gpa, 100_000, 8);
    defer gpa.free(r2);
    try std.testing.expectEqual(@as(usize, 1), r2.len);
    try std.testing.expectEqual(@as(u64, 0), r2[0].start);
    try std.testing.expectEqual(@as(u64, 99_999), r2[0].end);
}
