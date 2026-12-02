const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const http = std.http;
const Allocator = std.mem.Allocator;
const store_mod = @import("store.zig");

pub const API_BASE = "https://phira.5wyxi.com";
pub const CLIENT_VERSION = "0.8.3";
pub const CLIENT_FLAVOR = "none";

pub const HttpResponse = struct {
    status: http.Status,
    body: []u8,
    content_type: ?[]u8 = null,

    pub fn deinit(self: *HttpResponse, gpa: Allocator) void {
        gpa.free(self.body);
        if (self.content_type) |ct| gpa.free(ct);
    }
};

pub const ChartTab = enum {
    all,
    ranked,
    special,
    unstable,
    popular,

    pub fn fromStr(s: []const u8) ChartTab {
        if (std.mem.eql(u8, s, "ranked")) return .ranked;
        if (std.mem.eql(u8, s, "special")) return .special;
        if (std.mem.eql(u8, s, "unstable")) return .unstable;
        if (std.mem.eql(u8, s, "popular")) return .popular;
        return .all;
    }

    pub fn typeParam(self: ChartTab) []const u8 {
        return switch (self) {
            .ranked => "0",
            .special => "1",
            .unstable => "2",
            .all, .popular => "-1",
        };
    }
};

pub const ChartQuery = struct {
    tab: ChartTab = .all,
    division: []const u8 = "regular",
    order: []const u8 = "-updated",
    search: []const u8 = "",
    tags: []const u8 = "",
    rating_min: ?f32 = null,
    rating_max: ?f32 = null,
    uploader: []const u8 = "",
    reviewed: []const u8 = "",
    stable_request: []const u8 = "",
    page: u32 = 1,
    page_num: u32 = 24,
};

pub const ChartMeta = struct {
    id: i32,
    name: []const u8,
    level: []const u8 = "",
    difficulty: f64 = 0,
    charter: []const u8 = "",
    composer: []const u8 = "",
    illustrator: []const u8 = "",
    illustration: []const u8 = "",
    file: []const u8,
    uploader: i32 = 0,

    pub fn clone(self: ChartMeta, gpa: Allocator) Allocator.Error!ChartMeta {
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        const level = try gpa.dupe(u8, self.level);
        errdefer gpa.free(level);
        const charter = try gpa.dupe(u8, self.charter);
        errdefer gpa.free(charter);
        const composer = try gpa.dupe(u8, self.composer);
        errdefer gpa.free(composer);
        const illustrator = try gpa.dupe(u8, self.illustrator);
        errdefer gpa.free(illustrator);
        const illustration = try gpa.dupe(u8, self.illustration);
        errdefer gpa.free(illustration);
        const file = try gpa.dupe(u8, self.file);
        errdefer gpa.free(file);

        return .{
            .id = self.id,
            .name = name,
            .level = level,
            .difficulty = self.difficulty,
            .charter = charter,
            .composer = composer,
            .illustrator = illustrator,
            .illustration = illustration,
            .file = file,
            .uploader = self.uploader,
        };
    }

    pub fn deinit(self: *const ChartMeta, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.level);
        gpa.free(self.charter);
        gpa.free(self.composer);
        gpa.free(self.illustrator);
        gpa.free(self.illustration);
        gpa.free(self.file);
    }
};

const LoginResp = struct {
    id: i32,
    token: []const u8,
    refreshToken: []const u8,
};

const MeIdResp = struct {
    id: i32,
};

pub const ResolvedDownload = struct {
    final_url: []u8,
    total_size: ?u64,
    supports_range: bool,

    pub fn deinit(self: *const ResolvedDownload, gpa: Allocator) void {
        gpa.free(self.final_url);
    }
};

