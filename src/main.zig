const std = @import("std");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;

const store_mod = @import("store.zig");
const zip_mod = @import("zip.zig");
const phira_mod = @import("phira.zig");
const downloader_mod = @import("downloader.zig");

const VERSION = "0.1.0";
const INDEX_HTML = @embedFile("web/index.html");

const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    data_dir: []const u8 = "data",
    workers: u32 = 4,
    chunks: u32 = 4,
};

const App = struct {
    gpa: Allocator,
    io: Io,
    store: store_mod.Store,
    phira: phira_mod.PhiraClient,
    downloader: downloader_mod.DownloadManager,

    fn deinit(self: *App) void {
        self.downloader.deinit();
        self.phira.deinit();
        self.store.deinit();
    }
};

const ConnCtx = struct {
    app: *App,
    stream: Io.net.Stream,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);
    const cfg = parseArgs(args) catch |err| switch (err) {
        error.ShowHelp => {
            try printUsage(io);
            return;
        },
        error.ShowVersion => {
            try printStdout(io, "phira-downloader " ++ VERSION ++ "\n");
            return;
        },
        else => return err,
    };

    var app = try gpa.create(App);
    defer {
        app.deinit();
        gpa.destroy(app);
    }

    app.gpa = gpa;
    app.io = io;
    app.store = try store_mod.Store.init(gpa, io, cfg.data_dir);
    errdefer app.store.deinit();

    app.phira = phira_mod.PhiraClient.init(gpa, io, &app.store, init.environ_map);
    errdefer app.phira.deinit();

    app.downloader = downloader_mod.DownloadManager.init(
        gpa,
        io,
        &app.phira,
        &app.store,
        cfg.workers,
        cfg.chunks,
    );
    try app.downloader.start();

    const address = try Io.net.IpAddress.parse(cfg.host, cfg.port);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    var banner_buf: [512]u8 = undefined;
    const banner = std.fmt.bufPrint(
        &banner_buf,
        "phira-downloader v{s}\n" ++
            "  Web UI : http://{s}:{d}\n" ++
            "  DataDir: {s}\n" ++
            "  Threads: workers={d}, chunks={d}\n",
        .{ VERSION, cfg.host, cfg.port, cfg.data_dir, cfg.workers, cfg.chunks },
    ) catch "phira-downloader started\n";
    try printStdout(io, banner);

    while (true) {
        const stream = server.accept(io) catch |err| {
            std.log.warn("accept error: {t}", .{err});
            continue;
        };
        const ctx = gpa.create(ConnCtx) catch {
            stream.close(io);
            continue;
        };
        ctx.* = .{ .app = app, .stream = stream };

        const th = std.Thread.spawn(.{}, handleConnectionThread, .{ctx}) catch {
            gpa.destroy(ctx);
            stream.close(io);
            continue;
        };
        th.detach();
    }
}

