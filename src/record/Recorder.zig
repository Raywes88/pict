//! `pict --record`: select → countdown → recording ⇄ paused → finishing.
//!
//! One process owns a recording from the selection to the saved file. It listens on the
//! control socket from the start, so a second `pict --record` (or `--record-stop`)
//! cancels a selection or countdown and stops a recording. Each stretch between pauses
//! is its own MKV segment in ~/.cache/pict, written by one ffmpeg; on stop they're
//! remuxed (or concatenated) to MP4, or converted to WebM or GIF, and deleted. A
//! recording whose pict died is recovered from its segments on the next start.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;
const c = @import("c");

const main = @import("../main.zig");
const cli = @import("../cli.zig");
const Config = @import("../config.zig").Config;
const Client = @import("../wl/Client.zig");
const Overlay = @import("../overlay/Overlay.zig");
const niri = @import("../niri.zig");
const notify = @import("../notify.zig");
const clipboard = @import("../clipboard.zig");
const save = @import("../save.zig");
const binds = @import("../binds.zig");
const Rect = @import("../geom.zig").Rect;
const control = @import("control.zig");
const ffmpeg = @import("ffmpeg.zig");
const stream_mod = @import("stream.zig");
const Stream = stream_mod.Stream;
const Pipeline = @import("Pipeline.zig");
const Indicator = @import("indicator.zig").Indicator;

const Outcome = enum(u8) { recorded = 0, cancelled = 1, failed = 2 };

/// Gap between the two copies of the last frame that end a segment (see Pipeline.finish).
const end_gap_ms = 5;

/// Everything that decides how this recording is made, from [record] and the flags.
pub const Settings = struct {
    fps: u32,
    audio: ffmpeg.Audio,
    /// Null: pick automatically.
    encoder: ?ffmpeg.Encoder,
    quality: u8,
    format: ffmpeg.OutFormat,
    countdown: u32,
    cursor: bool,
    show_border: bool,
    copy: bool,
    /// `-o PATH`, else a new file in `dir` named from `template`.
    out_path: ?[]const u8,
    dir: []const u8,
    template: [:0]const u8,
    timings: bool,

    pub fn resolve(gpa: Allocator, cfg: *const Config, o: cli.Options, home: ?[]const u8) !Settings {
        return .{
            .fps = o.fps orelse cfg.rec_fps,
            .audio = o.audio orelse cfg.rec_audio,
            .encoder = o.encoder orelse cfg.rec_encoder,
            .quality = cfg.rec_quality,
            .format = o.rec_format orelse cfg.rec_format,
            .countdown = cfg.rec_countdown,
            .cursor = if (o.cursor_set) o.cursor else cfg.rec_cursor,
            .show_border = cfg.rec_show_border,
            .copy = cfg.rec_copy and !o.no_copy,
            .out_path = o.output_path,
            .dir = try cfg.recordDir(gpa, home),
            .template = cfg.rec_filename,
            .timings = o.timings,
        };
    }
};

/// What is being recorded.
const Target = struct {
    output: *Client.Output,
    /// Upright physical rect on the output.
    rect: Rect,
    /// The whole output.
    full: bool,
    /// Physical px per logical px.
    scale: f64,
    /// Upright physical size of the output.
    pw: u32,
    ph: u32,
};

const State = enum { selecting, countdown, recording, paused, finishing };

/// PICT_TEST_RECORD="seconds=3,pause=1-2": stop after 3 s of wall time, pausing from
/// 1 s to 2 s. For scripted tests together with PICT_TEST_AUTOSELECT.
const TestScript = struct {
    seconds: ?f64 = null,
    pause_at: ?f64 = null,
    resume_at: ?f64 = null,

    fn parse(spec: []const u8) TestScript {
        var t: TestScript = .{};
        var it = std.mem.tokenizeScalar(u8, spec, ',');
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            const k = kv[0..eq];
            const v = kv[eq + 1 ..];
            if (std.mem.eql(u8, k, "seconds")) t.seconds = std.fmt.parseFloat(f64, v) catch null;
            if (std.mem.eql(u8, k, "pause")) {
                const dash = std.mem.indexOfScalar(u8, v, '-') orelse continue;
                t.pause_at = std.fmt.parseFloat(f64, v[0..dash]) catch null;
                t.resume_at = std.fmt.parseFloat(f64, v[dash + 1 ..]) catch null;
            }
        }
        return t;
    }
};