pub const PhiraClient = struct {
    gpa: Allocator,
    io: Io,
    store: *store_mod.Store,
    environ_map: ?*const std.process.Environ.Map,
    ca_bundle_path: ?[]u8 = null,
    mutex: Io.Mutex = .init,
    token: ?[]u8 = null,
    refresh_token: ?[]u8 = null,
    user_id: ?i32 = null,

    pub fn init(
        gpa: Allocator,
        io: Io,
        store: *store_mod.Store,
        environ_map: ?*const std.process.Environ.Map,
        ca_bundle_path: ?[]const u8,
    ) PhiraClient {
        var self: PhiraClient = .{
            .gpa = gpa,
            .io = io,
            .store = store,
            .environ_map = environ_map,
            .ca_bundle_path = if (ca_bundle_path) |p| (if (p.len > 0) gpa.dupe(u8, p) catch null else null) else null,
        };
        if (store.loadSession(gpa) catch null) |sess| {
            self.token = @constCast(sess.token);
            self.refresh_token = if (sess.refresh_token.len > 0) @constCast(sess.refresh_token) else blk: {
                gpa.free(sess.refresh_token);
                break :blk null;
            };
            self.user_id = sess.user_id;
        }
        return self;
    }

    pub fn deinit(self: *PhiraClient) void {
        if (self.ca_bundle_path) |p| self.gpa.free(p);
        if (self.token) |t| self.gpa.free(t);
        if (self.refresh_token) |rt| self.gpa.free(rt);
    }

    pub fn makeHttpClient(self: *PhiraClient, arena: Allocator) http.Client {
        var client: http.Client = .{
            .allocator = self.gpa,
            .io = self.io,
        };
        if (self.environ_map) |env| {
            client.initDefaultProxies(arena, env) catch {};
        }
        if (!http.Client.disable_tls) {
            const now = Io.Clock.real.now(self.io);
            if (self.ca_bundle_path) |ca_path| {
                client.ca_bundle.addCertsFromFilePath(self.gpa, self.io, now, Io.Dir.cwd(), ca_path) catch {};
                if (client.ca_bundle.map.count() > 0) {
                    client.now = now;
                }
            }
            if (builtin.abi.isAndroid() and client.now == null) {
                const android_dirs = [_][]const u8{
                    "/apex/com.android.conscrypt/cacerts",
                    "/system/etc/security/cacerts",
                };
                for (android_dirs) |dir_path| {
                    client.ca_bundle.addCertsFromDirPathAbsolute(self.gpa, self.io, now, dir_path) catch {};
                }
                if (client.ca_bundle.map.count() > 0) {
                    client.now = now;
                }
            }
        }
        return client;
    }

    pub fn isLoggedIn(self: *PhiraClient) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.token != null;
    }

    pub fn hasRefreshToken(self: *PhiraClient) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.refresh_token != null;
    }

    pub fn getUserId(self: *PhiraClient) ?i32 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.user_id;
    }

    pub fn copyToken(self: *PhiraClient, gpa: Allocator) !?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.token) |t| {
            return try gpa.dupe(u8, t);
        }
        return null;
    }

    fn setSession(self: *PhiraClient, token: []const u8, refresh_token: ?[]const u8, user_id: ?i32, persist: bool) !void {
        const new_token = try self.gpa.dupe(u8, token);
        errdefer self.gpa.free(new_token);
        const new_refresh = if (refresh_token) |rt|
            (if (rt.len > 0) try self.gpa.dupe(u8, rt) else null)
        else
            null;
        errdefer if (new_refresh) |nr| self.gpa.free(nr);

        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.token) |old| self.gpa.free(old);
            if (self.refresh_token) |old| self.gpa.free(old);
            self.token = new_token;
            self.refresh_token = new_refresh;
            self.user_id = user_id;
        }

        if (persist) {
            self.store.saveSession(.{
                .token = token,
                .refresh_token = refresh_token orelse "",
                .user_id = user_id,
            }) catch {};
        }
    }

    pub fn logout(self: *PhiraClient) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.token) |old| self.gpa.free(old);
            if (self.refresh_token) |old| self.gpa.free(old);
            self.token = null;
            self.refresh_token = null;
            self.user_id = null;
        }
        self.store.clearSession();
    }

    pub fn loginPassword(self: *PhiraClient, gpa: Allocator, email: []const u8, password: []const u8, remember: bool) !HttpResponse {
        const Payload = struct {
            email: []const u8,
            password: []const u8,
            cancelDeleteRequest: bool = false,
            clientVersion: []const u8 = CLIENT_VERSION,
            clientFlavor: []const u8 = CLIENT_FLAVOR,
        };
        const req_body = try std.json.Stringify.valueAlloc(gpa, Payload{
            .email = email,
            .password = password,
        }, .{});
        defer gpa.free(req_body);

        var resp = try self.rawRequest(gpa, .POST, API_BASE ++ "/login", req_body, null);
        if (resp.status != .ok) {
            return resp;
        }
        defer resp.deinit(gpa);

        const parsed = std.json.parseFromSlice(LoginResp, gpa, resp.body, .{
            .ignore_unknown_fields = true,
        }) catch {
            return .{
                .status = .bad_gateway,
                .body = try gpa.dupe(u8, "{\"error\":\"invalid login response from Phira\"}"),
            };
        };
        defer parsed.deinit();

        try self.setSession(parsed.value.token, parsed.value.refreshToken, parsed.value.id, remember);
        return try self.apiGet(gpa, "/me");
    }

    pub fn loginWithToken(self: *PhiraClient, gpa: Allocator, token: []const u8, refresh_token: []const u8, remember: bool) !HttpResponse {
        const resp = try self.rawRequest(gpa, .GET, API_BASE ++ "/me", null, token);
        if (resp.status != .ok) {
            return resp;
        }
        var uid: ?i32 = null;
        if (std.json.parseFromSlice(MeIdResp, gpa, resp.body, .{ .ignore_unknown_fields = true })) |p| {
            uid = p.value.id;
            p.deinit();
        } else |_| {}
        try self.setSession(token, if (refresh_token.len > 0) refresh_token else null, uid, remember);
        return resp;
    }

    pub fn refreshSession(self: *PhiraClient) !bool {
        const rt = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.refresh_token) |r| {
                break :blk try self.gpa.dupe(u8, r);
            }
            return false;
        };
        defer self.gpa.free(rt);

        const Payload = struct {
            refreshToken: []const u8,
            cancelDeleteRequest: bool = false,
            clientVersion: []const u8 = CLIENT_VERSION,
            clientFlavor: []const u8 = CLIENT_FLAVOR,
        };
        const req_body = try std.json.Stringify.valueAlloc(self.gpa, Payload{
            .refreshToken = rt,
        }, .{});
        defer self.gpa.free(req_body);

        var resp = try self.rawRequest(self.gpa, .POST, API_BASE ++ "/login", req_body, null);
        defer resp.deinit(self.gpa);
        if (resp.status != .ok) return false;

        const parsed = std.json.parseFromSlice(LoginResp, self.gpa, resp.body, .{
            .ignore_unknown_fields = true,
        }) catch return false;
        defer parsed.deinit();

        try self.setSession(parsed.value.token, parsed.value.refreshToken, parsed.value.id, true);
        return true;
    }

    pub fn apiGet(self: *PhiraClient, gpa: Allocator, path_and_query: []const u8) !HttpResponse {
        const url = try std.fmt.allocPrint(gpa, "{s}{s}", .{ API_BASE, path_and_query });
        defer gpa.free(url);

        const tok = try self.copyToken(gpa);
        defer if (tok) |t| gpa.free(t);

        var resp = try self.rawRequest(gpa, .GET, url, null, tok);
        if (resp.status == .unauthorized and tok != null and self.hasRefreshToken()) {
            const refreshed = self.refreshSession() catch false;
            if (refreshed) {
                resp.deinit(gpa);
                const new_tok = try self.copyToken(gpa);
                defer if (new_tok) |t| gpa.free(t);
                return try self.rawRequest(gpa, .GET, url, null, new_tok);
            }
        }
        return resp;
    }

    pub fn fetchCharts(self: *PhiraClient, gpa: Allocator, q: ChartQuery) !HttpResponse {
        const trimmed_search = std.mem.trim(u8, q.search, " \t\r\n");
        if (parseDirectChartId(trimmed_search)) |direct_id| {
            var single = try self.fetchChartById(gpa, direct_id);
            if (single.status == .ok) {
                defer single.deinit(gpa);
                const wrapped = try std.fmt.allocPrint(gpa, "{{\"count\":1,\"results\":[{s}]}}", .{single.body});
                return .{ .status = .ok, .body = wrapped };
            }
            if (single.status == .not_found) {
                single.deinit(gpa);
                return .{ .status = .ok, .body = try gpa.dupe(u8, "{\"count\":0,\"results\":[]}") };
            }
            return single;
        }

        const path = try buildChartQueryPath(gpa, q, self.getUserId());
        defer gpa.free(path);
        return try self.apiGet(gpa, path);
    }

    pub fn fetchChartById(self: *PhiraClient, gpa: Allocator, id: i32) !HttpResponse {
        const path = try std.fmt.allocPrint(gpa, "/chart/{d}", .{id});
        defer gpa.free(path);
        return try self.apiGet(gpa, path);
    }

    pub fn fetchChartMeta(self: *PhiraClient, gpa: Allocator, id: i32) !ChartMeta {
        var resp = try self.fetchChartById(gpa, id);
        defer resp.deinit(gpa);
        if (resp.status != .ok) return error.ChartNotFound;
        const parsed = try std.json.parseFromSlice(ChartMeta, gpa, resp.body, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        return try parsed.value.clone(gpa);
    }

    pub fn fetchUserById(self: *PhiraClient, gpa: Allocator, id: i32) !HttpResponse {
        const path = try std.fmt.allocPrint(gpa, "/user/{d}", .{id});
        defer gpa.free(path);
        return try self.apiGet(gpa, path);
    }

    pub fn fetchLeaderboard(self: *PhiraClient, gpa: Allocator, chart_id: i32, std_mode: bool) !HttpResponse {
        const path = try std.fmt.allocPrint(gpa, "/record/list15/{d}?std={s}", .{
            chart_id,
            if (std_mode) "true" else "false",
        });
        defer gpa.free(path);
        return try self.apiGet(gpa, path);
    }

    pub fn fetchMe(self: *PhiraClient, gpa: Allocator) !HttpResponse {
        const resp = try self.apiGet(gpa, "/me");
        if (resp.status == .ok) {
            if (std.json.parseFromSlice(MeIdResp, gpa, resp.body, .{ .ignore_unknown_fields = true })) |p| {
                self.mutex.lockUncancelable(self.io);
                self.user_id = p.value.id;
                self.mutex.unlock(self.io);
                p.deinit();
            } else |_| {}
        }
        return resp;
    }

    pub fn proxyMedia(self: *PhiraClient, gpa: Allocator, url: []const u8) !HttpResponse {
        if (!isAllowedMediaUrl(url)) {
            return .{
                .status = .forbidden,
                .body = try gpa.dupe(u8, "{\"error\":\"disallowed media host\"}"),
            };
        }
        const tok = if (std.mem.startsWith(u8, url, API_BASE ++ "/"))
            try self.copyToken(gpa)
        else
            null;
        defer if (tok) |t| gpa.free(t);

        return try self.rawRequestWithContentType(gpa, url, tok);
    }

    /// Resolve Phira's `/files/<uuid>` 303 redirect to signed CDN URL and probe
    /// total content length + HTTP 206 Range support for multi-threaded chunk downloading.
    pub fn resolveDownloadTarget(self: *PhiraClient, gpa: Allocator, client: *http.Client, file_url: []const u8) !ResolvedDownload {
        var current_url = try gpa.dupe(u8, file_url);
        errdefer gpa.free(current_url);

        const tok = try self.copyToken(gpa);
        defer if (tok) |t| gpa.free(t);

        var auth_header_buf: ?[]u8 = null;
        defer if (auth_header_buf) |b| gpa.free(b);
        if (tok) |t| {
            auth_header_buf = try std.fmt.allocPrint(gpa, "Bearer {s}", .{t});
        }

        // Follow up to 5 redirects manually so we know the exact final CDN URL
        // and never leak Bearer token outside API_BASE.
        var hops: usize = 0;
        while (hops < 5) : (hops += 1) {
            const uri = try std.Uri.parse(current_url);
            const is_api_host = std.mem.startsWith(u8, current_url, API_BASE ++ "/");
            const range_headers: []const http.Header = &.{
                .{ .name = "Range", .value = "bytes=0-0" },
            };

            var req = try client.request(.GET, uri, .{
                .redirect_behavior = .unhandled,
                .headers = .{
                    .authorization = if (is_api_host and auth_header_buf != null)
                        .{ .override = auth_header_buf.? }
                    else
                        .omit,
                    .accept_encoding = .{ .override = "identity" },
                },
                .extra_headers = range_headers,
            });
            defer req.deinit();

            try req.sendBodiless();
            var response = try req.receiveHead(&.{});

            if (response.head.status.class() == .redirect) {
                const loc = response.head.location orelse return error.InvalidRedirect;
                const next_url = try gpa.dupe(u8, loc);
                gpa.free(current_url);
                current_url = next_url;
                continue;
            }

            if (response.head.status == .partial_content) {
                var total: ?u64 = null;
                var hit = response.head.iterateHeaders();
                while (hit.next()) |hdr| {
                    if (std.ascii.eqlIgnoreCase(hdr.name, "content-range")) {
                        total = parseContentRangeTotal(hdr.value);
                        break;
                    }
                }
                return .{
                    .final_url = current_url,
                    .total_size = total,
                    .supports_range = total != null,
                };
            }

            if (response.head.status == .ok) {
                if (req.connection) |conn| conn.closing = true;
                return .{
                    .final_url = current_url,
                    .total_size = response.head.content_length,
                    .supports_range = false,
                };
            }

            if (req.connection) |conn| conn.closing = true;
            return error.HttpRequestFailed;
        }

        return error.TooManyRedirects;
    }

    fn rawRequest(
        self: *PhiraClient,
        gpa: Allocator,
        method: http.Method,
        url: []const u8,
        payload: ?[]const u8,
        bearer_token: ?[]const u8,
    ) !HttpResponse {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var client = self.makeHttpClient(arena);
        defer client.deinit();

        var auth_buf: ?[]u8 = null;
        defer if (auth_buf) |b| gpa.free(b);
        if (bearer_token) |t| {
            auth_buf = try std.fmt.allocPrint(gpa, "Bearer {s}", .{t});
        }

        const extra_headers: []const http.Header = &.{
            .{ .name = "Accept-Language", .value = "zh-CN" },
        };

        var out: Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();

        const res = try client.fetch(.{
            .location = .{ .url = url },
            .method = method,
            .payload = payload,
            .response_writer = &out.writer,
            .headers = .{
                .authorization = if (auth_buf) |a| .{ .override = a } else .omit,
                .content_type = if (payload != null) .{ .override = "application/json" } else .default,
            },
            .extra_headers = extra_headers,
        });

        return .{
            .status = res.status,
            .body = try out.toOwnedSlice(),
        };
    }

    fn rawRequestWithContentType(
        self: *PhiraClient,
        gpa: Allocator,
        url: []const u8,
        bearer_token: ?[]const u8,
    ) !HttpResponse {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var client = self.makeHttpClient(arena);
        defer client.deinit();

        var auth_buf: ?[]u8 = null;
        defer if (auth_buf) |b| gpa.free(b);
        if (bearer_token) |t| {
            auth_buf = try std.fmt.allocPrint(gpa, "Bearer {s}", .{t});
        }

        const uri = try std.Uri.parse(url);
        const priv_headers: []const http.Header = if (auth_buf) |a|
            &.{.{ .name = "Authorization", .value = a }}
        else
            &.{};

        var req = try client.request(.GET, uri, .{
            .redirect_behavior = @enumFromInt(5),
            .headers = .{ .authorization = .omit },
            .privileged_headers = priv_headers,
        });
        defer req.deinit();

        try req.sendBodiless();

        const redirect_buf = try gpa.alloc(u8, 8 * 1024);
        defer gpa.free(redirect_buf);

        var response = try req.receiveHead(redirect_buf);
        const status = response.head.status;
        const ct: ?[]u8 = if (response.head.content_type) |c| try gpa.dupe(u8, c) else null;
        errdefer if (ct) |c| gpa.free(c);

        var out: Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();

        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try gpa.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try gpa.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        defer if (decompress_buf.len > 0) gpa.free(decompress_buf);

        var transfer_buf: [8192]u8 = undefined;
        var decompress: http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        _ = reader.streamRemaining(&out.writer) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => |e| return e,
        };

        return .{
            .status = status,
            .body = try out.toOwnedSlice(),
            .content_type = ct,
        };
    }
};