fn parseArgs(args: []const []const u8) !Config {
    var cfg: Config = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            return error.ShowHelp;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
            return error.ShowVersion;
        } else if (std.mem.eql(u8, arg, "--host") and i + 1 < args.len) {
            i += 1;
            cfg.host = args[i];
        } else if ((std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--port")) and i + 1 < args.len) {
            i += 1;
            cfg.port = try std.fmt.parseInt(u16, args[i], 10);
        } else if ((std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--dir")) and i + 1 < args.len) {
            i += 1;
            cfg.data_dir = args[i];
        } else if ((std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--workers")) and i + 1 < args.len) {
            i += 1;
            cfg.workers = std.math.clamp(try std.fmt.parseInt(u32, args[i], 10), 1, downloader_mod.MAX_POOL_WORKERS);
        } else if ((std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--chunks")) and i + 1 < args.len) {
            i += 1;
            cfg.chunks = std.math.clamp(try std.fmt.parseInt(u32, args[i], 10), 1, downloader_mod.MAX_CHUNKS);
        } else {
            return error.InvalidArgument;
        }
    }
    return cfg;
}

fn printStdout(io: Io, text: []const u8) !void {
    var buf: [512]u8 = undefined;
    var w: Io.File.Writer = .init(.stdout(), io, &buf);
    try w.interface.writeAll(text);
    try w.interface.flush();
}

fn printUsage(io: Io) !void {
    const usage =
        \\phira-downloader - Multi-threaded Phira chart downloader (Zig backend + Web UI)
        \\
        \\Usage:
        \\  phira-downloader [options]
        \\
        \\Options:
        \\  --host <ip>          Bind host address (default: 127.0.0.1)
        \\  -p, --port <port>    Listen port (default: 8080)
        \\  -d, --dir <path>     Data/downloads directory (default: data)
        \\  -w, --workers <n>    Concurrent chart download workers, 1-16 (default: 4)
        \\  -c, --chunks <n>     Range chunk threads per chart file, 1-16 (default: 4)
        \\  -v, --version        Print version and exit
        \\  -h, --help           Show this help message
        \\
    ;
    try printStdout(io, usage);
}

fn handleConnectionThread(ctx: *ConnCtx) void {
    const app = ctx.app;
    const stream = ctx.stream;
    app.gpa.destroy(ctx);
    defer stream.close(app.io);

    var recv_buf: [16 * 1024]u8 = undefined;
    var send_buf: [16 * 1024]u8 = undefined;
    var reader = stream.reader(app.io, &recv_buf);
    var writer = stream.writer(app.io, &send_buf);
    var server = http.Server.init(&reader.interface, &writer.interface);

    while (true) {
        var req = server.receiveHead() catch return;
        var req_arena = std.heap.ArenaAllocator.init(app.gpa);
        defer req_arena.deinit();

        handleRequest(app, req_arena.allocator(), &req) catch |err| {
            std.log.warn("request error on {s}: {t}", .{ req.head.target, err });
            sendJsonError(&req, .internal_server_error, "internal server error") catch return;
        };
        if (!req.head.keep_alive) return;
    }
}

fn handleRequest(app: *App, arena: Allocator, req: *http.Server.Request) !void {
    const method = req.head.method;
    const target = req.head.target;

    const q_pos = std.mem.findScalar(u8, target, '?');
    const path = if (q_pos) |p| target[0..p] else target;
    const query = if (q_pos) |p| target[p + 1 ..] else "";

    // Static Web UI
    if (method == .GET and (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html"))) {
        try req.respond(INDEX_HTML, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/html; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-cache" },
            },
        });
        return;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/health")) {
        try sendJson(req, .ok, "{\"ok\":true,\"version\":\"" ++ VERSION ++ "\"}");
        return;
    }

    // Auth endpoints
    if (method == .GET and std.mem.eql(u8, path, "/api/auth/me")) {
        return handleAuthMe(app, arena, req);
    }
    if (method == .POST and std.mem.eql(u8, path, "/api/auth/login")) {
        return handleAuthLogin(app, arena, req);
    }
    if (method == .POST and std.mem.eql(u8, path, "/api/auth/refresh")) {
        return handleAuthRefresh(app, req);
    }
    if (method == .POST and std.mem.eql(u8, path, "/api/auth/logout")) {
        app.phira.logout();
        try sendJson(req, .ok, "{\"loggedIn\":false}");
        return;
    }

    // Charts & Detail & Media Proxy
    if (method == .GET and std.mem.eql(u8, path, "/api/charts")) {
        return handleListCharts(app, arena, req, query);
    }
    if (method == .GET and std.mem.startsWith(u8, path, "/api/charts/")) {
        return handleChartDetailRoutes(app, arena, req, path["/api/charts/".len..], query);
    }
    if (method == .GET and std.mem.eql(u8, path, "/api/proxy/media")) {
        return handleMediaProxy(app, arena, req, query);
    }

    // Runtime downloader config
    if (method == .POST and std.mem.eql(u8, path, "/api/config")) {
        return handleConfig(app, arena, req);
    }

    // Downloads queue & files
    if (method == .GET and std.mem.eql(u8, path, "/api/downloads")) {
        return handleListDownloads(app, arena, req);
    }
    if (method == .POST and std.mem.eql(u8, path, "/api/downloads")) {
        return handleEnqueueDownloads(app, arena, req);
    }
    if (method == .POST and std.mem.eql(u8, path, "/api/downloads/clear")) {
        const cleared = app.downloader.clearFinished();
        const body = try std.fmt.allocPrint(arena, "{{\"cleared\":{d}}}", .{cleared});
        try sendJson(req, .ok, body);
        return;
    }
    if (std.mem.startsWith(u8, path, "/api/downloads/")) {
        return handleDownloadItemRoutes(app, arena, req, method, path["/api/downloads/".len..]);
    }

    // Packaging endpoints
    if (method == .POST and std.mem.eql(u8, path, "/api/pack")) {
        return handlePackCharts(app, arena, req);
    }
    if (method == .GET and std.mem.eql(u8, path, "/api/packages")) {
        return handleListPackages(app, arena, req);
    }
    if (std.mem.startsWith(u8, path, "/api/packages/")) {
        return handlePackageItemRoutes(app, arena, req, method, path["/api/packages/".len..]);
    }

    try sendJsonError(req, .not_found, "not found");
}

fn readRequestBody(arena: Allocator, req: *http.Server.Request) ![]u8 {
    var body_buf: [8192]u8 = undefined;
    const reader = req.readerExpectContinue(&body_buf) catch return error.BodyReadFailed;
    return reader.allocRemaining(arena, .limited(2 * 1024 * 1024)) catch return error.BodyReadFailed;
}

fn sendJson(req: *http.Server.Request, status: http.Status, body: []const u8) !void {
    try req.respond(body, .{
        .status = status,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

fn sendJsonError(req: *http.Server.Request, status: http.Status, message: []const u8) !void {
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    w.writeAll("{\"error\":") catch {};
    std.json.Stringify.value(message, .{}, &w) catch {};
    w.writeAll("}") catch {};
    try sendJson(req, status, w.buffered());
}

fn handleAuthMe(app: *App, arena: Allocator, req: *http.Server.Request) !void {
    if (!app.phira.isLoggedIn()) {
        try sendJson(req, .ok, "{\"loggedIn\":false,\"user\":null,\"hasRefreshToken\":false}");
        return;
    }
    var resp = app.phira.fetchMe(arena) catch {
        try sendJson(req, .ok, "{\"loggedIn\":true,\"user\":null,\"hasRefreshToken\":false,\"warning\":\"failed to fetch profile\"}");
        return;
    };
    defer resp.deinit(arena);

    if (resp.status == .unauthorized) {
        app.phira.logout();
        try sendJson(req, .ok, "{\"loggedIn\":false,\"user\":null,\"hasRefreshToken\":false}");
        return;
    }
    if (resp.status != .ok) {
        try sendJson(req, resp.status, resp.body);
        return;
    }

    const out = try std.fmt.allocPrint(
        arena,
        "{{\"loggedIn\":true,\"hasRefreshToken\":{s},\"user\":{s}}}",
        .{ if (app.phira.hasRefreshToken()) "true" else "false", resp.body },
    );
    try sendJson(req, .ok, out);
}

fn handleAuthLogin(app: *App, arena: Allocator, req: *http.Server.Request) !void {
    const body = readRequestBody(arena, req) catch {
        return sendJsonError(req, .bad_request, "invalid request body");
    };
    const LoginReq = struct {
        email: []const u8 = "",
        password: []const u8 = "",
        token: []const u8 = "",
        refreshToken: []const u8 = "",
        remember: bool = true,
    };
    const parsed = std.json.parseFromSlice(LoginReq, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        return sendJsonError(req, .bad_request, "invalid JSON payload");
    };

    const p = parsed.value;
    var resp = if (p.token.len > 0)
        app.phira.loginWithToken(arena, std.mem.trim(u8, p.token, " \t\r\n"), std.mem.trim(u8, p.refreshToken, " \t\r\n"), p.remember) catch {
            return sendJsonError(req, .bad_gateway, "failed to reach Phira server");
        }
    else if (p.email.len > 0 and p.password.len > 0)
        app.phira.loginPassword(arena, std.mem.trim(u8, p.email, " \t\r\n"), p.password, p.remember) catch {
            return sendJsonError(req, .bad_gateway, "failed to reach Phira server");
        }
    else
        return sendJsonError(req, .bad_request, "please provide email + password or token");
    defer resp.deinit(arena);

    if (resp.status != .ok) {
        if (resp.body.len > 0 and resp.body[0] == '{') {
            try sendJson(req, resp.status, resp.body);
        } else {
            try sendJsonError(req, resp.status, "login failed");
        }
        return;
    }

    const out = try std.fmt.allocPrint(
        arena,
        "{{\"loggedIn\":true,\"hasRefreshToken\":{s},\"user\":{s}}}",
        .{ if (app.phira.hasRefreshToken()) "true" else "false", resp.body },
    );
    try sendJson(req, .ok, out);
}

fn handleAuthRefresh(app: *App, req: *http.Server.Request) !void {
    const ok = app.phira.refreshSession() catch false;
    if (!ok) {
        return sendJsonError(req, .unauthorized, "refresh token missing or rejected");
    }
    try sendJson(req, .ok, "{\"refreshed\":true}");
}

fn handleListCharts(app: *App, arena: Allocator, req: *http.Server.Request, query: []const u8) !void {
    var q: phira_mod.ChartQuery = .{};
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        const k = pair[0..eq];
        const v = try store_mod.urlDecode(arena, pair[eq + 1 ..]);
        if (std.mem.eql(u8, k, "tab")) {
            q.tab = phira_mod.ChartTab.fromStr(v);
        } else if (std.mem.eql(u8, k, "division")) {
            q.division = v;
        } else if (std.mem.eql(u8, k, "order")) {
            q.order = v;
        } else if (std.mem.eql(u8, k, "search")) {
            q.search = v;
        } else if (std.mem.eql(u8, k, "tags")) {
            q.tags = v;
        } else if (std.mem.eql(u8, k, "uploader")) {
            q.uploader = v;
        } else if (std.mem.eql(u8, k, "reviewed")) {
            q.reviewed = v;
        } else if (std.mem.eql(u8, k, "stableRequest")) {
            q.stable_request = v;
        } else if (std.mem.eql(u8, k, "page")) {
            q.page = std.fmt.parseInt(u32, v, 10) catch 1;
        } else if (std.mem.eql(u8, k, "pageNum")) {
            q.page_num = std.fmt.parseInt(u32, v, 10) catch 24;
        } else if (std.mem.eql(u8, k, "ratingMin")) {
            if (std.fmt.parseFloat(f32, v)) |rv| q.rating_min = rv / 5.0 else |_| {}
        } else if (std.mem.eql(u8, k, "ratingMax")) {
            if (std.fmt.parseFloat(f32, v)) |rv| q.rating_max = rv / 5.0 else |_| {}
        }
    }

    var resp = app.phira.fetchCharts(arena, q) catch {
        return sendJsonError(req, .bad_gateway, "failed to query Phira charts");
    };
    defer resp.deinit(arena);
    try sendJson(req, resp.status, resp.body);
}

fn handleChartDetailRoutes(app: *App, arena: Allocator, req: *http.Server.Request, rest: []const u8, query: []const u8) !void {
    const std_mode = std.mem.findPosLinear(u8, query, 0, "std=true") != null;

    if (std.mem.endsWith(u8, rest, "/records")) {
        const id_str = rest[0 .. rest.len - "/records".len];
        const id = std.fmt.parseInt(i32, id_str, 10) catch {
            return sendJsonError(req, .bad_request, "invalid chart id");
        };
        var rec_resp = app.phira.fetchLeaderboard(arena, id, std_mode) catch {
            return sendJsonError(req, .bad_gateway, "failed to load leaderboard");
        };
        defer rec_resp.deinit(arena);
        try sendJson(req, rec_resp.status, rec_resp.body);
        return;
    }

    const id = std.fmt.parseInt(i32, rest, 10) catch {
        return sendJsonError(req, .bad_request, "invalid chart id");
    };

    var chart_resp = app.phira.fetchChartById(arena, id) catch {
        return sendJsonError(req, .bad_gateway, "failed to fetch chart");
    };
    defer chart_resp.deinit(arena);
    if (chart_resp.status != .ok) {
        try sendJson(req, chart_resp.status, chart_resp.body);
        return;
    }

    var uploader_json: []const u8 = "null";
    const UploaderRef = struct { uploader: i32 = 0 };
    if (std.json.parseFromSlice(UploaderRef, arena, chart_resp.body, .{ .ignore_unknown_fields = true })) |p| {
        if (p.value.uploader > 0) {
            if (app.phira.fetchUserById(arena, p.value.uploader)) |u_resp| {
                if (u_resp.status == .ok and u_resp.body.len > 0 and u_resp.body[0] == '{') {
                    uploader_json = u_resp.body;
                }
            } else |_| {}
        }
    } else |_| {}

    var records_json: []const u8 = "[]";
    if (app.phira.fetchLeaderboard(arena, id, std_mode)) |r_resp| {
        if (r_resp.status == .ok and r_resp.body.len > 0 and r_resp.body[0] == '[') {
            records_json = r_resp.body;
        }
    } else |_| {}

    var downloaded_json: []const u8 = "null";
    if (try app.store.getDownloaded(arena, id)) |dl| {
        downloaded_json = try std.json.Stringify.valueAlloc(arena, dl, .{});
    }

    const out = try std.fmt.allocPrint(
        arena,
        "{{\"chart\":{s},\"uploader\":{s},\"records\":{s},\"downloaded\":{s}}}",
        .{ chart_resp.body, uploader_json, records_json, downloaded_json },
    );
    try sendJson(req, .ok, out);
}

fn handleMediaProxy(app: *App, arena: Allocator, req: *http.Server.Request, query: []const u8) !void {
    var target_url: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], "url")) {
            target_url = try store_mod.urlDecode(arena, pair[eq + 1 ..]);
            break;
        }
    }
    const url = target_url orelse return sendJsonError(req, .bad_request, "missing url");
    var resp = app.phira.proxyMedia(arena, url) catch {
        return sendJsonError(req, .bad_gateway, "media proxy error");
    };
    defer resp.deinit(arena);

    const ct = resp.content_type orelse "application/octet-stream";
    try req.respond(resp.body, .{
        .status = resp.status,
        .extra_headers = &.{
            .{ .name = "content-type", .value = ct },
            .{ .name = "cache-control", .value = "public, max-age=3600" },
        },
    });
}