const Rec = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    st: Settings,
    cache_dir: []const u8,
    server: *control.Server,
    sigfd: c_int,
    tfd: c_int,

    state: State = .selecting,
    stop_requested: bool = false,
    pause_toggle: bool = false,

    client: *Client = undefined,
    target: Target = undefined,
    stream: Stream = undefined,
    have_stream: bool = false,
    pl: ?Pipeline = null,
    ind: ?*Indicator = null,
    encoder: ffmpeg.Encoder = .x264,
    /// Encoders still to try if the current one fails to start.
    fallbacks: std.ArrayList(ffmpeg.Encoder) = .empty,
    /// ffmpeg's options for every segment (out and t0 change per segment).
    rec_opts: ffmpeg.RecordOpts = undefined,
    crop: Rect = undefined,
    segments: std.ArrayList(ffmpeg.Segment) = .empty,
    /// Wall-clock µs the current segment's timestamps count from (with audio).
    seg_t0_us: i64 = 0,
    log_path: []const u8 = "",
    detail: []const u8 = "",
    hint_id: u32 = 0,

    /// Recorded time in finished segments.
    recorded_ns: i64 = 0,
    seg_start_ns: i64 = 0,
    rec_start_ns: i64 = 0,
    /// Pipeline stats summed over segments.
    stats: Pipeline.Stats = .{},
    ff_cpu_s: f64 = 0,
    script: TestScript = .{},
    error_msg: ?[]const u8 = null,

    fn period(r: *const Rec) i64 {
        return @divTrunc(std.time.ns_per_s, r.st.fps);
    }

    fn elapsedNs(r: *const Rec) i64 {
        return r.recorded_ns + if (r.state == .recording) stream_mod.nowNs() - r.seg_start_ns else 0;
    }

    // ---- control ----

    /// Drain signals and answer control-socket commands.
    fn pollControl(r: *Rec) void {
        var si: c.struct_signalfd_siginfo = undefined;
        while (c.read(r.sigfd, &si, @sizeOf(c.struct_signalfd_siginfo)) == @sizeOf(c.struct_signalfd_siginfo)) {
            r.stop_requested = true;
        }
        r.server.serve(r, onCommand);
    }

    fn onCommand(r: *Rec, cmd: control.Command, buf: []u8) []const u8 {
        switch (cmd) {
            .stop => {
                r.stop_requested = true;
                return if (r.state == .recording or r.state == .paused) "stopping" else "cancelled";
            },
            .pause => switch (r.state) {
                .recording, .paused => {
                    r.pause_toggle = !r.pause_toggle;
                    const will_pause = (r.state == .recording) == r.pause_toggle;
                    return if (will_pause) "paused" else "resumed";
                },
                else => return "error: not recording yet",
            },
            .status => {
                const secs = @as(f64, @floatFromInt(r.elapsedNs())) / 1e9;
                return control.statusJson(buf, @tagName(r.state), secs, r.detail);
            },
        }
    }

    fn selectInterrupt(ctx: *anyopaque) bool {
        const r: *Rec = @ptrCast(@alignCast(ctx));
        r.pollControl();
        return r.stop_requested;
    }

    // ---- event loop ----

    /// One pass: wait for Wayland, the ticker, signals, the socket and ffmpeg's pipes
    /// (at most `timeout_ms`), then handle what's ready. Returns whether the ticker fired.
    fn step(r: *Rec, timeout_ms: i32) !bool {
        var fds: [5]posix.pollfd = undefined;
        fds[0] = .{ .fd = r.tfd, .events = posix.POLL.IN, .revents = 0 };
        fds[1] = .{ .fd = r.sigfd, .events = posix.POLL.IN, .revents = 0 };
        fds[2] = .{ .fd = r.server.fd, .events = posix.POLL.IN, .revents = 0 };
        var n: usize = 3;
        if (r.pl) |*pl| n += pl.pollFds(fds[3..]);
        try r.client.dispatchPoll(fds[0..n], timeout_ms);
        r.pollControl();
        var ticked = false;
        if (fds[0].revents & posix.POLL.IN != 0) {
            var exp: u64 = 0;
            _ = c.read(r.tfd, &exp, 8);
            ticked = true;
        }
        if (r.pl) |*pl| pl.service(stream_mod.nowNs());
        if (r.ind) |ind| {
            if (ind.action) |a| {
                ind.action = null;
                switch (a) {
                    .stop => r.stop_requested = true,
                    .pause => r.pause_toggle = !r.pause_toggle,
                }
            }
            if (ind.closed) {
                r.stop_requested = true;
                if (r.error_msg == null) r.error_msg = "the monitor went away";
            }
            ind.render();
        }
        return ticked;
    }

    fn armTimer(r: *Rec, period_ns: i64) void {
        const secs = @divTrunc(period_ns, std.time.ns_per_s);
        const nsec = @mod(period_ns, std.time.ns_per_s);
        const spec: c.struct_itimerspec = .{
            .it_interval = .{ .tv_sec = @intCast(secs), .tv_nsec = @intCast(nsec) },
            .it_value = .{ .tv_sec = @intCast(secs), .tv_nsec = @intCast(@max(1, nsec)) },
        };
        _ = c.timerfd_settime(r.tfd, 0, &spec, null);
    }

    // ---- selection ----

    fn select(r: *Rec, o: cli.Options, t: *main.Timings) !?Target {
        const client = r.client;
        if (o.mode == .fullscreen) {
            const ipc = niri.Ipc.fromEnv(r.io, r.gpa, r.env);
            return fullTarget(main.focusedOutput(ipc, client), null);
        }
        const opts: Overlay.Options = .{
            .timings = t,
            .autoselect = testAutoselect(r.env, client),
            .interrupt = .{ .fds = &.{ r.server.fd, r.sigfd }, .ctx = r, .handler = selectInterrupt },
        };
        const sel = try Overlay.selectLive(client, opts) orelse return null;
        const rect = switch (sel.result) {
            .rect => |rr| rr,
            else => return null,
        };
        // The output under the selection's centre (live selections stay on one).
        const cx = rect.x + @divTrunc(rect.w, 2);
        const cy = rect.y + @divTrunc(rect.h, 2);
        const i = sel.layout.outputAt(cx, cy) orelse return null;
        const out = client.outputs.items[i];
        const size = Overlay.physicalSize(out);
        const bounds: Rect = .{ .x = 0, .y = 0, .w = @intCast(size[0]), .h = @intCast(size[1]) };
        const local = sel.layout.rectToLocal(i, rect).intersect(bounds);
        if (local.isEmpty()) return null;
        if (local.w == bounds.w and local.h == bounds.h) return fullTarget(out, sel.layout.geoms[i].scale);
        return .{ .output = out, .rect = local, .full = false, .scale = sel.layout.geoms[i].scale, .pw = size[0], .ph = size[1] };
    }

    // ---- capture setup ----

    /// Start the stream and wait for its first frame (its size and format fix ffmpeg's
    /// input). The frame itself is discarded.
    fn startStream(r: *Rec) !void {
        const t = r.target;
        const region: ?stream_mod.Region = if (t.full) null else logicalRegion(t);
        r.stream = try Stream.init(r.gpa, r.client, t.output, region, r.st.cursor, true);
        r.have_stream = true;
        r.stream.force_full = true;
        r.stream.request(0);
        const deadline = stream_mod.nowNs() + 3 * std.time.ns_per_s;
        while (r.stream.newest == null and r.stream.err == null) {
            if (stream_mod.nowNs() > deadline) return error.CaptureTimedOut;
            _ = try r.step(100);
            if (r.stop_requested) return;
        }
        if (r.stream.err) |e| return e;

        const shape = r.stream.shape.?;
        const raw = @backingInt(t.output.transform);
        const transformed = raw > 0 and raw <= 7;
        if (!transformed) {
            // Crop while writing: the region within the buffer, in upright pixels.
            var crop: Rect = if (t.full) .{ .x = 0, .y = 0, .w = @intCast(shape.width), .h = @intCast(shape.height) } else blk: {
                const reg = region.?;
                const ox: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(reg.x)) * t.scale));
                const oy: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(reg.y)) * t.scale));
                break :blk .{ .x = t.rect.x - ox, .y = t.rect.y - oy, .w = t.rect.w, .h = t.rect.h };
            };
            crop = clampCrop(crop, shape.width, shape.height);
            r.crop = crop;
            r.rec_opts.width = @intCast(crop.w);
            r.rec_opts.height = @intCast(crop.h);
            r.rec_opts.orient = null;
        } else {
            // Rotated or flipped: send whole buffers; ffmpeg turns them upright and crops.
            r.crop = .{ .x = 0, .y = 0, .w = @intCast(shape.width), .h = @intCast(shape.height) };
            r.rec_opts.width = shape.width;
            r.rec_opts.height = shape.height;
            const tr: u3 = @intCast(raw);
            const up = uprightDims(shape.width, shape.height, tr);
            var want: Rect = if (t.full) .{ .x = 0, .y = 0, .w = @intCast(up[0]), .h = @intCast(up[1]) } else blk: {
                const reg = region.?;
                const ox: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(reg.x)) * t.scale));
                const oy: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(reg.y)) * t.scale));
                break :blk .{ .x = t.rect.x - ox, .y = t.rect.y - oy, .w = t.rect.w, .h = t.rect.h };
            };
            want = clampCrop(want, up[0], up[1]);
            r.rec_opts.orient = try std.fmt.allocPrint(r.arena, "{s},crop={d}:{d}:{d}:{d}", .{ orientFilter(tr), want.w, want.h, want.x, want.y });
        }
        r.rec_opts.pix_fmt = r.stream.pixFmt();
        r.detail = try std.fmt.allocPrint(r.arena, "{s} {d}x{d} at {d} fps", .{ t.output.displayName(), t.rect.w, t.rect.h, r.st.fps });
    }

    fn segmentPath(r: *Rec, n: usize) ![]const u8 {
        return std.fmt.allocPrint(r.arena, "{s}/rec-{d}-{d}.{s}.mkv", .{ r.cache_dir, c.getpid(), n, @tagName(r.encoder) });
    }

    /// Start ffmpeg for the next segment. `t0_us`: wall-clock µs the segment starts at.
    fn spawnSegment(r: *Rec, t0_us: i64) !void {
        const path = try r.segmentPath(r.segments.items.len);
        var opts = r.rec_opts;
        opts.encoder = r.encoder;
        opts.out = path;
        opts.t0_us = t0_us;
        const argv = try ffmpeg.recordArgs(r.arena, opts);
        if (r.env.get("PICT_DEBUG") != null) std.debug.print("ffmpeg: {s}\n", .{try std.mem.join(r.arena, " ", argv)});
        const proc = try ffmpeg.Proc.spawn(r.arena, argv, .{ .video = true, .progress = true }, r.log_path);
        try r.segments.append(r.arena, .{ .path = path });
        r.seg_t0_us = t0_us;
        r.stream.resetPipe();
        r.pl = Pipeline.init(&r.stream, proc, r.crop);
        r.pl.?.debug = r.env.get("PICT_DEBUG") != null;
        // With audio, a frame goes out on every tick even when nothing changed: ffmpeg
        // stops reading an input that runs ahead of the others, so sparse video would
        // stall the live audio input and lose what it heard meanwhile (measured: the
        // first ~2.5 s of a recording of an idle screen).
        if (r.st.audio.any()) r.pl.?.heartbeat_ns = 0;
    }

    /// The current segment's ffmpeg died before writing anything: try the next encoder.
    fn retryEncoder(r: *Rec) !bool {
        if (r.fallbacks.items.len == 0) return false;
        var pl = r.pl.?;
        _ = pl.finish(end_gap_ms);
        r.pl = null;
        const dead = r.segments.pop().?;
        Io.Dir.cwd().deleteFile(r.io, dead.path) catch {};
        ffmpeg.forgetEncoder(r.io, r.arena, r.cache_dir);
        const next = r.fallbacks.orderedRemove(0);
        std.log.warn("{s} failed to start; trying {s}", .{ r.encoder.ffName(), next.ffName() });
        r.encoder = next;
        try r.spawnSegment(wallUs());
        return true;
    }

    // ---- phases ----

    /// Countdown over the region, then start the first segment. False if cancelled.
    fn countdown(r: *Rec) !bool {
        r.state = .countdown;
        const t = r.target;
        r.ind = try Indicator.create(r.gpa, r.client, t.output, t.rect, t.pw, t.ph, r.st.show_border, t.full);
        const ind = r.ind.?;
        if (t.full and r.st.countdown > 0) {
            // Nothing can be drawn outside a full-monitor recording: say how to stop it,
            // and close the notification before recording starts.
            var buf: [160]u8 = undefined;
            const body = if (r.stopKey()) |k|
                std.fmt.bufPrint(&buf, "Press {s} to stop.", .{k}) catch "Run pict --record-stop to stop."
            else
                "Run pict --record-stop (or pict --record again) to stop.";
            r.hint_id = notify.sendOpts("Recording the whole screen", body, .{ .icon = "media-record", .timeout_ms = @intCast(@max(500, r.st.countdown * 1000 - 400)) });
        }

        // ffmpeg starts now, so its start-up (NVENC: creating the CUDA context) hides
        // behind the countdown.
        const t0 = wallUs() + @as(i64, r.st.countdown) * std.time.us_per_s;
        try r.spawnSegment(t0);

        const start = stream_mod.nowNs();
        var shown: u32 = r.st.countdown;
        if (shown > 0) ind.setCountdown(shown);
        r.armTimer(50 * std.time.ns_per_ms);
        while (shown > 0) {
            _ = try r.step(-1);
            if (r.stop_requested) return false;
            const left_ns = @as(i64, r.st.countdown) * std.time.ns_per_s - (stream_mod.nowNs() - start);
            const digit: u32 = if (left_ns <= 0) 0 else @intCast(@divTrunc(left_ns + std.time.ns_per_s - 1, std.time.ns_per_s));
            if (digit != shown) {
                shown = digit;
                ind.setCountdown(if (digit > 0) digit else null);
            }
            if (r.pl.?.proc.poll()) {
                // ffmpeg quit during the countdown: the encoder can't do this.
                if (!try r.retryEncoder()) return error.EncoderFailed;
            }
        }
        notify.close(r.hint_id);

        // Wait until the compositor has shown a frame without the countdown.
        ind.clearCountdown();
        ind.render();
        const deadline = stream_mod.nowNs() + 500 * std.time.ns_per_ms;
        while (!ind.cleared_presented and stream_mod.nowNs() < deadline) {
            _ = try r.step(20);
            if (r.stop_requested) return false;
        }
        if (t.full) ind.hideFrame();

        r.beginSegment();
        r.rec_start_ns = r.seg_start_ns;
        return true;
    }

    fn beginSegment(r: *Rec) void {
        r.stream.discard();
        r.stream.request(r.pl.?.writer.consumed());
        r.state = .recording;
        r.seg_start_ns = stream_mod.nowNs();
        r.armTimer(r.period());
        if (r.ind) |ind| ind.setPaused(false);
    }

    /// Close the current segment.
    fn endSegment(r: *Rec) void {
        var pl = r.pl orelse return;
        r.pl = null;
        r.recorded_ns += stream_mod.nowNs() - r.seg_start_ns;
        const end_ns = stream_mod.nowNs();
        const end_wall = wallUs();
        const code = pl.finish(end_gap_ms);
        // Where the stop falls in the segment's timestamps: from t0 with audio (-copyts),
        // else from the first frame.
        const seg = &r.segments.items[r.segments.items.len - 1];
        if (pl.first_write_ns == 0) {
            // Stopped before a frame was written: nothing in it.
            Io.Dir.cwd().deleteFile(r.io, seg.path) catch {};
            _ = r.segments.pop();
        } else if (r.st.audio.any()) {
            seg.outpoint = gridOutpoint(@as(f64, @floatFromInt(end_wall - r.seg_t0_us)) / 1e6, r.st.fps);
        } else {
            seg.outpoint = gridOutpoint(@as(f64, @floatFromInt(end_ns - pl.first_write_ns)) / 1e9, r.st.fps);
        }
        if (r.env.get("PICT_DEBUG") != null) std.debug.print("segment: first write +{d:.1} ms, stop +{d:.1} ms, finish {d:.1} ms, ffmpeg frames {d}\n", .{
            @as(f64, @floatFromInt(pl.first_write_ns - r.seg_start_ns)) / 1e6,
            @as(f64, @floatFromInt(end_ns - r.seg_start_ns)) / 1e6,
            @as(f64, @floatFromInt(stream_mod.nowNs() - end_ns)) / 1e6,
            pl.proc.progress.frame,
        });
        const s = pl.stats;
        r.stats.ticks += s.ticks;
        r.stats.new += s.new;
        r.stats.repeats += s.repeats;
        r.stats.late += s.late;
        r.stats.in_flight += s.in_flight;
        r.stats.write_ns_total += s.write_ns_total;
        r.stats.write_ns_max = @max(r.stats.write_ns_max, s.write_ns_max);
        r.ff_cpu_s += pl.proc.cpu_s;
        if (code != 0 and r.error_msg == null) r.error_msg = "ffmpeg reported an error while recording";
    }

    fn pause(r: *Rec) void {
        r.endSegment();
        // Without audio, the next segment's ffmpeg can start now, so its start-up isn't a
        // frozen first frame after resuming. (With audio it would hear the pause.)
        if (!r.st.audio.any()) r.spawnSegment(wallUs()) catch {};
        r.state = .paused;
        r.armTimer(100 * std.time.ns_per_ms);
        if (r.ind) |ind| ind.setPaused(true);
    }

    /// Close a segment that never got a frame (the one started during a pause).
    fn dropIdleSegment(r: *Rec) void {
        var pl = r.pl orelse return;
        r.pl = null;
        pl.proc.closeVideo();
        pl.writer.fd = -1;
        _ = pl.proc.wait(2000, 4000);
        if (r.segments.pop()) |seg| Io.Dir.cwd().deleteFile(r.io, seg.path) catch {};
    }

    fn unpause(r: *Rec) !void {
        if (r.pl) |*pl| if (pl.proc.poll()) r.dropIdleSegment();
        if (r.pl == null) try r.spawnSegment(wallUs());
        r.beginSegment();
    }

    /// Record until stopped.
    fn record(r: *Rec) !void {
        var last_s: u64 = 0;
        while (!r.stop_requested) {
            const ticked = try r.step(-1);
            if (r.stop_requested) break;
            if (r.pause_toggle) {
                r.pause_toggle = false;
                if (r.state == .recording) r.pause() else try r.unpause();
            }
            if (r.state == .recording) {
                const pl = &r.pl.?;
                if (ticked) pl.tick(stream_mod.nowNs());
                if (pl.broken or pl.proc.poll()) {
                    // ffmpeg died. ffmpeg creates its file only once every encoder has
                    // opened, so no file means the encoder failed on the first frame:
                    // another one may work. Otherwise keep what was recorded.
                    const seg_path = r.segments.items[r.segments.items.len - 1].path;
                    if (fileSize(seg_path) == null and r.segments.items.len == 1 and try r.retryEncoder()) {
                        r.beginSegment(); // the dead segment's time isn't in the recording
                        continue;
                    }
                    r.error_msg = "ffmpeg stopped unexpectedly";
                    break;
                }
                if (r.stream.err) |e| {
                    r.error_msg = switch (e) {
                        error.SizeChanged => "the monitor's mode changed",
                        else => "screen capture failed",
                    };
                    break;
                }
            }
            const secs: u64 = @intCast(@divTrunc(r.elapsedNs(), std.time.ns_per_s));
            if (secs != last_s) {
                last_s = secs;
                if (r.ind) |ind| ind.setElapsed(secs);
            }
            if (r.script.seconds != null) r.runScript();
        }
        if (r.state == .recording) r.endSegment() else r.dropIdleSegment();
        r.state = .finishing;
    }

    fn runScript(r: *Rec) void {
        const wall = @as(f64, @floatFromInt(stream_mod.nowNs() - r.rec_start_ns)) / 1e9;
        if (r.script.pause_at) |p| if (wall >= p and r.state == .recording) {
            r.script.pause_at = null;
            r.pause_toggle = true;
        };
        if (r.script.resume_at) |p| if (r.script.pause_at == null and wall >= p and r.state == .paused) {
            r.script.resume_at = null;
            r.pause_toggle = true;
        };
        if (wall >= r.script.seconds.?) r.stop_requested = true;
    }

    /// The niri key bound to `pict --record`, e.g. "Super+Alt+R".
    fn stopKey(r: *Rec) ?[]const u8 {
        const path = niriConfigPath(r.arena, r.env) orelse return null;
        const text = Io.Dir.cwd().readFileAlloc(r.io, path, r.arena, .limited(4 << 20)) catch return null;
        return binds.boundCombo(r.arena, text, &.{"--record"});
    }
};

