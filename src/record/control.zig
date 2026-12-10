//! The running recorder's control socket, `$XDG_RUNTIME_DIR/pict/record.sock`.
//!
//! One command per connection ("stop", "pause" or "status"), one reply line. A second
//! `pict --record` connects, sends "stop" and exits, so one key starts and stops. A
//! socket left by a crashed recorder refuses connections; it is unlinked and replaced.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c");

pub const Error = error{ NoRuntimeDir, PathTooLong, SocketFailed, AlreadyRunning };

/// `$XDG_RUNTIME_DIR/pict/record.sock` (the directory is created, mode 0700).
pub fn socketPath(arena: Allocator, env: *const std.process.Environ.Map) ![:0]const u8 {
    const run_dir = env.get("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDir;
    const dir = try std.fmt.allocPrintSentinel(arena, "{s}/pict", .{run_dir}, 0);
    _ = c.mkdir(dir.ptr, 0o700);
    return std.fmt.allocPrintSentinel(arena, "{s}/record.sock", .{dir}, 0);
}

fn address(path: [:0]const u8) Error!c.struct_sockaddr_un {
    var sa: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    sa.sun_family = c.AF_UNIX;
    if (path.len >= sa.sun_path.len) return error.PathTooLong;
    @memcpy(sa.sun_path[0..path.len], path);
    return sa;
}

/// Send `cmd` to a running recorder. Returns its reply (owned by `arena`), or null when
/// none is running.
pub fn send(arena: Allocator, path: [:0]const u8, cmd: []const u8) !?[]const u8 {
    const fd = try connect(path) orelse return null;
    defer _ = c.close(fd);
    var line_buf: [32]u8 = undefined;
    const line = try std.fmt.bufPrint(&line_buf, "{s}\n", .{cmd});
    if (c.write(fd, line.ptr, line.len) != @as(isize, @intCast(line.len))) return error.SocketFailed;
    _ = c.shutdown(fd, c.SHUT_WR);
    var out: std.ArrayList(u8) = .empty;
    var buf: [1024]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) break;
        try out.appendSlice(arena, buf[0..@intCast(n)]);
        if (out.items.len > 64 * 1024) break;
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}