fn handleConfig(app: *App, arena: Allocator, req: *http.Server.Request) !void {
    const body = readRequestBody(arena, req) catch {
        return sendJsonError(req, .bad_request, "invalid body");
    };
    const CfgReq = struct {
        workers: ?u32 = null,
        chunks: ?u32 = null,
    };
    const parsed = std.json.parseFromSlice(CfgReq, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        return sendJsonError(req, .bad_request, "invalid JSON");
    };
    try app.downloader.setConfig(parsed.value.workers, parsed.value.chunks);

    const out = try std.fmt.allocPrint(
        arena,
        "{{\"workers\":{d},\"chunks\":{d}}}",
        .{ app.downloader.getWorkers(), app.downloader.getChunks() },
    );
    try sendJson(req, .ok, out);
}

fn handleListDownloads(app: *App, arena: Allocator, req: *http.Server.Request) !void {
    const tasks = try app.downloader.snapshot(arena);
    const files = try app.store.listDownloads(arena);

    const Resp = struct {
        config: struct {
            workers: u32,
            chunks: u32,
            data_dir: []const u8,
        },
        tasks: []const downloader_mod.TaskSnapshot,
        files: []const store_mod.DownloadedChart,
    };

    const payload = try std.json.Stringify.valueAlloc(arena, Resp{
        .config = .{
            .workers = app.downloader.getWorkers(),
            .chunks = app.downloader.getChunks(),
            .data_dir = app.store.data_dir,
        },
        .tasks = tasks,
        .files = files,
    }, .{});
    try sendJson(req, .ok, payload);
}