pub fn run(init: std.process.Init, cfg: *const Config, o: cli.Options) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const env = init.environ_map;

    // One key starts and stops: if a recorder is running, stop it.
    const sock_path = try control.socketPath(arena, env);
    if (try control.send(arena, sock_path, "stop")) |_| return @backingInt(Outcome.recorded);
    var server = control.Server.listen(sock_path) catch |err| switch (err) {
        error.AlreadyRunning => {
            _ = control.send(arena, sock_path, "stop") catch null;
            return @backingInt(Outcome.recorded);
        },
        else => return err,
    };
    var server_open = true;
    defer if (server_open) server.deinit();

    // SIGINT/SIGTERM/SIGHUP stop cleanly, through a signalfd.
    var mask: c.sigset_t = undefined;
    _ = c.sigemptyset(&mask);
    _ = c.sigaddset(&mask, c.SIGINT);
    _ = c.sigaddset(&mask, c.SIGTERM);
    _ = c.sigaddset(&mask, c.SIGHUP);
    _ = c.sigprocmask(c.SIG_BLOCK, &mask, null);
    defer _ = c.sigprocmask(c.SIG_UNBLOCK, &mask, null);
    const sigfd = c.signalfd(-1, &mask, c.SFD_NONBLOCK | c.SFD_CLOEXEC);
    if (sigfd < 0) return error.SignalFdFailed;
    defer _ = c.close(sigfd);
    _ = c.signal(c.SIGPIPE, @ptrFromInt(1)); // SIG_IGN: a dead ffmpeg is an EPIPE

    const tfd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK);
    if (tfd < 0) return error.TimerFailed;
    defer _ = c.close(tfd);

    const st = try Settings.resolve(arena, cfg, o, env.get("HOME"));
    const cache_dir = try main.cacheDir(arena, env);
    Io.Dir.cwd().createDirPath(io, cache_dir) catch {};
    recoverOrphans(io, arena, cache_dir, st);

    var r: Rec = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .env = env,
        .st = st,
        .cache_dir = cache_dir,
        .server = &server,
        .sigfd = sigfd,
        .tfd = tfd,
        .log_path = try std.fmt.allocPrint(arena, "{s}/rec-{d}.log", .{ cache_dir, c.getpid() }),
    };
    if (env.get("PICT_TEST_RECORD")) |spec| r.script = TestScript.parse(spec);

    if (o.delay_s > 0) {
        const until = stream_mod.nowNs() + @as(i64, o.delay_s) * std.time.ns_per_s;
        while (!r.stop_requested) {
            const left = until - stream_mod.nowNs();
            if (left <= 0) break;
            var fds = [_]posix.pollfd{
                .{ .fd = server.fd, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = sigfd, .events = posix.POLL.IN, .revents = 0 },
            };
            _ = posix.poll(&fds, @intCast(@min(1000, @divTrunc(left, std.time.ns_per_ms) + 1))) catch {};
            r.pollControl();
        }
        if (r.stop_requested) return @backingInt(Outcome.cancelled);
    }

    var t = main.Timings.init(io, st.timings);
    const client = try Client.connect(gpa);
    defer client.deinit();
    if (client.outputs.items.len == 0) return error.NoOutputs;
    r.client = client;
    t.mark("connect");

    r.target = try r.select(o, &t) orelse return @backingInt(Outcome.cancelled);
    t.mark("select");
    if (r.target.rect.w < 16 or r.target.rect.h < 16) {
        _ = notify.sendOpts("Nothing recorded", "The area is too small to record.", .{ .icon = "media-record" });
        return @backingInt(Outcome.cancelled);
    }

    // Encoder: the configured one, else the cached or probed best; the rest are fallbacks.
    if (st.encoder) |e| {
        r.encoder = e;
    } else {
        r.encoder = ffmpeg.pick(io, arena, cache_dir, "/dev/dri/renderD128");
        var buf: [3]ffmpeg.Encoder = undefined;
        var past = false;
        for (ffmpeg.candidates(&buf)) |e| {
            if (past) try r.fallbacks.append(arena, e);
            if (e == r.encoder) past = true;
        }
    }
    r.rec_opts = .{
        .width = 0,
        .height = 0,
        .pix_fmt = "bgr0",
        .fps = st.fps,
        .encoder = r.encoder,
        .quality = st.quality,
        .audio = st.audio,
        .out = "",
    };
    t.mark("encoder");

    defer if (r.have_stream) r.stream.deinit();
    defer if (r.ind) |ind| ind.destroy();
    errdefer if (r.pl) |*pl| {
        _ = pl.finish(end_gap_ms);
    };

    try r.startStream();
    if (r.stop_requested) return @backingInt(Outcome.cancelled);
    t.mark("first frame");

    if (!try r.countdown()) {
        // Cancelled during the countdown: nothing was recorded.
        if (r.pl) |*pl| _ = pl.finish(end_gap_ms);
        r.pl = null;
        for (r.segments.items) |seg| Io.Dir.cwd().deleteFile(io, seg.path) catch {};
        Io.Dir.cwd().deleteFile(io, r.log_path) catch {};
        return @backingInt(Outcome.cancelled);
    }
    t.mark("countdown");

    r.record() catch |err| {
        r.error_msg = @errorName(err);
        if (r.state == .recording) r.endSegment();
    };
    t.mark("record");

    // Off the screen and out of the compositor before the slow part.
    if (r.ind) |ind| ind.destroy();
    r.ind = null;
    if (r.have_stream) r.stream.deinit();
    r.have_stream = false;
    server.deinit();
    server_open = false;
    _ = c.sigprocmask(c.SIG_UNBLOCK, &mask, null);

    return finish(&r, &t);
}

