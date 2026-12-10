//! Writes raw frames to ffmpeg's video pipe without ever blocking the event loop.
//!
//! The pipe is non-blocking; `pump` is called whenever it's writable and sends as many
//! rows as fit, straight out of the screencopy buffer (cropped and, for y-inverted
//! frames, bottom row first). `vmsplice` hands ffmpeg the buffer's pages instead of
//! copying them into the pipe, which took a quarter of a core on xarl at 1080p30. The
//! catch: a page stays in the pipe until ffmpeg reads it, so a buffer may not be
//! reused before `consumed()` passes the `total` recorded when its frame was written.

const std = @import("std");
const c = @import("c");
const Rect = @import("../geom.zig").Rect;

pub const Job = struct {
    data: []const u8,
    stride: u32,
    /// Buffer height in rows.
    height: u32,
    /// Crop in the upright image, in pixels (for a y-inverted buffer, row 0 of the
    /// upright image is the buffer's last row).
    crop: Rect,
    y_invert: bool,
};

pub const Writer = struct {
    fd: c_int,
    job: ?Job = null,
    row: u32 = 0,
    /// Bytes of `row` already written.
    off: usize = 0,
    /// Monotonic ns when the current job started, for stats.
    started_ns: i64 = 0,
    /// Bytes handed to the pipe so far.
    total: u64 = 0,
    /// vmsplice works on this kernel and pipe (falls back to writev once if not).
    splice: bool = true,

    pub const Error = error{ BrokenPipe, WriteFailed };

    /// Make `fd` non-blocking and as large as the system allows (1 MiB by default).
    pub fn init(fd: c_int) Writer {
        const fl = c.fcntl(fd, c.F_GETFL);
        if (fl >= 0) _ = c.fcntl(fd, c.F_SETFL, fl | c.O_NONBLOCK);
        _ = c.fcntl(fd, c.F_SETPIPE_SZ, @as(c_int, 1 << 20));
        return .{ .fd = fd };
    }

    pub fn busy(w: *const Writer) bool {
        return w.job != null;
    }

    pub fn begin(w: *Writer, job: Job, now_ns: i64) void {
        std.debug.assert(w.job == null);
        w.job = job;
        w.row = 0;
        w.off = 0;
        w.started_ns = now_ns;
    }

    /// Write until the pipe is full or the frame is done. Returns true when the frame
    /// has been written completely.
    pub fn pump(w: *Writer) Error!bool {
        const job = w.job orelse return true;
        const h: u32 = @intCast(job.crop.h);
        const row_bytes: usize = @as(usize, @intCast(job.crop.w)) * 4;
        while (w.row < h) {
            var iov: [64]c.struct_iovec = undefined;
            var n: usize = 0;
            var r = w.row;
            var off = w.off;
            while (r < h and n < iov.len) : ({
                r += 1;
                off = 0;
            }) {
                const up_row = @as(u32, @intCast(job.crop.y)) + r;
                const src_row = if (job.y_invert) job.height - 1 - up_row else up_row;
                const start = @as(usize, src_row) * job.stride + @as(usize, @intCast(job.crop.x)) * 4 + off;
                iov[n] = .{ .iov_base = @constCast(job.data[start..].ptr), .iov_len = row_bytes - off };
                n += 1;
            }
            const rc = if (w.splice)
                c.vmsplice(w.fd, &iov, n, c.SPLICE_F_NONBLOCK)
            else
                c.writev(w.fd, &iov, @intCast(n));
            if (rc < 0) {
                const e = std.c._errno().*;
                if (e == @backingInt(std.posix.E.AGAIN)) return false;
                if (e == @backingInt(std.posix.E.INTR)) continue;
                if (e == @backingInt(std.posix.E.PIPE)) return error.BrokenPipe;
                if (w.splice and (e == @backingInt(std.posix.E.NOSYS) or e == @backingInt(std.posix.E.INVAL))) {
                    w.splice = false;
                    continue;
                }
                return error.WriteFailed;
            }
            w.total += @intCast(rc);
            // Advance by the bytes written.
            var left: usize = @intCast(rc);
            while (left > 0) {
                const rem = row_bytes - w.off;
                if (left >= rem) {
                    left -= rem;
                    w.row += 1;
                    w.off = 0;
                } else {
                    w.off += left;
                    left = 0;
                }
            }
        }
        w.job = null;
        return true;
    }

    /// Bytes ffmpeg has read out of the pipe so far.
    pub fn consumed(w: *const Writer) u64 {
        if (w.fd < 0) return w.total;
        var pending: c_int = 0;
        if (c.ioctl(w.fd, c.FIONREAD, &pending) != 0) return 0; // unknown: assume nothing read
        return w.total -| @as(u64, @intCast(@max(0, pending)));
    }

    /// Finish the current frame, waiting for the pipe for at most `timeout_ms`.
    pub fn drain(w: *Writer, timeout_ms: i32) Error!bool {
        var waited: i32 = 0;
        while (w.job != null) {
            if (try w.pump()) return true;
            if (waited >= timeout_ms) return false;
            var pfd = [_]std.posix.pollfd{.{ .fd = w.fd, .events = std.posix.POLL.OUT, .revents = 0 }};
            _ = std.posix.poll(&pfd, 50) catch {};
            waited += 50;
        }
        return true;
    }
};
