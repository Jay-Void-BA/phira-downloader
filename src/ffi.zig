const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const server_mod = @import("server.zig");

const is_mobile = builtin.os.tag == .ios or builtin.abi.isAndroid();

// Avoid private macOS dyld symbol on iOS and stripped-ELF DWARF unwinding on Android.
pub const panic = if (is_mobile) std.debug.simple_panic else std.debug.FullPanic(std.debug.defaultPanic);
pub const debug = if (is_mobile) struct {
    pub const SelfInfo = void;
} else struct {};

const MOBILE_THREAD_STACK_SIZE: usize = 1024 * 1024;

/// MTE-safe C heap allocator for Android (GrapheneOS / Pixel 8-10 Scudo MTE) and iOS.
/// Unlike `std.heap.c_allocator`, this NEVER calls `malloc_usable_size` to expand
/// allocations in-place beyond the requested MTE-tagged granule, preventing `SEGV_MTESERR`.
const safe_c_allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &SafeCAllocator.vtable,
};

const SafeCAllocator = struct {
    const c = std.c;

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn isStandardAlign(alignment: Alignment) bool {
        return alignment.toByteUnits() <= @alignOf(c.max_align_t);
    }

    fn alloc(_: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
        if (len == 0) return null;
        if (isStandardAlign(alignment)) {
            const actual_len = @max(len, alignment.toByteUnits());
            const ptr = c.malloc(actual_len) orelse return null;
            return @ptrCast(ptr);
        }
        const effective_align = @max(alignment.toByteUnits(), @sizeOf(usize));
        var aligned_ptr: ?*anyopaque = null;
        if (c.posix_memalign(&aligned_ptr, effective_align, len) != 0) return null;
        return @ptrCast(aligned_ptr orelse return null);
    }

    fn resize(_: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
        // Never grow in-place via `malloc_usable_size` — under ARMv9 MTE only the
        // originally requested bytes (rounded to 16B) carry the allocation's memory tag.
        return new_len <= memory.len;
    }

    fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) ?[*]u8 {
        if (new_len <= memory.len) return memory.ptr;
        if (isStandardAlign(alignment)) {
            const actual_len = @max(new_len, alignment.toByteUnits());
            const ptr = c.realloc(memory.ptr, actual_len) orelse return null;
            return @ptrCast(ptr);
        }
        return null;
    }

    fn free(_: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
        c.free(memory.ptr);
    }
};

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
    const gpa = if (builtin.link_libc) safe_c_allocator else std.heap.smp_allocator;
    mobile_threaded = .init(gpa, .{
        .stack_size = MOBILE_THREAD_STACK_SIZE,
    });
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
    const th = try std.Thread.spawn(.{ .stack_size = MOBILE_THREAD_STACK_SIZE }, acceptThread, .{running});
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
        // Contract: MUST always close `resolved` before returning, even on error.
        defer resolved.close(t_io);

        const name = host_name.bytes;

        if (Io.net.IpAddress.parseIp4(name, options.port)) |addr| {
            resolved.putOne(t_io, .{ .address = addr }) catch |err| switch (err) {
                error.Closed => return,
                error.Canceled => return error.Canceled,
            };
            return;
        } else |_| {}
        if (Io.net.IpAddress.parseIp6(name, options.port)) |addr| {
            resolved.putOne(t_io, .{ .address = addr }) catch |err| switch (err) {
                error.Closed => return,
                error.Canceled => return error.Canceled,
            };
            return;
        } else |_| {}
        if (std.ascii.eqlIgnoreCase(name, "localhost")) {
            resolved.putOne(t_io, .{ .address = .{ .ip4 = .loopback(options.port) } }) catch |err| switch (err) {
                error.Closed => return,
                error.Canceled => return error.Canceled,
            };
            return;
        }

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
            // Copy exact sockaddr size into local storage so we never read past
            // Bionic Scudo's MTE-tagged 16-byte sockaddr_in allocation.
            var storage: Io.Threaded.PosixAddress = undefined;
            if (raw_addr.family == std.posix.AF.INET and info.addrlen >= @sizeOf(std.posix.sockaddr.in)) {
                const src: [*]const u8 = @ptrCast(raw_addr);
                const dst: [*]u8 = @ptrCast(&storage.in);
                @memcpy(dst[0..@sizeOf(std.posix.sockaddr.in)], src[0..@sizeOf(std.posix.sockaddr.in)]);
            } else if (raw_addr.family == std.posix.AF.INET6 and info.addrlen >= @sizeOf(std.posix.sockaddr.in6)) {
                const src: [*]const u8 = @ptrCast(raw_addr);
                const dst: [*]u8 = @ptrCast(&storage.in6);
                @memcpy(dst[0..@sizeOf(std.posix.sockaddr.in6)], src[0..@sizeOf(std.posix.sockaddr.in6)]);
            } else {
                continue;
            }

            const ip = Io.Threaded.addressFromPosix(&storage);
            resolved.putOne(t_io, .{ .address = ip }) catch |err| switch (err) {
                error.Closed => break,
                error.Canceled => return error.Canceled,
            };
            pushed += 1;
        }
        if (pushed == 0) return error.UnknownHostName;
    }
};