/// Turn the segments into the file the user gets, then tell them.
fn finish(r: *Rec, t: *main.Timings) !u8 {
    const io = r.io;
    const arena = r.arena;
    const st = r.st;
    const segs = r.segments.items;
    if (segs.len == 0) return @backingInt(Outcome.cancelled);
    const duration_s = @as(f64, @floatFromInt(r.recorded_ns)) / 1e9;

    var progress_id: u32 = 0;
    if (st.format != .mp4) {
        progress_id = notify.sendOpts(if (st.format == .gif) "Making the GIF\u{2026}" else "Making the WebM\u{2026}", "The recording will be saved in a moment.", .{ .icon = "media-record", .timeout_ms = 0 });
    }
    const t_fin = stream_mod.nowNs();
    const fin = finishSegments(io, arena, r.cache_dir, segs, st, r.encoder, st.audio.any(), null, r.log_path, duration_s) catch |err| {
        notify.close(progress_id);
        const body = if (r.error_msg) |m|
            try std.fmt.allocPrint(arena, "The recording stopped early ({s}) and nothing could be saved. Details: {s}", .{ m, r.log_path })
        else
            try std.fmt.allocPrint(arena, "{s}. The raw recording is in {s}.", .{ finishError(err), r.cache_dir });
        _ = notify.sendOpts("Recording not saved", body, .{ .icon = "dialog-error", .timeout_ms = 15000 });
        std.debug.print("pict: recording not saved: {s}; segments kept in {s} (log: {s})\n", .{ finishError(err), r.cache_dir, r.log_path });
        return @backingInt(Outcome.failed);
    };
    const fin_ms = @as(f64, @floatFromInt(stream_mod.nowNs() - t_fin)) / 1e6;
    t.mark("finish");
    notify.close(progress_id);
    const out = fin.path;
    if (fin.short) {
        std.debug.print("pict: the saved file is {d:.2} s long but {d:.2} s were recorded; segments kept in {s} (log: {s})\n", .{ fin.out_s, duration_s, r.cache_dir, r.log_path });
    } else if (r.env.get("PICT_DEBUG") != null) {
        std.debug.print("pict: ffmpeg log kept: {s}\n", .{r.log_path});
    } else if (r.error_msg == null) {
        Io.Dir.cwd().deleteFile(io, r.log_path) catch {};
    }

    const size = fileSize(out) orelse 0;
    if (st.copy) {
        clipboard.copyFile(out, r.env.get("PICT_DEBUG") != null) catch |err| std.log.warn("clipboard: {t}", .{err});
    }
    printStdout(io, "{s}\n", .{out});

    // Notification: duration, size, name; warnings when something went wrong.
    var body: std.ArrayList(u8) = .empty;
    try body.print(arena, "{s} \u{00b7} {s} \u{00b7} {s}", .{ fmtDuration(arena, duration_s), fmtSize(arena, size), std.fs.path.basename(out) });
    if (st.copy) try body.appendSlice(arena, "\nCopied to the clipboard.");
    const late_pct = if (r.stats.ticks > 0) @as(f64, @floatFromInt(r.stats.late)) * 100 / @as(f64, @floatFromInt(r.stats.ticks)) else 0;
    if (late_pct > 1) try body.print(arena, "\n{d:.1}% of frames were late (the encoder fell behind).", .{late_pct});
    if (st.format == .gif and size > 20 * 1024 * 1024) try body.appendSlice(arena, "\nLarge GIF: MP4 or WebM would be far smaller.");
    if (r.error_msg) |m| try body.print(arena, "\nStopped early: {s}.", .{m});
    if (fin.short) try body.print(arena, "\nThe file is shorter than what was recorded ({s} of {s}); the raw recording is kept in {s}.", .{ fmtDuration(arena, fin.out_s), fmtDuration(arena, duration_s), r.cache_dir });
    notify.sendOpenable(if (r.error_msg != null) "Recording saved (stopped early)" else "Recording saved", body.items, "media-record", out, 300);

    if (st.timings) {
        const s = r.stats;
        std.debug.print(
            \\pict record: {s}, {s}, {d:.1} s in {d} segment(s)
            \\  ticks {d}: wrote {d} new + {d} repeats; {d} new frames late ({d:.2}%)
            \\  write avg {d:.2} ms max {d:.2} ms; ffmpeg CPU {d:.1}% of a core
            \\  finish ({s}) {d:.0} ms, {s}
            \\
        , .{
            r.detail,                             r.encoder.ffName(),                            duration_s,
            segs.len,                             s.ticks,                                       s.new,
            s.repeats,                            s.late,                                        late_pct,
            avgMs(s.write_ns_total, s.written()), @as(f64, @floatFromInt(s.write_ns_max)) / 1e6, if (duration_s > 0) r.ff_cpu_s / duration_s * 100 else 0,
            @tagName(st.format),                  fin_ms,                                        fmtSize(arena, size),
        });
        t.report(@intCast(r.target.rect.w), @intCast(r.target.rect.h), @intCast(size), @tagName(st.format));
    }
    return @backingInt(if (r.error_msg != null) Outcome.failed else Outcome.recorded);
}

