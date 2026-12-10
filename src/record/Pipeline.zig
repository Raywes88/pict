//! One recording segment's data path: screencopy stream → frame writer → ffmpeg.
//!
//! The owner runs the event loop and calls `tick` on every frame-rate tick and `pump`
//! when the video pipe is writable. A tick writes the newest captured frame if it's new;
//! an unchanged screen is written only as a 1 s heartbeat, because ffmpeg stamps frames
//! with the wall clock and its `fps` filter holds each one until the next. The heartbeat
//! keeps the file growing (crash safety). With audio every tick writes (`heartbeat_ns`
//! 0), so the video input never lags the live audio ones.

const Pipeline = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const posix = std.posix;

const stream_mod = @import("stream.zig");
const Stream = stream_mod.Stream;
const Writer = @import("writer.zig").Writer;
const ffmpeg = @import("ffmpeg.zig");
const Rect = @import("../geom.zig").Rect;

stream: *Stream,
writer: Writer,
proc: ffmpeg.Proc,
/// Rect within each screencopy buffer that is the video.
crop: Rect,
writing: ?usize = null,
last_seq: u64 = 0,
last_write_ns: i64 = 0,
/// Monotonic ns of the segment's first write.
first_write_ns: i64 = 0,
heartbeat_ns: i64 = std.time.ns_per_s,
stats: Stats = .{},
/// ffmpeg's pipe broke or the write failed: the segment is over.
broken: bool = false,
/// Print every write (PICT_DEBUG).
debug: bool = false,

pub const Stats = struct {
    ticks: u64 = 0,
    /// Frames written: new ones and heartbeat repeats.
    new: u64 = 0,
    repeats: u64 = 0,
    /// New frames that had to wait a tick or more because ffmpeg wasn't reading.
    late: u64 = 0,
    /// Captures still in flight when a tick came (on an idle screen: waiting for damage).
    in_flight: u64 = 0,
    write_ns_total: u64 = 0,
    write_ns_max: u64 = 0,

    pub fn written(s: Stats) u64 {
        return s.new + s.repeats;
    }
};

pub fn init(stream: *Stream, proc: ffmpeg.Proc, crop: Rect) Pipeline {
    return .{ .stream = stream, .writer = Writer.init(proc.video_fd), .proc = proc, .crop = crop };
}

/// A frame-rate tick: write the newest frame if due, then ask for the next one.
pub fn tick(p: *Pipeline, now: i64) void {
    p.stats.ticks += 1;
    if (p.stream.inFlight()) p.stats.in_flight += 1;
    if (p.stream.newest) |i| {
        const is_new = p.stream.slot(i).seq != p.last_seq;
        // The first frame goes out twice: ffmpeg's `fps` filter passes a frame on only
        // once the next one arrives, and the encoder opens on the first frame it gets. So
        // the repeat opens it now rather than at the first heartbeat, a second later on an
        // idle screen (an encoder that can't open is then found at once).
        const prime = p.stats.written() == 1;
        if (is_new or prime or now - p.last_write_ns >= p.heartbeat_ns) {
            if (p.writer.busy()) {
                if (is_new) p.stats.late += 1;
            } else {
                p.beginWrite(now, is_new);
            }
        }
    }
    p.stream.request(p.writer.consumed());
}

fn beginWrite(p: *Pipeline, now: i64, is_new: bool) void {
    const i = p.stream.takeNewest() orelse return;
    const sl = p.stream.slot(i);
    p.last_seq = sl.seq;
    if (is_new) p.stats.new += 1 else p.stats.repeats += 1;
    const b = sl.buffer.?;
    p.writer.begin(.{ .data = b.data, .stride = b.stride, .height = b.height, .crop = p.crop, .y_invert = sl.y_invert }, now);
    p.writing = i;
    if (p.first_write_ns == 0) p.first_write_ns = now;
    p.last_write_ns = now;
    p.pump(now);
}

/// Continue the current write (call when the pipe is writable).
pub fn pump(p: *Pipeline, now: i64) void {
    if (!p.writer.busy() or p.broken) return;
    const done = p.writer.pump() catch {
        p.broken = true;
        p.releaseWriting();
        return;
    };
    if (!done) return;
    _ = now;
    const dt: u64 = @intCast(@max(0, stream_mod.nowNs() - p.writer.started_ns));
    p.stats.write_ns_total += dt;
    p.stats.write_ns_max = @max(p.stats.write_ns_max, dt);
    if (p.debug and p.heartbeat_ns > 0) std.debug.print("write: start {d} done {d} ({d:.2} ms)\n", .{ @divTrunc(p.writer.started_ns, 1000), @divTrunc(stream_mod.nowNs(), 1000), @as(f64, @floatFromInt(dt)) / 1e6 });
    p.releaseWriting();
}

fn releaseWriting(p: *Pipeline) void {
    if (p.writing) |i| {
        p.stream.slot(i).pipe_end = p.writer.total;
        p.stream.release(i);
    }
    p.writing = null;
    p.writer.job = null;
}

/// Poll entries for the owner's loop: the video pipe (while writing) and `-progress`.
pub fn pollFds(p: *const Pipeline, out: []posix.pollfd) usize {
    var n: usize = 0;
    if (p.writer.busy() and !p.broken) {
        out[n] = .{ .fd = p.writer.fd, .events = posix.POLL.OUT, .revents = 0 };
        n += 1;
    }
    if (p.proc.progress_fd >= 0) {
        out[n] = .{ .fd = p.proc.progress_fd, .events = posix.POLL.IN, .revents = 0 };
        n += 1;
    }
    return n;
}

/// After poll: pump the pipe and read progress.
pub fn service(p: *Pipeline, now: i64) void {
    p.pump(now);
    p.proc.readProgress();
}

/// End the segment: finish the frame in progress, then write the newest frame twice,
/// `gap_ms` apart, so the video lasts until now. (ffmpeg guesses a frame's duration from
/// the gap before it, so a lone final frame after an idle stretch would be held for that
/// whole stretch; a short gap makes the last frame end almost at once.) Closes the pipe
/// and waits for ffmpeg; returns its exit code.
pub fn finish(p: *Pipeline, gap_ms: u32) u8 {
    if (!p.broken) {
        if (p.writer.drain(3000) catch false) {
            p.releaseWriting();
            for (0..2) |k| {
                if (k == 1) ffmpeg.sleepMs(gap_ms);
                if (p.stream.newest == null) break;
                p.beginWrite(stream_mod.nowNs(), false);
                if (!(p.writer.drain(3000) catch false)) break;
                if (p.debug) std.debug.print("final write: start {d} done {d}\n", .{ @divTrunc(p.writer.started_ns, 1000), @divTrunc(stream_mod.nowNs(), 1000) });
                p.releaseWriting();
            }
        }
        p.releaseWriting();
    }
    p.proc.closeVideo();
    p.writer.fd = -1;
    return p.proc.wait(10_000, 15_000);
}
