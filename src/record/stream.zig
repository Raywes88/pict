//! Streaming wlr-screencopy of one output, or a region of it, into a small ring of wl_shm
//! buffers. At most one capture is in flight. The recorder calls `request` once per tick,
//! so the compositor is never asked for more frames than the target frame rate, and with
//! `copy_with_damage` an idle screen costs no copies at all.
//!
//! Slots cycle free → capturing → ready → (writing → ready|free). The newest ready slot
//! is what the next tick writes; it stays ready after a write so an idle screen can
//! repeat it, and a newer frame frees it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const c = @import("c");

const Client = @import("../wl/Client.zig");
const shm = @import("../wl/shm.zig");

pub const ring_len = 4;

/// Output-local logical rect, as `capture_output_region` takes it.
pub const Region = struct { x: i32, y: i32, w: i32, h: i32 };

pub const Slot = struct {
    buffer: ?*shm.Buffer = null,
    state: State = .free,
    y_invert: bool = false,
    seq: u64 = 0,
    /// Monotonic ns when the compositor reported the frame ready.
    ready_ns: i64 = 0,
    /// Writer.total after this buffer was last written. The writer vmsplices, so the
    /// compositor may not copy into the buffer again until ffmpeg has read that far.
    pipe_end: u64 = 0,

    pub const State = enum { free, capturing, ready, writing };
};

pub const Stats = struct {
    requests: u64 = 0,
    frames: u64 = 0,
    failures: u64 = 0,
    /// Requests skipped because every slot was busy.
    no_slot: u64 = 0,
    /// Request → ready, summed and worst case (includes waiting for damage).
    latency_ns_total: u64 = 0,
    latency_ns_max: u64 = 0,
};

pub const Error = error{ NoScreencopy, NoShm, UnsupportedFormat, SizeChanged, CaptureFailing, OutOfMemory };