fn finishError(err: anyerror) []const u8 {
    return switch (err) {
        error.FinishFailed => "ffmpeg couldn't write the file",
        error.TooManyCollisions => "too many files with the same name",
        error.NoHome => "HOME is not set",
        else => @errorName(err),
    };
}

const Finished = struct {
    /// The file's absolute path.
    path: []const u8,
    /// Its length, as the finishing ffmpeg reported it.
    out_s: f64,
    /// Clearly shorter than `expected_s`: the segments were kept.
    short: bool,
};

/// Remux, concatenate or convert `segs` into a new file. `when`: time to name a new file
/// after (null: now). The segments are deleted unless the file comes out clearly shorter
/// than `expected_s`, which would mean something lost part of the recording.
fn finishSegments(io: Io, arena: Allocator, cache_dir: []const u8, segs: []const ffmpeg.Segment, st: Settings, enc: ffmpeg.Encoder, audio: bool, when: ?c.time_t, log_path: []const u8, expected_s: ?f64) !Finished {
    const ext = @tagName(st.format);
    var reserved = false;
    const out: []const u8 = if (st.out_path) |p| try absPath(arena, p) else blk: {
        reserved = true;
        break :blk try save.reserveNew(io, arena, .{ .dir = st.dir, .template = st.template }, ext, when);
    };
    errdefer if (reserved) Io.Dir.cwd().deleteFile(io, out) catch {};

    const list_path = try std.fmt.allocPrint(arena, "{s}/rec-{d}-concat.txt", .{ cache_dir, c.getpid() });
    {
        const f = try Io.Dir.cwd().createFile(io, list_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, try ffmpeg.concatList(arena, segs));
    }
    defer Io.Dir.cwd().deleteFile(io, list_path) catch {};

    const argv = try ffmpeg.finishArgs(arena, .{ .inputs = segs, .list_path = list_path, .out = out, .format = st.format, .encoder = enc, .audio = audio });
    var proc = try ffmpeg.Proc.spawn(arena, argv, .{ .progress = true }, log_path);
    const code = proc.wait(30 * 60 * 1000, 30 * 60 * 1000 + 5000);
    if (code != 0 or (fileSize(out) orelse 0) == 0) return error.FinishFailed;
    const out_s = @as(f64, @floatFromInt(proc.progress.out_time_us)) / 1e6;
    const short = if (expected_s) |e| isShort(out_s, e) else false;
    if (!short) for (segs) |seg| Io.Dir.cwd().deleteFile(io, seg.path) catch {};
    return .{ .path = out, .out_s = out_s, .short = short };
}