pub fn parseDirectChartId(search: []const u8) ?i32 {
    if (search.len < 2 or search[0] != '#') return null;
    const digits = std.mem.trim(u8, search[1..], " \t");
    if (digits.len == 0) return null;
    const id = std.fmt.parseInt(i32, digits, 10) catch return null;
    return if (id > 0) id else null;
}

pub fn buildChartQueryPath(gpa: Allocator, q: ChartQuery, me_id: ?i32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    if (q.tab == .popular) {
        try out.appendSlice(gpa, "/chart/popular?");
    } else {
        try out.appendSlice(gpa, "/chart?");
    }

    const page = if (q.page == 0) 1 else q.page;
    const page_num = std.math.clamp(q.page_num, 1, 50);

    var num_buf: [64]u8 = undefined;
    const base_params = std.fmt.bufPrint(&num_buf, "page={d}&pageNum={d}&type={s}", .{
        page,
        page_num,
        q.tab.typeParam(),
    }) catch unreachable;
    try out.appendSlice(gpa, base_params);

    if (q.division.len > 0) {
        try out.appendSlice(gpa, "&division=");
        const enc = try store_mod.urlEncode(gpa, q.division);
        defer gpa.free(enc);
        try out.appendSlice(gpa, enc);
    }

    if (q.tab != .popular) {
        if (q.order.len > 0) {
            try out.appendSlice(gpa, "&order=");
            const enc = try store_mod.urlEncode(gpa, q.order);
            defer gpa.free(enc);
            try out.appendSlice(gpa, enc);
        }
        if (q.search.len > 0) {
            try out.appendSlice(gpa, "&search=");
            const enc = try store_mod.urlEncode(gpa, q.search);
            defer gpa.free(enc);
            try out.appendSlice(gpa, enc);
        }
        if (q.tags.len > 0) {
            try out.appendSlice(gpa, "&tags=");
            const enc = try store_mod.urlEncode(gpa, q.tags);
            defer gpa.free(enc);
            try out.appendSlice(gpa, enc);
        }
        if (q.rating_min != null or q.rating_max != null) {
            const min_v = std.math.clamp(q.rating_min orelse 0.0, 0.0, 1.0);
            const max_v = std.math.clamp(q.rating_max orelse 1.0, min_v, 1.0);
            if (min_v > 0.001 or max_v < 0.999) {
                var rbuf: [64]u8 = undefined;
                const rstr = std.fmt.bufPrint(&rbuf, "&rating={d:.2},{d:.2}", .{ min_v, max_v }) catch unreachable;
                try out.appendSlice(gpa, rstr);
            }
        }
    }

    if (std.mem.eql(u8, q.uploader, "me")) {
        if (me_id) |uid| {
            var ubuf: [32]u8 = undefined;
            const ustr = std.fmt.bufPrint(&ubuf, "&uploader={d}", .{uid}) catch unreachable;
            try out.appendSlice(gpa, ustr);
        }
    } else if (q.uploader.len > 0) {
        try out.appendSlice(gpa, "&uploader=");
        const enc = try store_mod.urlEncode(gpa, q.uploader);
        defer gpa.free(enc);
        try out.appendSlice(gpa, enc);
    }

    if (std.mem.eql(u8, q.stable_request, "true")) {
        try out.appendSlice(gpa, "&stableRequest=true");
    } else if (std.mem.eql(u8, q.reviewed, "true")) {
        try out.appendSlice(gpa, "&reviewed=true");
    } else if (std.mem.eql(u8, q.reviewed, "false")) {
        try out.appendSlice(gpa, "&reviewed=false&stableRequest=false");
    }

    return try out.toOwnedSlice(gpa);
}