fn handleEnqueueDownloads(app: *App, arena: Allocator, req: *http.Server.Request) !void {
    const body = readRequestBody(arena, req) catch {
        return sendJsonError(req, .bad_request, "invalid body");
    };
    const EnqueueReq = struct {
        ids: []const i32 = &.{},
        charts: []const downloader_mod.EnqueueInput = &.{},
    };
    const parsed = std.json.parseFromSlice(EnqueueReq, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        return sendJsonError(req, .bad_request, "invalid JSON");
    };

    var queued: usize = 0;
    for (parsed.value.charts) |ch| {
        if (try app.downloader.enqueue(ch)) queued += 1;
    }
    for (parsed.value.ids) |id| {
        if (try app.downloader.enqueue(.{ .id = id })) queued += 1;
    }

    const out = try std.fmt.allocPrint(arena, "{{\"queued\":{d}}}", .{queued});
    try sendJson(req, .ok, out);
}

fn handleDownloadItemRoutes(app: *App, arena: Allocator, req: *http.Server.Request, method: http.Method, rest: []const u8) !void {
    if (method == .POST and std.mem.endsWith(u8, rest, "/cancel")) {
        const id = std.fmt.parseInt(i32, rest[0 .. rest.len - "/cancel".len], 10) catch {
            return sendJsonError(req, .bad_request, "invalid id");
        };
        const ok = app.downloader.cancel(id);
        const out = try std.fmt.allocPrint(arena, "{{\"cancelled\":{s}}}", .{if (ok) "true" else "false"});
        try sendJson(req, .ok, out);
        return;
    }
    if (method == .POST and std.mem.endsWith(u8, rest, "/retry")) {
        const id = std.fmt.parseInt(i32, rest[0 .. rest.len - "/retry".len], 10) catch {
            return sendJsonError(req, .bad_request, "invalid id");
        };
        const ok = app.downloader.retry(id);
        const out = try std.fmt.allocPrint(arena, "{{\"retried\":{s}}}", .{if (ok) "true" else "false"});
        try sendJson(req, .ok, out);
        return;
    }
    if (method == .GET and std.mem.endsWith(u8, rest, "/file")) {
        const id = std.fmt.parseInt(i32, rest[0 .. rest.len - "/file".len], 10) catch {
            return sendJsonError(req, .bad_request, "invalid id");
        };
        const dl = (try app.store.getDownloaded(arena, id)) orelse {
            return sendJsonError(req, .not_found, "downloaded chart not found");
        };
        const full_path = try app.store.chartPath(arena, dl.file_name);
        return streamFileDownload(app.io, arena, req, full_path, dl.file_name, "application/octet-stream");
    }
    if (method == .DELETE) {
        const id = std.fmt.parseInt(i32, rest, 10) catch {
            return sendJsonError(req, .bad_request, "invalid id");
        };
        app.downloader.removeTask(id);
        const removed = try app.store.removeDownload(id);
        const out = try std.fmt.allocPrint(arena, "{{\"deleted\":{s}}}", .{if (removed) "true" else "false"});
        try sendJson(req, .ok, out);
        return;
    }
    try sendJsonError(req, .not_found, "not found");
}

