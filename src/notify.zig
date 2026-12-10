//! Desktop notifications over D-Bus (org.freedesktop.Notifications), via sd-bus, which
//! the editor already links for the file dialog. Best effort: failures are ignored.

const std = @import("std");
const c = @import("c");

pub const Opts = struct {
    icon: []const u8 = "edit-paste",
    timeout_ms: i32 = 4000,
    /// Action keys and labels, flattened: key, label, key, label...
    actions: []const []const u8 = &.{},
    /// Replace an earlier notification (its id), or 0.
    replaces: u32 = 0,
};

pub fn send(summary: []const u8, body: []const u8) void {
    _ = sendOpts(summary, body, .{});
}

/// Show a notification; returns its id, or 0 if it couldn't be shown.
pub fn sendOpts(summary: []const u8, body: []const u8, o: Opts) u32 {
    var bus: ?*c.sd_bus = null;
    if (c.sd_bus_open_user(&bus) < 0) return 0;
    defer _ = c.sd_bus_flush_close_unref(bus);
    return notifyOn(bus, summary, body, o);
}

fn notifyOn(bus: ?*c.sd_bus, summary: []const u8, body: []const u8, o: Opts) u32 {
    var sbuf: [256]u8 = undefined;
    var bbuf: [512]u8 = undefined;
    var ibuf: [64]u8 = undefined;
    const s = zstr(&sbuf, summary);
    const b = zstr(&bbuf, body);
    const icon = zstr(&ibuf, o.icon);

    var m: ?*c.sd_bus_message = null;
    if (c.sd_bus_message_new_method_call(bus, &m, "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "Notify") < 0) return 0;
    defer _ = c.sd_bus_message_unref(m);
    if (c.sd_bus_message_append_basic(m, 's', "pict") < 0) return 0;
    if (c.sd_bus_message_append_basic(m, 'u', &o.replaces) < 0) return 0;
    if (c.sd_bus_message_append_basic(m, 's', icon.ptr) < 0) return 0;
    if (c.sd_bus_message_append_basic(m, 's', s.ptr) < 0) return 0;
    if (c.sd_bus_message_append_basic(m, 's', b.ptr) < 0) return 0;
    if (c.sd_bus_message_open_container(m, 'a', "s") < 0) return 0;
    for (o.actions) |a| {
        var abuf: [64]u8 = undefined;
        if (c.sd_bus_message_append_basic(m, 's', zstr(&abuf, a).ptr) < 0) return 0;
    }
    if (c.sd_bus_message_close_container(m) < 0) return 0;
    if (c.sd_bus_message_open_container(m, 'a', "{sv}") < 0) return 0;
    if (c.sd_bus_message_close_container(m) < 0) return 0;
    if (c.sd_bus_message_append_basic(m, 'i', &o.timeout_ms) < 0) return 0;

    var err: c.sd_bus_error = std.mem.zeroes(c.sd_bus_error);
    defer c.sd_bus_error_free(&err);
    var reply: ?*c.sd_bus_message = null;
    if (c.sd_bus_call(bus, m, 2 * std.time.us_per_s, &err, &reply) < 0) return 0;
    defer _ = c.sd_bus_message_unref(reply);
    var id: u32 = 0;
    if (c.sd_bus_message_read_basic(reply, 'u', &id) < 0) return 0;
    return id;
}

/// Close notification `id` (no-op for 0).
pub fn close(id: u32) void {
    if (id == 0) return;
    var bus: ?*c.sd_bus = null;
    if (c.sd_bus_open_user(&bus) < 0) return;
    defer _ = c.sd_bus_flush_close_unref(bus);
    var err: c.sd_bus_error = std.mem.zeroes(c.sd_bus_error);
    defer c.sd_bus_error_free(&err);
    var reply: ?*c.sd_bus_message = null;
    if (c.sd_bus_call_method(bus, "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "CloseNotification", &err, &reply, "u", id) >= 0)
        _ = c.sd_bus_message_unref(reply);
}

/// Whether the notification server supports actions.
pub fn hasActions() bool {
    var bus: ?*c.sd_bus = null;
    if (c.sd_bus_open_user(&bus) < 0) return false;
    defer _ = c.sd_bus_flush_close_unref(bus);
    var err: c.sd_bus_error = std.mem.zeroes(c.sd_bus_error);
    defer c.sd_bus_error_free(&err);
    var reply: ?*c.sd_bus_message = null;
    if (c.sd_bus_call_method(bus, "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "GetCapabilities", &err, &reply, "") < 0) return false;
    defer _ = c.sd_bus_message_unref(reply);
    if (c.sd_bus_message_enter_container(reply, 'a', "s") < 0) return false;
    while (true) {
        var cap: [*c]const u8 = null;
        if (c.sd_bus_message_read_basic(reply, 's', @ptrCast(&cap)) <= 0) break;
        if (std.mem.eql(u8, std.mem.span(cap), "actions")) return true;
    }
    return false;
}

/// Show a notification whose "Open" action (and a click on it) opens `path` with
/// xdg-open. A detached process waits for the click, for at most `linger_s` seconds, so
/// pict itself can exit. Falls back to a plain notification.
pub fn sendOpenable(summary: []const u8, body: []const u8, icon: []const u8, path: []const u8, linger_s: u32) void {
    if (!hasActions()) {
        _ = sendOpts(summary, body, .{ .icon = icon, .timeout_ms = 8000 });
        return;
    }
    var path_buf: [4096]u8 = undefined;
    const path_z = zstr(&path_buf, path);
    const pid = c.fork();
    if (pid < 0) {
        _ = sendOpts(summary, body, .{ .icon = icon, .timeout_ms = 8000 });
        return;
    }
    if (pid == 0) {
        _ = c.setsid();
        const pid2 = c.fork();
        if (pid2 == 0) {
            const devnull = c.open("/dev/null", c.O_RDWR);
            if (devnull >= 0) {
                _ = c.dup2(devnull, 0);
                _ = c.dup2(devnull, 1);
                _ = c.dup2(devnull, 2);
            }
            c._exit(waitForOpen(summary, body, icon, path_z, linger_s));
        }
        c._exit(0);
    }
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
}

const Waiter = struct {
    id: u32 = 0,
    opened: bool = false,
    closed: bool = false,
};

fn onSignal(m: ?*c.sd_bus_message, userdata: ?*anyopaque, _: [*c]c.sd_bus_error) callconv(.c) c_int {
    const w: *Waiter = @ptrCast(@alignCast(userdata.?));
    var id: u32 = 0;
    if (c.sd_bus_message_read_basic(m, 'u', &id) < 0 or id != w.id) return 0;
    const member = std.mem.span(c.sd_bus_message_get_member(m));
    if (std.mem.eql(u8, member, "ActionInvoked")) w.opened = true else w.closed = true;
    return 0;
}

fn waitForOpen(summary: []const u8, body: []const u8, icon: []const u8, path: [:0]const u8, linger_s: u32) u8 {
    var bus: ?*c.sd_bus = null;
    if (c.sd_bus_open_user(&bus) < 0) return 1;
    defer _ = c.sd_bus_flush_close_unref(bus);
    var w: Waiter = .{};
    // Match before sending, so a quick click isn't missed.
    if (c.sd_bus_match_signal(bus, null, "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "ActionInvoked", onSignal, &w) < 0) return 1;
    if (c.sd_bus_match_signal(bus, null, "org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "NotificationClosed", onSignal, &w) < 0) return 1;
    w.id = notifyOn(bus, summary, body, .{ .icon = icon, .timeout_ms = 8000, .actions = &.{ "default", "Open", "open", "Open" } });
    if (w.id == 0) return 1;

    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    const deadline = ts.tv_sec + @as(i64, linger_s);
    while (!w.opened and !w.closed) {
        while (c.sd_bus_process(bus, null) > 0) {}
        if (w.opened or w.closed) break;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        if (ts.tv_sec >= deadline) return 0;
        if (c.sd_bus_wait(bus, 1 * std.time.us_per_s) < 0) return 1;
    }
    if (!w.opened) return 0;
    const argv = [_:null]?[*:0]const u8{ "xdg-open", path.ptr };
    _ = c.execvp("xdg-open", @ptrCast(&argv));
    return 127;
}

/// Copy into `buf` with a NUL, truncating at a UTF-8 boundary.
fn zstr(buf: []u8, s: []const u8) [:0]const u8 {
    var n = @min(s.len, buf.len - 1);
    while (n > 0 and n < s.len and (s[n] & 0xc0) == 0x80) n -= 1;
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return buf[0..n :0];
}

test "zstr truncates on a UTF-8 boundary" {
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("ab", zstr(&buf, "ab\u{00e9}z"));
}