/// A finished file this much shorter than the recording lost something on the way. The
/// cuts themselves cost at most a frame per segment.
fn isShort(out_s: f64, expected_s: f64) bool {
    return out_s + @max(0.5, expected_s * 0.1) < expected_s;
}

test isShort {
    try std.testing.expect(!isShort(2.966, 3.0));
    try std.testing.expect(!isShort(2.724, 2.8));
    try std.testing.expect(!isShort(0.2, 0.6)); // too short to judge
    try std.testing.expect(isShort(0.299, 2.8));
    try std.testing.expect(isShort(50, 60));
    try std.testing.expect(!isShort(57, 60));
}

// ---------------------------------------------------------------------------
// Recovering recordings whose pict died

const Orphan = struct { pid: i32, n: u32, path: []const u8, enc: ffmpeg.Encoder };

/// Segments `rec-<pid>-<n>.<encoder>.mkv` whose pict is gone are turned into an MP4 in
/// the recordings directory, named after when they were recorded.
fn recoverOrphans(io: Io, arena: Allocator, cache_dir: []const u8, st_in: Settings) void {
    var list: std.ArrayList(Orphan) = .empty;
    const dir_z = arena.dupeSentinel(u8, cache_dir, 0) catch return;
    const d = c.opendir(dir_z.ptr) orelse return;
    defer _ = c.closedir(d);
    while (c.readdir(d)) |ent| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
        const o = parseSegmentName(name) orelse continue;
        if (o.pid == c.getpid()) continue;
        if (c.kill(o.pid, 0) == 0 or std.c._errno().* != @backingInt(posix.E.SRCH)) continue; // alive
        list.append(arena, .{ .pid = o.pid, .n = o.n, .enc = o.enc, .path = std.fmt.allocPrint(arena, "{s}/{s}", .{ cache_dir, name }) catch continue }) catch continue;
    }
    if (list.items.len == 0) return;
    std.mem.sort(Orphan, list.items, {}, struct {
        fn lt(_: void, a: Orphan, b: Orphan) bool {
            return if (a.pid != b.pid) a.pid < b.pid else a.n < b.n;
        }
    }.lt);

    var st = st_in;
    st.format = .mp4;
    st.out_path = null;
    var i: usize = 0;
    while (i < list.items.len) {
        var j = i;
        while (j < list.items.len and list.items[j].pid == list.items[i].pid) j += 1;
        const group = list.items[i..j];
        i = j;
        var paths: std.ArrayList(ffmpeg.Segment) = .empty;
        var total: u64 = 0;
        for (group) |g| {
            waitStable(g.path);
            total += fileSize(g.path) orelse 0;
            paths.append(arena, .{ .path = g.path }) catch return;
        }
        const log_path = std.fmt.allocPrint(arena, "{s}/rec-{d}.log", .{ cache_dir, group[0].pid }) catch return;
        const fin = finishSegments(io, arena, cache_dir, paths.items, st, group[0].enc, true, fileMtime(group[0].path), log_path, null) catch {
            // Nothing usable (killed before the first frame) is cleaned up quietly;
            // anything bigger is set aside so it isn't retried every time.
            for (paths.items) |seg| {
                const p = seg.path;
                if ((fileSize(p) orelse 0) < 64 * 1024) {
                    Io.Dir.cwd().deleteFile(io, p) catch {};
                } else {
                    const from = arena.dupeSentinel(u8, p, 0) catch continue;
                    const to = std.fmt.allocPrintSentinel(arena, "{s}.failed", .{p}, 0) catch continue;
                    _ = c.rename(from.ptr, to.ptr);
                }
            }
            if (total >= 64 * 1024) {
                _ = notify.sendOpts("pict couldn't recover a recording", cache_dir, .{ .icon = "dialog-error", .timeout_ms = 10000 });
            } else {
                Io.Dir.cwd().deleteFile(io, log_path) catch {};
            }
            continue;
        };
        Io.Dir.cwd().deleteFile(io, log_path) catch {};
        const out = fin.path;
        const body = std.fmt.allocPrint(arena, "pict stopped before saving it. It's in {s}", .{out}) catch out;
        notify.sendOpenable("Recovered an interrupted recording", body, "media-record", out, 300);
        std.debug.print("pict: recovered an interrupted recording: {s}\n", .{out});
    }
}