pub fn isAllowedMediaUrl(url: []const u8) bool {
    const prefixes = [_][]const u8{
        "https://phira.5wyxi.com/files/",
        "https://phira-cdn.5wyxi.com/",
        "https://files.phira.cn/",
        "https://phira.mivik.cn/",
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, url, p)) return true;
    }
    return false;
}

pub fn parseContentRangeTotal(header_val: []const u8) ?u64 {
    const slash = std.mem.lastIndexOfScalar(u8, header_val, '/') orelse return null;
    const total_str = std.mem.trim(u8, header_val[slash + 1 ..], " \t");
    if (total_str.len == 0 or std.mem.eql(u8, total_str, "*")) return null;
    return std.fmt.parseInt(u64, total_str, 10) catch null;
}

test "parseContentRangeTotal parses valid and invalid headers" {
    try std.testing.expectEqual(@as(?u64, 5282763), parseContentRangeTotal("bytes 0-0/5282763"));
    try std.testing.expectEqual(@as(?u64, 1024), parseContentRangeTotal("bytes 0-511/1024"));
    try std.testing.expectEqual(@as(?u64, null), parseContentRangeTotal("bytes 0-0/*"));
    try std.testing.expectEqual(@as(?u64, null), parseContentRangeTotal("invalid"));
}

