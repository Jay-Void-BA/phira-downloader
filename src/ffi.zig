const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const server_mod = @import("server.zig");

// iOS SDK does not export macOS's private `_dyld_get_image_header_containing_address`,
// which Zig's Mach-O stack-trace symbolizer references in default panic handlers.
pub const panic = if (builtin.os.tag == .ios) std.debug.simple_panic else std.debug.FullPanic(std.debug.defaultPanic);
pub const debug = if (builtin.os.tag == .ios) struct {
    pub const SelfInfo = void;
} else struct {};

var start_lock: std.atomic.Value(u32) = .init(0);
var active_port: std.atomic.Value(i32) = .init(0);

// Process-lifetime Io runtime for embedded mobile usage.
var mobile_threaded: Io.Threaded = undefined;
var mobile_vtable: Io.VTable = undefined;

fn lockInit() void {
    while (start_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn unlockInit() void {
    start_lock.store(0, .release);
}

/// Start the embedded Zig HTTP backend on `127.0.0.1` for iOS and Android.
/// Idempotent: subsequent calls return the already-bound TCP port (> 0).
/// Returns negative error code on failure.
pub export fn phira_start_server(
    data_dir_z: [*:0]const u8,
    ca_bundle_z: ?[*:0]const u8,
    preferred_port: u16,
    workers: u32,
    chunks: u32,
) i32 {
    const existing = active_port.load(.acquire);
    if (existing > 0) return existing;

    lockInit();
    defer unlockInit();

    const again = active_port.load(.acquire);
    if (again > 0) return again;

    const port = startInner(
        std.mem.sliceTo(data_dir_z, 0),
        if (ca_bundle_z) |p| std.mem.sliceTo(p, 0) else null,
        preferred_port,
        workers,
        chunks,
    ) catch return -1;

    active_port.store(@intCast(port), .release);
    return @intCast(port);
}

pub export fn phira_get_port() i32 {
    return active_port.load(.acquire);
}

fn startInner(
    data_dir: []const u8,
    ca_bundle_path: ?[]const u8,
    preferred_port: u16,
    workers: u32,
    chunks: u32,
) !u16 {
    const gpa = if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;
    mobile_threaded = .init(gpa, .{});
    const base_io = mobile_threaded.io();
    const io = buildPlatformIo(base_io);

    const running = try server_mod.startBound(gpa, io, null, .{
        .host = "127.0.0.1",
        .port = preferred_port,
        .data_dir = data_dir,
        .ca_bundle_path = ca_bundle_path,
        .workers = if (workers == 0) 4 else workers,
        .chunks = if (chunks == 0) 4 else chunks,
        .fallback_ephemeral_port = true,
    });

    const bound_port = running.bound_port;
    const th = try std.Thread.spawn(.{}, acceptThread, .{running});
    th.detach();
    return bound_port;
}

fn acceptThread(running: *server_mod.RunningServer) void {
    running.serveForever();
}

fn buildPlatformIo(base_io: Io) Io {
    if (comptime builtin.abi.isAndroid() and builtin.link_libc) {
        mobile_vtable = base_io.vtable.*;
        mobile_vtable.netLookup = AndroidDns.netLookup;
        return .{
            .userdata = base_io.userdata,
            .vtable = &mobile_vtable,
        };
    }
    return base_io;
}

/// Android does not provide `/etc/resolv.conf`; route DNS lookups through Bionic's
/// `getaddrinfo` so Wi-Fi, Cellular, VPN, and Android Private DNS all work natively.
const AndroidDns = struct {
    fn netLookup(
        userdata: ?*anyopaque,
        host_name: Io.net.HostName,
        resolved: *Io.Queue(Io.net.HostName.LookupResult),
        options: Io.net.HostName.LookupOptions,
    ) Io.net.HostName.LookupError!void {
        const t: *Io.Threaded = @ptrCast(@alignCast(userdata));
        const t_io = t.io();
        const name = host_name.bytes;

        if (Io.net.IpAddress.parseIp4(name, options.port)) |addr| {
            resolved.putOne(t_io, .{ .address = addr }) catch return error.Unexpected;
            return;
        } else |_| {}
        if (Io.net.IpAddress.parseIp6(name, options.port)) |addr| {
            resolved.putOne(t_io, .{ .address = addr }) catch return error.Unexpected;
            return;
        } else |_| {}

        var name_buf: [Io.net.HostName.max_len + 1]u8 = undefined;
        if (name.len >= name_buf.len) return error.UnknownHostName;
        @memcpy(name_buf[0..name.len], name);
        name_buf[name.len] = 0;

        var port_buf: [8]u8 = undefined;
        const port_z = std.fmt.bufPrintZ(&port_buf, "{d}", .{options.port}) catch return error.Unexpected;

        const hints: std.c.addrinfo = .{
            .flags = .{ .NUMERICSERV = true },
            .family = switch (options.family orelse .ip4) {
                .ip4 => std.posix.AF.INET,
                .ip6 => std.posix.AF.INET6,
            },
            .socktype = std.posix.SOCK.STREAM,
            .protocol = std.posix.IPPROTO.TCP,
            .addrlen = 0,
            .canonname = null,
            .addr = null,
            .next = null,
        };

        var res: ?*std.c.addrinfo = null;
        const rc = std.c.getaddrinfo(@ptrCast(&name_buf), port_z.ptr, &hints, &res);
        if (@intFromEnum(rc) != 0) {
            if (options.family == null) {
                var any_hints = hints;
                any_hints.family = std.posix.AF.UNSPEC;
                const rc2 = std.c.getaddrinfo(@ptrCast(&name_buf), port_z.ptr, &any_hints, &res);
                if (@intFromEnum(rc2) != 0) return error.UnknownHostName;
            } else {
                return error.UnknownHostName;
            }
        }
        defer if (res) |r| std.c.freeaddrinfo(r);

        var pushed: usize = 0;
        var cur = res;
        while (cur) |info| : (cur = info.next) {
            const raw_addr = info.addr orelse continue;
            if (raw_addr.family != std.posix.AF.INET and raw_addr.family != std.posix.AF.INET6) continue;
            const ip = Io.Threaded.addressFromPosix(@alignCast(@fieldParentPtr("any", raw_addr)));
            resolved.putOne(t_io, .{ .address = ip }) catch return error.Unexpected;
            pushed += 1;
        }
        if (pushed == 0) return error.UnknownHostName;
    }
};