const SegmentName = struct { pid: i32, n: u32, enc: ffmpeg.Encoder };

fn parseSegmentName(name: []const u8) ?SegmentName {
    if (!std.mem.startsWith(u8, name, "rec-") or !std.mem.endsWith(u8, name, ".mkv")) return null;
    const core = name[4 .. name.len - 4]; // <pid>-<n>.<enc>
    const dot = std.mem.indexOfScalar(u8, core, '.') orelse return null;
    const dash = std.mem.indexOfScalar(u8, core[0..dot], '-') orelse return null;
    return .{
        .pid = std.fmt.parseInt(i32, core[0..dash], 10) catch return null,
        .n = std.fmt.parseInt(u32, core[dash + 1 .. dot], 10) catch return null,
        .enc = ffmpeg.Encoder.fromName(core[dot + 1 ..]) orelse return null,
    };
}

/// Give an ffmpeg that's still finishing the file (its pict was just killed) a moment.
fn waitStable(path: []const u8) void {
    var last = fileSize(path) orelse return;
    var tries: u32 = 0;
    while (tries < 10) : (tries += 1) {
        const m = fileMtime(path) orelse return;
        if (c.time(null) - m >= 2) return;
        ffmpeg.sleepMs(300);
        const now = fileSize(path) orelse return;
        if (now == last) return;
        last = now;
    }
}

// ---------------------------------------------------------------------------
// Helpers

fn fullTarget(out: *Client.Output, exact_scale: ?f64) Target {
    const size = Overlay.physicalSize(out);
    const lw: f64 = @floatFromInt(if (out.logical_w > 0) out.logical_w else @as(i32, @intCast(size[0])));
    return .{
        .output = out,
        .rect = .{ .x = 0, .y = 0, .w = @intCast(size[0]), .h = @intCast(size[1]) },
        .full = true,
        .scale = exact_scale orelse @as(f64, @floatFromInt(size[0])) / lw,
        .pw = size[0],
        .ph = size[1],
    };
}

/// An outpoint for a segment that stopped `t` seconds in: a quarter frame before the
/// frame-grid slot after the last frame to keep, so that frame stays, the one in that
/// slot goes, and the next segment (which concat starts at the outpoint) rounds to that
/// slot instead of colliding with the last kept frame.
fn gridOutpoint(t: f64, fps: u32) f64 {
    const f: f64 = @floatFromInt(fps);
    const keep = @max(1, @round(t * f));
    return (keep - 0.25) / f;
}

/// The output-local logical rect that covers the target, for capture_output_region.
fn logicalRegion(t: Target) stream_mod.Region {
    const s = t.scale;
    const r = t.rect;
    const x0: i32 = @intFromFloat(@floor(@as(f64, @floatFromInt(r.x)) / s));
    const y0: i32 = @intFromFloat(@floor(@as(f64, @floatFromInt(r.y)) / s));
    const x1: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(r.x2())) / s));
    const y1: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(r.y2())) / s));
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// Keep a crop inside a w×h buffer, with even sides (4:2:0 video needs them).
fn clampCrop(r: Rect, w: u32, h: u32) Rect {
    const bw: i32 = @intCast(w);
    const bh: i32 = @intCast(h);
    const x = std.math.clamp(r.x, 0, bw);
    const y = std.math.clamp(r.y, 0, bh);
    const cw = @min(r.w, bw - x);
    const ch = @min(r.h, bh - y);
    return .{ .x = x, .y = y, .w = cw & ~@as(i32, 1), .h = ch & ~@as(i32, 1) };
}

