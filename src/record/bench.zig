//! `pict --record-bench`: the Phase 5.0 measurement spike. Streams screencopy for a few
//! seconds at a target frame rate and writes the frames to ffmpeg, encoding to a null
//! sink, then reports achieved fps, drops, capture latency, write time and CPU use.
//!
//! Region: `PICT_BENCH_REGION="OUTPUT:x,y,w,h"` (physical px), else the whole focused
//! output. `--encoder none` stream-copies the raw frames, to measure pict and the pipe
//! alone.

const std = @import("std");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const c = @import("c");

const Client = @import("../wl/Client.zig");
const stream_mod = @import("stream.zig");
const Stream = stream_mod.Stream;
const Pipeline = @import("Pipeline.zig");
const ffmpeg = @import("ffmpeg.zig");
const Rect = @import("../geom.zig").Rect;

pub const Opts = struct {
    output: *Client.Output,
    /// Physical rect on the output; null records all of it.
    region: ?Rect,
    fps: u32,
    seconds: u32,
    /// Null: stream copy to the null muxer (no encoding).
    encoder: ?ffmpeg.Encoder,
    damage: bool = true,
    cursor: bool = true,
    quality: u8 = 23,
    /// Write a frame on every tick even when nothing changed (the spike's first design).
    repeat_every_tick: bool = false,
};