fn handlePackCharts(app: *App, arena: Allocator, req: *http.Server.Request) !void {
    const body = readRequestBody(arena, req) catch {
        return sendJsonError(req, .bad_request, "invalid body");
    };
    const PackReq = struct {
        ids: []const i32 = &.{},
        name: []const u8 = "",
        mode: []const u8 = "pez",
    };
    const parsed = std.json.parseFromSlice(PackReq, arena, body, .{
        .ignore_unknown_fields = true,
    }) catch {
        return sendJsonError(req, .bad_request, "invalid JSON");
    };

    const all_files = try app.store.listDownloads(arena);
    var selected: std.ArrayList(store_mod.DownloadedChart) = .empty;

    if (parsed.value.ids.len == 0) {
        try selected.appendSlice(arena, all_files);
    } else {
        for (parsed.value.ids) |want_id| {
            for (all_files) |f| {
                if (f.id == want_id) {
                    try selected.append(arena, f);
                    break;
                }
            }
        }
    }

    if (selected.items.len == 0) {
        return sendJsonError(req, .bad_request, "no downloaded charts selected to package");
    }

    const now_s = Io.Clock.real.now(app.io).toSeconds();
    const is_phira_mode = std.mem.eql(u8, parsed.value.mode, "phira");

    var ts_buf: [15]u8 = undefined;
    const ts = store_mod.formatCompactTimestamp(&ts_buf, now_s);
    const trimmed_name = std.mem.trim(u8, parsed.value.name, " \t\r\n");

    const raw_zip_name = if (trimmed_name.len > 0) blk: {
        const clean = try store_mod.sanitizeFileName(arena, trimmed_name);
        if (std.mem.endsWith(u8, clean, ".zip")) {
            break :blk clean;
        }
        break :blk try std.fmt.allocPrint(arena, "{s}.zip", .{clean});
    } else try std.fmt.allocPrint(arena, "{s}-{s}.zip", .{
        if (is_phira_mode) "phira-export" else "phira-pack",
        ts,
    });

    const final_path = try app.store.packagePath(arena, raw_zip_name);
    const tmp_path = try std.fmt.allocPrint(arena, "{s}.tmp", .{final_path});
    const cwd = Io.Dir.cwd();

    var out_file = try cwd.createFile(app.io, tmp_path, .{ .read = true, .truncate = true });
    var renamed = false;
    defer {
        if (!renamed) {
            out_file.close(app.io);
            cwd.deleteFile(app.io, tmp_path) catch {};
        }
    }

    var zw = zip_mod.ZipWriter.init(arena, app.io, out_file);
    defer zw.deinit();

    var packed_count: usize = 0;
    for (selected.items) |ch| {
        const src_path = try app.store.chartPath(arena, ch.file_name);
        const entry_name = if (is_phira_mode)
            try std.fmt.allocPrint(arena, "{d}.zip", .{ch.id})
        else
            ch.file_name;
        _ = zw.addFile(entry_name, src_path, now_s) catch continue;
        packed_count += 1;
    }

    if (packed_count == 0) {
        return sendJsonError(req, .bad_request, "selected chart files missing on disk");
    }

    var iso_buf: [20]u8 = undefined;
    const iso_now = store_mod.formatIso8601(&iso_buf, now_s);

    if (is_phira_mode) {
        const ExportInfo = struct {
            exported_at: []const u8,
            version: []const u8,
        };
        const meta = try std.json.Stringify.valueAlloc(arena, ExportInfo{
            .exported_at = iso_now,
            .version = phira_mod.CLIENT_VERSION,
        }, .{});
        try zw.addBytes("export.json", meta, now_s);
    } else {
        const Manifest = struct {
            exportedAt: []const u8,
            count: usize,
            charts: []const store_mod.DownloadedChart,
        };
        const meta = try std.json.Stringify.valueAlloc(arena, Manifest{
            .exportedAt = iso_now,
            .count = packed_count,
            .charts = selected.items,
        }, .{ .whitespace = .indent_2 });
        try zw.addBytes("manifest.json", meta, now_s);
    }

    const total_size = try zw.finish();
    out_file.close(app.io);
    try Io.Dir.rename(cwd, tmp_path, cwd, final_path, app.io);
    renamed = true;

    const enc_name = try store_mod.urlEncode(arena, raw_zip_name);
    const url = try std.fmt.allocPrint(arena, "/api/packages/{s}", .{enc_name});

    const PackResp = struct {
        fileName: []const u8,
        size: u64,
        chartCount: usize,
        mode: []const u8,
        url: []const u8,
    };
    const payload = try std.json.Stringify.valueAlloc(arena, PackResp{
        .fileName = raw_zip_name,
        .size = total_size,
        .chartCount = packed_count,
        .mode = if (is_phira_mode) "phira" else "pez",
        .url = url,
    }, .{});
    try sendJson(req, .ok, payload);
}