/// A connected socket, or null if nothing is listening (no socket, or a stale one).
fn connect(path: [:0]const u8) !?c_int {
    const sa = try address(path);
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return error.SocketFailed;
    // A reply can take a moment (the recorder answers between frames), but never long.
    const tv: c.struct_timeval = .{ .tv_sec = 5, .tv_usec = 0 };
    _ = c.setsockopt(fd, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
    if (c.connect(fd, .{ .__sockaddr__ = @ptrCast(&sa) }, @sizeOf(c.struct_sockaddr_un)) != 0) {
        const e = std.c._errno().*;
        _ = c.close(fd);
        if (e == @backingInt(std.posix.E.NOENT) or e == @backingInt(std.posix.E.CONNREFUSED)) return null;
        return error.SocketFailed;
    }
    return fd;
}

pub const Server = struct {
    fd: c_int,
    path: [:0]const u8,

    /// Listen at `path`, replacing a stale socket. AlreadyRunning if a recorder answers.
    pub fn listen(path: [:0]const u8) !Server {
        if (try connect(path)) |fd| {
            _ = c.close(fd);
            return error.AlreadyRunning;
        }
        _ = c.unlink(path.ptr);
        const sa = try address(path);
        const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = c.close(fd);
        if (c.bind(fd, .{ .__sockaddr__ = @ptrCast(&sa) }, @sizeOf(c.struct_sockaddr_un)) != 0) return error.SocketFailed;
        _ = c.chmod(path.ptr, 0o600);
        if (c.listen(fd, 8) != 0) return error.SocketFailed;
        return .{ .fd = fd, .path = path };
    }

    pub fn deinit(s: *Server) void {
        _ = c.close(s.fd);
        _ = c.unlink(s.path.ptr);
    }

    /// Accept every pending connection, answering each with `handler(ctx, cmd)`.
    pub fn serve(s: *Server, ctx: anytype, comptime handler: fn (@TypeOf(ctx), Command, []u8) []const u8) void {
        while (true) {
            const conn = c.accept4(s.fd, .{ .__sockaddr__ = null }, null, c.SOCK_CLOEXEC);
            if (conn < 0) return;
            defer _ = c.close(conn);
            const tv: c.struct_timeval = .{ .tv_sec = 0, .tv_usec = 200_000 };
            _ = c.setsockopt(conn, c.SOL_SOCKET, c.SO_RCVTIMEO, &tv, @sizeOf(c.struct_timeval));
            var buf: [64]u8 = undefined;
            var len: usize = 0;
            while (len < buf.len) {
                const n = c.read(conn, buf[len..].ptr, buf.len - len);
                if (n <= 0) break;
                len += @intCast(n);
                if (std.mem.indexOfScalar(u8, buf[0..len], '\n') != null) break;
            }
            var reply_buf: [1024]u8 = undefined;
            const reply = if (Command.parse(buf[0..len])) |cmd| handler(ctx, cmd, &reply_buf) else "error: unknown command";
            _ = c.write(conn, reply.ptr, reply.len);
            _ = c.write(conn, "\n", 1);
        }
    }
};

pub const Command = enum {
    stop,
    pause,
    status,

    pub fn parse(line: []const u8) ?Command {
        return std.meta.stringToEnum(Command, std.mem.trim(u8, line, " \r\n"));
    }
};

/// The reply to "status" when nothing is recording, in waybar's custom-module format.
pub const idle_status = "{\"text\":\"\",\"tooltip\":\"Not recording\",\"class\":\"idle\",\"alt\":\"idle\",\"state\":\"idle\"}";

/// waybar-style status JSON.
pub fn statusJson(buf: []u8, state: []const u8, elapsed_s: f64, detail: []const u8) []const u8 {
    const secs: u64 = @intFromFloat(@max(0, elapsed_s));
    const icon = if (std.mem.eql(u8, state, "paused")) "\u{23f8}" else "\u{23fa}";
    var tbuf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&tbuf, "{s} {d}:{d:0>2}", .{ icon, secs / 60, secs % 60 }) catch "";
    return std.fmt.bufPrint(buf, "{{\"text\":\"{s}\",\"tooltip\":\"{s}\",\"class\":\"{s}\",\"alt\":\"{s}\",\"state\":\"{s}\",\"elapsed\":{d:.1}}}", .{ text, detail, state, state, state, elapsed_s }) catch idle_status;
}

test "command parsing" {
    try std.testing.expectEqual(Command.stop, Command.parse("stop\n").?);
    try std.testing.expectEqual(Command.status, Command.parse(" status ").?);
    try std.testing.expect(Command.parse("explode") == null);
}

test "status json" {
    var buf: [256]u8 = undefined;
    const s = statusJson(&buf, "recording", 75.4, "DP-3 800x600");
    try std.testing.expect(std.mem.indexOf(u8, s, "1:15") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"class\":\"recording\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"elapsed\":75.4") != null);
}

test "server and client round trip" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var name_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&name_buf, "/tmp/pict-test-{d}.sock", .{c.getpid()}, 0);
    try std.testing.expect((try send(arena, path, "status")) == null); // nobody listening
    var server = try Server.listen(path);
    defer server.deinit();
    try std.testing.expectError(error.AlreadyRunning, Server.listen(path));

    const Ctx = struct {
        got: ?Command = null,
        fn handle(self: *@This(), cmd: Command, _: []u8) []const u8 {
            self.got = cmd;
            return "ok";
        }
    };
    var ctx: Ctx = .{};
    // Client in a thread, since the server answers synchronously.
    const T = struct {
        fn run(p: [:0]const u8, out: *?[]const u8, a: Allocator) void {
            out.* = send(a, p, "pause") catch null;
        }
    };
    var reply: ?[]const u8 = null;
    const th = try std.Thread.spawn(.{}, T.run, .{ path, &reply, arena });
    var tries: u32 = 0;
    while (ctx.got == null and tries < 200) : (tries += 1) {
        server.serve(&ctx, Ctx.handle);
        var ts: c.struct_timespec = .{ .tv_sec = 0, .tv_nsec = 5_000_000 };
        _ = c.nanosleep(&ts, null);
    }
    th.join();
    try std.testing.expectEqual(Command.pause, ctx.got.?);
    try std.testing.expectEqualStrings("ok", reply.?);
}