fn uprightDims(w: u32, h: u32, t: u3) [2]u32 {
    return switch (t) {
        1, 3, 5, 7 => .{ h, w },
        else => .{ w, h },
    };
}

/// ffmpeg filter that turns a frame in an output's hardware orientation upright
/// (the same mapping as Image.uprightFrom).
pub fn orientFilter(t: u3) []const u8 {
    return switch (t) {
        0 => "null",
        1 => "transpose=clock",
        2 => "hflip,vflip",
        3 => "transpose=cclock",
        4 => "hflip",
        5 => "transpose=cclock_flip",
        6 => "vflip",
        7 => "transpose=clock_flip",
    };
}

/// PICT_TEST_AUTOSELECT="OUTPUT:x,y,w,h" (physical px) for the live overlay.
fn testAutoselect(env: *const std.process.Environ.Map, client: *Client) ?Overlay.Auto {
    const spec = env.get("PICT_TEST_AUTOSELECT") orelse return null;
    const colon = std.mem.indexOfScalar(u8, spec, ':') orelse return null;
    const name = spec[0..colon];
    var it = std.mem.splitScalar(u8, spec[colon + 1 ..], ',');
    var v: [4]i32 = undefined;
    for (&v) |*x| x.* = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    for (client.outputs.items, 0..) |o, i| {
        if (o.name) |n| if (std.mem.eql(u8, n, name)) {
            return .{ .output = i, .rect = .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] } };
        };
    }
    return null;
}

fn niriConfigPath(arena: Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    if (env.get("NIRI_CONFIG")) |p| return p;
    if (env.get("XDG_CONFIG_HOME")) |x| if (x.len > 0) return std.fmt.allocPrint(arena, "{s}/niri/config.kdl", .{x}) catch null;
    const h = env.get("HOME") orelse return null;
    return std.fmt.allocPrint(arena, "{s}/.config/niri/config.kdl", .{h}) catch null;
}

fn wallUs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_REALTIME, &ts);
    return @as(i64, ts.tv_sec) * std.time.us_per_s + @divTrunc(ts.tv_nsec, 1000);
}

fn absPath(arena: Allocator, p: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(p)) return p;
    var buf: [4096]u8 = undefined;
    const cwd = c.getcwd(&buf, buf.len) orelse return p;
    return std.fs.path.join(arena, &.{ std.mem.span(cwd), p });
}

fn fileSize(path: []const u8) ?u64 {
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var sb: c.struct_stat = undefined;
    if (c.stat(@ptrCast(&buf), &sb) != 0) return null;
    return @intCast(sb.st_size);
}

fn fileMtime(path: []const u8) ?c.time_t {
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var sb: c.struct_stat = undefined;
    if (c.stat(@ptrCast(&buf), &sb) != 0) return null;
    return sb.st_mtim.tv_sec;
}

fn fmtDuration(arena: Allocator, s: f64) []const u8 {
    const t: u64 = @intFromFloat(@max(0, @round(s)));
    if (t >= 3600) return std.fmt.allocPrint(arena, "{d}:{d:0>2}:{d:0>2}", .{ t / 3600, (t / 60) % 60, t % 60 }) catch "";
    return std.fmt.allocPrint(arena, "{d}:{d:0>2}", .{ t / 60, t % 60 }) catch "";
}

fn fmtSize(arena: Allocator, n: u64) []const u8 {
    const f: f64 = @floatFromInt(n);
    if (n >= 1024 * 1024 * 1024) return std.fmt.allocPrint(arena, "{d:.1} GB", .{f / (1024 * 1024 * 1024)}) catch "";
    if (n >= 1024 * 1024) return std.fmt.allocPrint(arena, "{d:.1} MB", .{f / (1024 * 1024)}) catch "";
    return std.fmt.allocPrint(arena, "{d} KB", .{n / 1024}) catch "";
}

fn avgMs(total: u64, n: u64) f64 {
    if (n == 0) return 0;
    return @as(f64, @floatFromInt(total)) / @as(f64, @floatFromInt(n)) / 1e6;
}

fn printStdout(io: Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w = Io.File.stdout().writer(io, &buf);
    w.interface.print(fmt, args) catch return;
    w.interface.flush() catch {};
}

// ---- tests ----

test "segment names round-trip" {
    const n = parseSegmentName("rec-4242-3.h264_nvenc.mkv").?;
    try std.testing.expectEqual(@as(i32, 4242), n.pid);
    try std.testing.expectEqual(@as(u32, 3), n.n);
    try std.testing.expectEqual(ffmpeg.Encoder.nvenc, n.enc);
    try std.testing.expectEqual(ffmpeg.Encoder.vaapi, parseSegmentName("rec-1-0.vaapi.mkv").?.enc);
    try std.testing.expect(parseSegmentName("rec-1.log") == null);
    try std.testing.expect(parseSegmentName("rec-x-0.x264.mkv") == null);
}

test "logical region covers a fractional-scale rect" {
    const t: Target = .{ .output = undefined, .rect = .{ .x = 301, .y = 150, .w = 600, .h = 451 }, .full = false, .scale = 1.5, .pw = 3840, .ph = 2160 };
    const r = logicalRegion(t);
    try std.testing.expectEqual(stream_mod.Region{ .x = 200, .y = 100, .w = 401, .h = 301 }, r);
}

test "crops stay inside the buffer with even sides" {
    try std.testing.expectEqual(Rect{ .x = 1, .y = 0, .w = 600, .h = 450 }, clampCrop(.{ .x = 1, .y = 0, .w = 601, .h = 451 }, 602, 452));
    try std.testing.expectEqual(Rect{ .x = 10, .y = 10, .w = 6, .h = 4 }, clampCrop(.{ .x = 10, .y = 10, .w = 100, .h = 100 }, 17, 15));
}

test "outpoints sit just before a frame slot" {
    try std.testing.expectApproxEqAbs(@as(f64, (61 - 0.25) / 30.0), gridOutpoint(2.0335, 30), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75 / 30.0), gridOutpoint(0.001, 30), 1e-9);
}

test "test script parsing" {
    const t = TestScript.parse("seconds=3,pause=1-2.5");
    try std.testing.expectEqual(@as(f64, 3), t.seconds.?);
    try std.testing.expectEqual(@as(f64, 1), t.pause_at.?);
    try std.testing.expectEqual(@as(f64, 2.5), t.resume_at.?);
}