pub fn run(gpa: Allocator, client: *Client, o: Opts) !void {
    _ = c.signal(c.SIGPIPE, @ptrFromInt(1));
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const out = o.output;
    var region: ?stream_mod.Region = null;
    var w: u32 = @intCast(out.mode_w);
    var h: u32 = @intCast(out.mode_h);
    if (o.region) |r| {
        // Bench outputs are at scale 1; physical = logical.
        region = .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
        w = @intCast(r.w);
        h = @intCast(r.h);
    }

    var s = try Stream.init(gpa, client, out, region, o.cursor, o.damage);
    defer s.deinit();

    // The first frame fixes the buffer shape and format.
    s.request(0);
    while (s.newest == null and s.err == null) try client.dispatch();
    if (s.err) |e| return e;
    const shape = s.shape.?;
    const crop: Rect = .{ .x = 0, .y = 0, .w = @intCast(@min(w, shape.width)), .h = @intCast(@min(h, shape.height)) };
    w = @intCast(crop.w & ~@as(i32, 1));
    h = @intCast(crop.h & ~@as(i32, 1));
    const crop_even: Rect = .{ .x = 0, .y = 0, .w = @intCast(w), .h = @intCast(h) };

    const argv = if (o.encoder) |e|
        try ffmpeg.recordArgs(arena, .{ .width = w, .height = h, .pix_fmt = s.pixFmt(), .fps = o.fps, .encoder = e, .quality = o.quality, .out = "", .null_sink = true })
    else
        try rawArgs(arena, w, h, s.pixFmt(), o.fps);
    const proc = try ffmpeg.Proc.spawn(arena, argv, .{ .video = true, .progress = true }, "/dev/stderr");
    var pl = Pipeline.init(&s, proc, crop_even);
    if (o.repeat_every_tick) pl.heartbeat_ns = 0;
    // The recorder starts ffmpeg when the countdown starts; give it the same head start.
    ffmpeg.sleepMs(1000);

    const tfd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
    if (tfd < 0) return error.TimerFailed;
    defer _ = c.close(tfd);
    const period_ns: i64 = @divTrunc(std.time.ns_per_s, o.fps);
    const spec: c.struct_itimerspec = .{
        .it_interval = .{ .tv_sec = 0, .tv_nsec = @intCast(period_ns) },
        .it_value = .{ .tv_sec = 0, .tv_nsec = @intCast(period_ns) },
    };
    _ = c.timerfd_settime(tfd, 0, &spec, null);

    var overruns: u64 = 0;
    var ru0: c.struct_rusage = undefined;
    _ = c.getrusage(c.RUSAGE_SELF, &ru0);
    const t0 = stream_mod.nowNs();
    const end = t0 + @as(i64, o.seconds) * std.time.ns_per_s;
    const display = client.display;
    const wl_fd = display.getFd();

    while (stream_mod.nowNs() < end and !pl.broken) {
        if (s.err) |e| return e;
        while (!display.prepareRead()) _ = display.dispatchPending();
        _ = display.flush();
        var fds: [4]posix.pollfd = undefined;
        fds[0] = .{ .fd = wl_fd, .events = posix.POLL.IN, .revents = 0 };
        fds[1] = .{ .fd = tfd, .events = posix.POLL.IN, .revents = 0 };
        const n = 2 + pl.pollFds(fds[2..]);
        _ = posix.poll(fds[0..n], 100) catch 0;
        if (fds[0].revents & posix.POLL.IN != 0) _ = display.readEvents() else display.cancelRead();
        _ = display.dispatchPending();
        if (fds[1].revents & posix.POLL.IN != 0) {
            var exp: u64 = 0;
            _ = c.read(tfd, &exp, 8);
            if (exp > 1) overruns += exp - 1;
            pl.tick(stream_mod.nowNs());
        }
        pl.service(stream_mod.nowNs());
    }
    if (pl.broken) std.debug.print("pict: ffmpeg stopped reading\n", .{});
    const wall_s = @as(f64, @floatFromInt(stream_mod.nowNs() - t0)) / 1e9;
    var ru1: c.struct_rusage = undefined;
    _ = c.getrusage(c.RUSAGE_SELF, &ru1);
    const ff_cpu_live = pl.proc.cpuNow();
    const code = pl.finish(@intCast(@divTrunc(period_ns, std.time.ns_per_ms)));

    const st = pl.stats;
    const pict_cpu = tv(ru1.ru_utime) - tv(ru0.ru_utime) + tv(ru1.ru_stime) - tv(ru0.ru_stime);
    const ff_cpu = if (pl.proc.cpu_s > 0) pl.proc.cpu_s else ff_cpu_live;
    const pg = pl.proc.progress;
    const enc_name = if (o.encoder) |e| e.ffName() else "copy";
    std.debug.print(
        \\pict record-bench: {s} {d}x{d} {s} @ {d} fps for {d:.1} s, encoder {s}, damage {s}, repeats {s}
        \\  ticks {d}: wrote {d} new + {d} repeats; {d} new frames late ({d:.2}% of ticks), timer overruns {d}
        \\  capture: {d} frames, latency avg {d:.2} ms max {d:.2} ms, in flight at tick {d}, failures {d}, no free slot {d}
        \\  write: avg {d:.2} ms max {d:.2} ms per frame
        \\  ffmpeg: exit {d}, {d} frames out, speed {d:.2}x, dup {d} drop {d}
        \\  cpu: pict {d:.1}% of a core ({d:.1}% user, {d:.1}% sys), ffmpeg {d:.1}%
        \\
    , .{
        out.displayName(),                                    w,                                               h,
        s.pixFmt(),                                           o.fps,                                           wall_s,
        enc_name,                                             if (o.damage) "on" else "off",                   if (o.repeat_every_tick) "every tick" else "1 s heartbeat",
        st.ticks,                                             st.new,                                          st.repeats,
        st.late,                                              pct(st.late, st.ticks),                          overruns,
        s.stats.frames,                                       avgMs(s.stats.latency_ns_total, s.stats.frames), nsMs(s.stats.latency_ns_max),
        st.in_flight,                                         s.stats.failures,                                s.stats.no_slot,
        avgMs(st.write_ns_total, st.written()),               nsMs(st.write_ns_max),                           code,
        pg.frame,                                             pg.speed,                                        pg.dup,
        pg.drop,                                              pict_cpu / wall_s * 100,                         (tv(ru1.ru_utime) - tv(ru0.ru_utime)) / wall_s * 100,
        (tv(ru1.ru_stime) - tv(ru0.ru_stime)) / wall_s * 100, ff_cpu / wall_s * 100,
    });
}

fn rawArgs(arena: Allocator, w: u32, h: u32, pix_fmt: []const u8, fps: u32) ![]const []const u8 {
    const list = [_][]const u8{
        "ffmpeg",      "-hide_banner",                                      "-nostdin",   "-loglevel",                                  "warning",       "-nostats",
        "-progress",   "pipe:4",                                            "-f",         "rawvideo",                                   "-pixel_format", pix_fmt,
        "-video_size", try std.fmt.allocPrint(arena, "{d}x{d}", .{ w, h }), "-framerate", try std.fmt.allocPrint(arena, "{d}", .{fps}), "-i",            "pipe:3",
        "-c",          "copy",                                              "-f",         "null",                                       "-",
    };
    return arena.dupe([]const u8, &list);
}

fn tv(t: c.struct_timeval) f64 {
    return @as(f64, @floatFromInt(t.tv_sec)) + @as(f64, @floatFromInt(t.tv_usec)) / 1e6;
}

fn pct(a: u64, b: u64) f64 {
    if (b == 0) return 0;
    return @as(f64, @floatFromInt(a)) * 100 / @as(f64, @floatFromInt(b));
}

fn avgMs(total: u64, n: u64) f64 {
    if (n == 0) return 0;
    return @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(n)) / 1e6;
}

fn nsMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1e6;
}