test "buildChartQueryPath formats divisions, order, and filters" {
    const gpa = std.testing.allocator;
    const p1 = try buildChartQueryPath(gpa, .{
        .tab = .ranked,
        .division = "troll",
        .order = "-rating",
        .search = "test song",
        .tags = "sv,-multi",
        .rating_min = 0.6,
        .rating_max = 1.0,
        .page = 2,
        .page_num = 24,
    }, null);
    defer gpa.free(p1);
    try std.testing.expect(std.mem.startsWith(u8, p1, "/chart?page=2&pageNum=24&type=0"));
    try std.testing.expect(std.mem.findPosLinear(u8, p1, 0, "&division=troll") != null);
    try std.testing.expect(std.mem.findPosLinear(u8, p1, 0, "&order=-rating") != null);
    try std.testing.expect(std.mem.findPosLinear(u8, p1, 0, "&search=test%20song") != null);
    try std.testing.expect(std.mem.findPosLinear(u8, p1, 0, "&rating=0.60,1.00") != null);

    const p2 = try buildChartQueryPath(gpa, .{
        .tab = .popular,
        .division = "visual",
        .uploader = "me",
    }, 33817);
    defer gpa.free(p2);
    try std.testing.expect(std.mem.startsWith(u8, p2, "/chart/popular?page=1&pageNum=24&type=-1&division=visual&uploader=33817"));
}

test "isAllowedMediaUrl and parseDirectChartId" {
    try std.testing.expect(isAllowedMediaUrl("https://phira.5wyxi.com/files/abc.thumbnail"));
    try std.testing.expect(isAllowedMediaUrl("https://phira-cdn.5wyxi.com/abc"));
    try std.testing.expect(!isAllowedMediaUrl("http://127.0.0.1:8080/secret"));
    try std.testing.expect(!isAllowedMediaUrl("https://evil.example.com/files/abc"));

    try std.testing.expectEqual(@as(?i32, 78201), parseDirectChartId("#78201"));
    try std.testing.expectEqual(@as(?i32, null), parseDirectChartId("78201"));
    try std.testing.expectEqual(@as(?i32, null), parseDirectChartId("#abc"));
}