fn handleListPackages(app: *App, arena: Allocator, req: *http.Server.Request) !void {
    const pkgs = try app.store.listPackages(arena);
    const payload = try std.json.Stringify.valueAlloc(arena, pkgs, .{});
    try sendJson(req, .ok, payload);
}

fn handlePackageItemRoutes(app: *App, arena: Allocator, req: *http.Server.Request, method: http.Method, raw_seg: []const u8) !void {
    const name = try store_mod.urlDecode(arena, raw_seg);
    if (!store_mod.isSafeSegment(name) or !std.mem.endsWith(u8, name, ".zip")) {
        return sendJsonError(req, .bad_request, "invalid package filename");
    }
    const full_path = try app.store.packagePath(arena, name);

    if (method == .GET) {
        return streamFileDownload(app.io, arena, req, full_path, name, "application/zip");
    }
    if (method == .DELETE) {
        Io.Dir.cwd().deleteFile(app.io, full_path) catch |err| switch (err) {
            error.FileNotFound => return sendJsonError(req, .not_found, "package not found"),
            else => return err,
        };
        try sendJson(req, .ok, "{\"deleted\":true}");
        return;
    }
    try sendJsonError(req, .method_not_allowed, "method not allowed");
}

fn streamFileDownload(
    io: Io,
    arena: Allocator,
    req: *http.Server.Request,
    full_path: []const u8,
    download_name: []const u8,
    content_type: []const u8,
) !void {
    var file = Io.Dir.cwd().openFile(io, full_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return sendJsonError(req, .not_found, "file not found"),
        else => return err,
    };
    defer file.close(io);

    const st = try file.stat(io);
    const enc = try store_mod.urlEncode(arena, download_name);
    const disposition = try std.fmt.allocPrint(
        arena,
        "attachment; filename=\"download\"; filename*=UTF-8''{s}",
        .{enc},
    );

    var send_buf: [16 * 1024]u8 = undefined;
    var body_writer = try req.respondStreaming(&send_buf, .{
        .content_length = st.size,
        .respond_options = .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = content_type },
                .{ .name = "content-disposition", .value = disposition },
            },
        },
    });

    var chunk_buf: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < st.size) {
        const want: usize = @intCast(@min(@as(u64, chunk_buf.len), st.size - offset));
        const n = try file.readPositionalAll(io, chunk_buf[0..want], offset);
        if (n == 0) break;
        try body_writer.writer.writeAll(chunk_buf[0..n]);
        offset += n;
    }
    try body_writer.end();
}

test "parseArgs parses flags properly" {
    const argv = [_][]const u8{
        "phira-downloader",
        "--host",
        "0.0.0.0",
        "-p",
        "9090",
        "--dir",
        "my_data",
        "-w",
        "8",
        "-c",
        "6",
    };
    const cfg = try parseArgs(&argv);
    try std.testing.expectEqualStrings("0.0.0.0", cfg.host);
    try std.testing.expectEqual(@as(u16, 9090), cfg.port);
    try std.testing.expectEqualStrings("my_data", cfg.data_dir);
    try std.testing.expectEqual(@as(u32, 8), cfg.workers);
    try std.testing.expectEqual(@as(u32, 6), cfg.chunks);
}

test {
    _ = store_mod;
    _ = zip_mod;
    _ = phira_mod;
    _ = downloader_mod;
}