pub const Stream = struct {
    gpa: Allocator,
    client: *Client,
    output: *Client.Output,
    /// Null captures the whole output.
    region: ?Region,
    cursor: bool,
    with_damage: bool,

    slots: [ring_len]Slot = @splat(.{}),
    proxy: ?*zwlr.ScreencopyFrameV1 = null,
    cur: ?usize = null,
    requested_ns: i64 = 0,
    offer: ?Offer = null,
    /// Size and format of the buffers in the ring, fixed by the first frame.
    shape: ?Offer = null,
    newest: ?usize = null,
    seq: u64 = 0,
    fail_streak: u32 = 0,
    /// The next capture copies at once, even with nothing damaged.
    force_full: bool = false,
    stats: Stats = .{},
    /// A fatal problem; the recorder stops when it sees one.
    err: ?Error = null,

    pub const Offer = struct { format: wl.Shm.Format, width: u32, height: u32, stride: u32 };

    pub fn init(gpa: Allocator, client: *Client, output: *Client.Output, region: ?Region, cursor: bool, with_damage: bool) Error!Stream {
        if (client.screencopy == null) return error.NoScreencopy;
        if (client.shm == null) return error.NoShm;
        return .{ .gpa = gpa, .client = client, .output = output, .region = region, .cursor = cursor, .with_damage = with_damage };
    }

    pub fn deinit(s: *Stream) void {
        if (s.proxy) |p| p.destroy();
        s.proxy = null;
        for (&s.slots) |*sl| {
            if (sl.buffer) |b| b.destroy(s.gpa);
            sl.* = .{};
        }
    }

    /// Whether a capture is waiting on the compositor (for copy_with_damage, on damage).
    pub fn inFlight(s: *const Stream) bool {
        return s.proxy != null;
    }

    /// Ask for the next frame unless one is already in flight. `consumed` is how far
    /// ffmpeg has read the video pipe (Writer.consumed).
    pub fn request(s: *Stream, consumed: u64) void {
        if (s.proxy != null or s.err != null) return;
        const idx = for (s.slots, 0..) |sl, i| {
            if (sl.state == .free and sl.pipe_end <= consumed) break i;
        } else {
            s.stats.no_slot += 1;
            return;
        };
        const mgr = s.client.screencopy.?;
        const cursor: i32 = @intFromBool(s.cursor);
        const p = if (s.region) |r|
            mgr.captureOutputRegion(cursor, s.output.wl_output, r.x, r.y, r.w, r.h) catch {
                s.err = error.OutOfMemory;
                return;
            }
        else
            mgr.captureOutput(cursor, s.output.wl_output) catch {
                s.err = error.OutOfMemory;
                return;
            };
        p.setListener(*Stream, listener, s);
        s.proxy = p;
        s.cur = idx;
        s.offer = null;
        s.slots[idx].state = .capturing;
        s.requested_ns = nowNs();
        s.stats.requests += 1;
    }

    /// Forget every captured frame and any capture in flight (they may show something
    /// that's gone, like the countdown). The next capture copies at once.
    pub fn discard(s: *Stream) void {
        if (s.proxy != null) s.abandon();
        for (&s.slots) |*sl| {
            if (sl.state == .ready) sl.state = .free;
        }
        s.newest = null;
        s.force_full = true;
    }

    /// A new video pipe starts (a new segment): forget the old one's read positions.
    pub fn resetPipe(s: *Stream) void {
        for (&s.slots) |*sl| {
            sl.pipe_end = 0;
            if (sl.state == .writing) sl.state = if (s.newest) |n| (if (n == s.slotIndex(sl)) .ready else .free) else .free;
        }
    }

    fn slotIndex(s: *const Stream, sl: *const Slot) usize {
        return (@intFromPtr(sl) - @intFromPtr(&s.slots[0])) / @sizeOf(Slot);
    }

    /// The newest frame, marked as being written. Null before the first frame.
    pub fn takeNewest(s: *Stream) ?usize {
        const i = s.newest orelse return null;
        if (s.slots[i].state != .ready) return null;
        s.slots[i].state = .writing;
        return i;
    }

    /// The writer is done with slot `i`.
    pub fn release(s: *Stream, i: usize) void {
        s.slots[i].state = if (s.newest == i) .ready else .free;
    }

    pub fn slot(s: *Stream, i: usize) *Slot {
        return &s.slots[i];
    }

    /// ffmpeg's name for the ring's pixel format (alpha ignored).
    pub fn pixFmt(s: *const Stream) []const u8 {
        const f = (s.shape orelse return "bgr0").format;
        return switch (f) {
            .xbgr8888, .abgr8888 => "rgb0",
            else => "bgr0",
        };
    }

    fn startCopy(s: *Stream) void {
        const idx = s.cur orelse return;
        const offer = s.offer orelse return s.fail();
        if (s.shape) |shape| {
            if (shape.width != offer.width or shape.height != offer.height or shape.format != offer.format) {
                s.err = error.SizeChanged;
                return s.abandon();
            }
        } else {
            s.shape = offer;
        }
        const sl = &s.slots[idx];
        if (sl.buffer == null) {
            sl.buffer = shm.Buffer.create(s.gpa, s.client.shm.?, offer.width, offer.height, offer.stride, offer.format) catch {
                s.err = error.OutOfMemory;
                return s.abandon();
            };
        }
        const p = s.proxy.?;
        if (s.with_damage and !s.force_full and p.getVersion() >= 2) p.copyWithDamage(sl.buffer.?.wl_buffer) else p.copy(sl.buffer.?.wl_buffer);
        s.force_full = false;
    }

    fn onReady(s: *Stream) void {
        const idx = s.cur.?;
        const now = nowNs();
        s.seq += 1;
        const sl = &s.slots[idx];
        sl.state = .ready;
        sl.seq = s.seq;
        sl.ready_ns = now;
        if (s.newest) |old| {
            if (old != idx and s.slots[old].state == .ready) s.slots[old].state = .free;
        }
        s.newest = idx;
        const lat: u64 = @intCast(@max(0, now - s.requested_ns));
        s.stats.latency_ns_total += lat;
        s.stats.latency_ns_max = @max(s.stats.latency_ns_max, lat);
        s.stats.frames += 1;
        s.fail_streak = 0;
        s.finishProxy();
    }

    fn fail(s: *Stream) void {
        s.stats.failures += 1;
        s.fail_streak += 1;
        if (s.fail_streak >= 10) s.err = error.CaptureFailing;
        s.abandon();
    }

    /// Drop the in-flight capture and free its slot.
    fn abandon(s: *Stream) void {
        if (s.cur) |i| s.slots[i].state = .free;
        s.finishProxy();
    }

    fn finishProxy(s: *Stream) void {
        if (s.proxy) |p| p.destroy();
        s.proxy = null;
        s.cur = null;
    }
};

fn supported(fmt: wl.Shm.Format) bool {
    return switch (fmt) {
        .xrgb8888, .argb8888, .xbgr8888, .abgr8888 => true,
        else => false,
    };
}

fn listener(proxy: *zwlr.ScreencopyFrameV1, event: zwlr.ScreencopyFrameV1.Event, s: *Stream) void {
    switch (event) {
        .buffer => |b| {
            const better = if (s.offer) |cur| (b.format == .xrgb8888 or b.format == .argb8888) and
                !(cur.format == .xrgb8888 or cur.format == .argb8888) else true;
            if (supported(b.format) and better) {
                s.offer = .{ .format = b.format, .width = b.width, .height = b.height, .stride = b.stride };
            }
            if (proxy.getVersion() < 3) s.startCopy();
        },
        .linux_dmabuf, .damage => {},
        .buffer_done => s.startCopy(),
        .flags => |fl| if (s.cur) |i| {
            s.slots[i].y_invert = fl.flags.y_invert;
        },
        .ready => s.onReady(),
        .failed => s.fail(),
    }
}

pub fn nowNs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * std.time.ns_per_s + ts.tv_nsec;
}
