const std = @import("std");
const Io = std.Io;

const store_mod = @import("store.zig");
const zip_mod = @import("zip.zig");
const phira_mod = @import("phira.zig");
const downloader_mod = @import("downloader.zig");
const server_mod = @import("server.zig");
const ffi_mod = @import("ffi.zig");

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
            try printStdout(io, "phira-downloader " ++ server_mod.VERSION ++ "\n");
            return;
        },
        else => return err,
    };

    const running = try server_mod.startBound(gpa, io, init.environ_map, cfg);
    defer running.deinit();

    var banner_buf: [512]u8 = undefined;
    const banner = std.fmt.bufPrint(
        &banner_buf,
        "phira-downloader v{s}\n" ++
            "  Web UI : http://{s}:{d}\n" ++
            "  DataDir: {s}\n" ++
            "  Threads: workers={d}, chunks={d}\n",
        .{ server_mod.VERSION, cfg.host, running.bound_port, cfg.data_dir, cfg.workers, cfg.chunks },
    ) catch "phira-downloader started\n";
    try printStdout(io, banner);

    running.serveForever();
}

fn parseArgs(args: []const []const u8) !server_mod.Config {
    var cfg: server_mod.Config = .{};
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
        } else if (std.mem.eql(u8, arg, "--ca-bundle") and i + 1 < args.len) {
            i += 1;
            cfg.ca_bundle_path = args[i];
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
        \\  --ca-bundle <pem>    Custom CA certificates PEM path (optional)
        \\  -w, --workers <n>    Concurrent chart download workers, 1-16 (default: 4)
        \\  -c, --chunks <n>     Range chunk threads per chart file, 1-16 (default: 4)
        \\  -v, --version        Print version and exit
        \\  -h, --help           Show this help message
        \\
    ;
    try printStdout(io, usage);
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
        "--ca-bundle",
        "/etc/ssl/cert.pem",
        "-w",
        "8",
        "-c",
        "6",
    };
    const cfg = try parseArgs(&argv);
    try std.testing.expectEqualStrings("0.0.0.0", cfg.host);
    try std.testing.expectEqual(@as(u16, 9090), cfg.port);
    try std.testing.expectEqualStrings("my_data", cfg.data_dir);
    try std.testing.expectEqualStrings("/etc/ssl/cert.pem", cfg.ca_bundle_path.?);
    try std.testing.expectEqual(@as(u32, 8), cfg.workers);
    try std.testing.expectEqual(@as(u32, 6), cfg.chunks);
}

test {
    _ = store_mod;
    _ = zip_mod;
    _ = phira_mod;
    _ = downloader_mod;
    _ = server_mod;
    _ = ffi_mod;
}
