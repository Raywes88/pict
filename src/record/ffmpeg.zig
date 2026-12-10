//! ffmpeg as the encoder: argv construction, encoder auto-selection, and the child
//! process (video on pipe:3, `-progress` on pipe:4, stderr to a log file).
//!
//! pict writes raw frames only when the screen changed (plus a 1 s heartbeat); ffmpeg
//! stamps each with the wall clock as it reads it (`-use_wallclock_as_timestamps`), the
//! same clock its PulseAudio input uses, and the `fps` filter turns that into a constant
//! frame rate. A frame pict couldn't write in time is therefore a held frame in the file,
//! never a shift of the timeline.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const c = @import("c");

pub const Encoder = enum {
    nvenc,
    vaapi,
    x264,

    pub fn ffName(e: Encoder) []const u8 {
        return switch (e) {
            .nvenc => "h264_nvenc",
            .vaapi => "h264_vaapi",
            .x264 => "libx264",
        };
    }

    pub fn fromName(s: []const u8) ?Encoder {
        if (std.mem.eql(u8, s, "nvenc") or std.mem.eql(u8, s, "h264_nvenc")) return .nvenc;
        if (std.mem.eql(u8, s, "vaapi") or std.mem.eql(u8, s, "h264_vaapi")) return .vaapi;
        if (std.mem.eql(u8, s, "x264") or std.mem.eql(u8, s, "libx264")) return .x264;
        return null;
    }
};

pub const Audio = struct {
    system: bool = false,
    mic: bool = false,

    pub fn any(a: Audio) bool {
        return a.system or a.mic;
    }

    /// "none", "system", "mic", "both", or a comma list like "system,mic".
    pub fn parse(s: []const u8) ?Audio {
        if (std.mem.eql(u8, s, "none")) return .{};
        if (std.mem.eql(u8, s, "both")) return .{ .system = true, .mic = true };
        var a: Audio = .{};
        var it = std.mem.splitScalar(u8, s, ',');
        while (it.next()) |part| {
            const p = std.mem.trim(u8, part, " ");
            if (std.mem.eql(u8, p, "system")) a.system = true else if (std.mem.eql(u8, p, "mic")) a.mic = true else return null;
        }
        return if (a.any()) a else null;
    }

    pub fn name(a: Audio) []const u8 {
        if (a.system and a.mic) return "both";
        if (a.system) return "system";
        if (a.mic) return "mic";
        return "none";
    }
};

/// One recording pass: raw frames in, an MKV segment out.
pub const RecordOpts = struct {
    width: u32,
    height: u32,
    pix_fmt: []const u8,
    fps: u32,
    encoder: Encoder,
    /// CQ (nvenc), QP (vaapi) or CRF (x264).
    quality: u8,
    audio: Audio = .{},
    /// Filters applied first: the `transpose`/`hflip`/`vflip` that makes a rotated
    /// output upright, and a `crop` when pict can't crop while writing.
    orient: ?[]const u8 = null,
    /// Wall-clock µs the segment's timestamps are measured from (with audio).
    t0_us: i64 = 0,
    /// Seconds to shift video against audio (negative: video earlier).
    av_offset: f64 = 0,
    vaapi_device: []const u8 = "/dev/dri/renderD128",
    /// Output: "-" style null sink for benchmarks, else a path.
    out: []const u8,
    null_sink: bool = false,
};

pub fn recordArgs(arena: Allocator, o: RecordOpts) ![]const []const u8 {
    var a: std.ArrayList([]const u8) = .empty;
    const add = struct {
        fn f(list: *std.ArrayList([]const u8), al: Allocator, items: []const []const u8) !void {
            try list.appendSlice(al, items);
        }
    }.f;
    try add(&a, arena, &.{ "ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "warning", "-nostats", "-progress", "pipe:4", "-stats_period", "0.5" });
    switch (o.encoder) {
        .vaapi => try add(&a, arena, &.{ "-vaapi_device", o.vaapi_device }),
        // Creating the CUDA context up front, while the countdown runs, cuts the stall
        // when the first frame opens NVENC from ~450 ms to ~100 ms (measured on kotov).
        .nvenc => try add(&a, arena, &.{ "-init_hw_device", "cuda=cu" }),
        .x264 => {},
    }

    const audio = o.audio.any();
    // Video: raw frames on fd 3, stamped with the wall clock on arrival. The 1 kHz time
    // base keeps two frames that arrive close together from sharing a timestamp.
    try add(&a, arena, &.{
        "-f",                           "rawvideo",
        "-pixel_format",                o.pix_fmt,
        "-video_size",                  try std.fmt.allocPrint(arena, "{d}x{d}", .{ o.width, o.height }),
        "-framerate",                   "1000",
        "-use_wallclock_as_timestamps", "1",
    });
    if (audio) try add(&a, arena, &.{ "-itsoffset", try secs(arena, o.av_offset - usToS(o.t0_us)) });
    try add(&a, arena, &.{ "-i", "pipe:3" });

    var n_audio: u32 = 0;
    if (o.audio.system) {
        try add(&a, arena, &.{ "-f", "pulse", "-itsoffset", try secs(arena, -usToS(o.t0_us)), "-name", "pict", "-stream_name", "pict-system", "-i", "@DEFAULT_MONITOR@" });
        n_audio += 1;
    }
    if (o.audio.mic) {
        try add(&a, arena, &.{ "-f", "pulse", "-itsoffset", try secs(arena, -usToS(o.t0_us)), "-name", "pict", "-stream_name", "pict-mic", "-i", "@DEFAULT_SOURCE@" });
        n_audio += 1;
    }

    try add(&a, arena, &.{ "-map", "0:v" });
    // The audio devices open when ffmpeg starts, during the countdown; atrim drops what
    // they hear before the segment's first frame (timestamps below 0).
    if (n_audio == 2) {
        try add(&a, arena, &.{ "-filter_complex", "[1:a]atrim=start=0[a1];[2:a]atrim=start=0[a2];[a1][a2]amix=inputs=2:duration=longest:normalize=0[aout]", "-map", "[aout]" });
    } else if (n_audio == 1) {
        try add(&a, arena, &.{ "-map", "1:a", "-af", "atrim=start=0" });
    }

    // Video filters: orientation, colour conversion where the encoder needs it, then
    // `fps`, which resamples by timestamp alone, holding each frame for as long as it was
    // on screen. (`-fps_mode cfr` trusts the decoder's duration guess, which is the gap
    // *before* a frame, and stretches idle stretches; measured.) Last, so a held frame is
    // a reference to an already converted one, not another upload.
    var vf: std.ArrayList(u8) = .empty;
    if (o.orient) |t| try vf.appendSlice(arena, t);
    const csc = switch (o.encoder) {
        // NVENC converts BGRX itself, on the GPU (BT.601, limited range; see matrixFor).
        .nvenc => "",
        // The UHD 620 converts on the GPU too: a quarter of swscale's CPU time on xarl.
        .vaapi => "hwupload,scale_vaapi=format=nv12:out_color_matrix=bt709:out_range=tv",
        .x264 => "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p",
    };
    if (csc.len > 0) {
        if (vf.items.len > 0) try vf.append(arena, ',');
        try vf.appendSlice(arena, csc);
    }
    if (vf.items.len > 0) try vf.append(arena, ',');
    try vf.print(arena, "fps={d}", .{o.fps});
    try add(&a, arena, &.{ "-vf", vf.items, "-fps_mode", "passthrough" });

    // No B-frames: decode order is display order, so `outpoint` (which cuts by DTS) can
    // trim each segment to the exact stop time when finishing.
    const gop = try std.fmt.allocPrint(arena, "{d}", .{o.fps * 2});
    const q = try std.fmt.allocPrint(arena, "{d}", .{o.quality});
    switch (o.encoder) {
        // NVENC tags RGB input as full-range "GBR", which is invalid for 4:2:0 and isn't
        // what it wrote. Rewrite the VUI to the truth; remux() fixes the container tags.
        .nvenc => try add(&a, arena, &.{ "-c:v", "h264_nvenc", "-preset", "p4", "-tune", "hq", "-rc", "vbr", "-cq", q, "-b:v", "0", "-profile:v", "high", "-g", gop, "-bf", "0", "-bsf:v", "h264_metadata=video_full_range_flag=0:colour_primaries=1:transfer_characteristics=1:matrix_coefficients=6" }),
        .vaapi => try add(&a, arena, &.{ "-c:v", "h264_vaapi", "-rc_mode", "CQP", "-qp", q, "-profile:v", "high", "-g", gop, "-bf", "0" }),
        .x264 => try add(&a, arena, &.{ "-c:v", "libx264", "-preset", "veryfast", "-crf", q, "-g", gop, "-bf", "0" }),
    }
    try add(&a, arena, colorTags(o.encoder));
    if (audio) try add(&a, arena, &.{ "-c:a", "aac", "-b:a", "160k", "-copyts", "-shortest" });
    if (o.null_sink) {
        try add(&a, arena, &.{ "-f", "null", "-" });
    } else {
        // Every packet reaches the file as it's made, in clusters of at most a second, so
        // an ffmpeg that dies mid-recording (OOM, a GPU reset) loses at most a second.
        // Without these, the muxer holds the first ~32 KB, several seconds of an idle
        // screen, and a killed ffmpeg left an empty file (measured).
        try add(&a, arena, &.{ "-flush_packets", "1", "-cluster_time_limit", "1000", "-f", "matroska", "-y", o.out });
    }
    return a.items;
}

/// The YCbCr matrix each encoder path produces: NVENC's own RGB conversion is BT.601
/// limited range (measured on kotov's RTX 2080); the others convert to BT.709.
pub fn matrixFor(e: Encoder) []const u8 {
    return if (e == .nvenc) "smpte170m" else "bt709";
}

/// Output options that tag a stream with what `e` produces. Remuxes pass them again,
/// because a stream copy otherwise keeps NVENC's wrong container tags.
pub fn colorTags(e: Encoder) []const []const u8 {
    return if (e == .nvenc)
        &.{ "-colorspace", "smpte170m", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv" }
    else
        &.{ "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv" };
}

fn usToS(us: i64) f64 {
    return @as(f64, @floatFromInt(us)) / 1e6;
}

fn secs(arena: Allocator, s: f64) ![]const u8 {
    return std.fmt.allocPrint(arena, "{d:.6}", .{s});
}

// ---------------------------------------------------------------------------
// Finishing: segments → the file the user gets

/// Container/codec of a finished recording.
pub const OutFormat = enum {
    mp4,
    webm,
    gif,

    pub fn fromName(s: []const u8) ?OutFormat {
        return std.meta.stringToEnum(OutFormat, s);
    }

    /// From a path's extension, for `--record -o PATH`.
    pub fn fromPath(path: []const u8) ?OutFormat {
        const ext = std.fs.path.extension(path);
        if (ext.len < 2) return null;
        var buf: [8]u8 = undefined;
        if (ext.len - 1 > buf.len) return null;
        return fromName(std.ascii.lowerString(&buf, ext[1..]));
    }
};

/// One MKV segment of a recording.
pub const Segment = struct {
    path: []const u8,
    /// Seconds (in the file's timestamps) where the recording stopped. ffmpeg holds the
    /// last frame for a duration it guesses; this cuts that tail off. Null: keep all.
    outpoint: ?f64 = null,
};

pub const FinishOpts = struct {
    /// The recording's segments, in order.
    inputs: []const Segment,
    /// Where the concat list (see concatList) has been written.
    list_path: []const u8,
    out: []const u8,
    format: OutFormat,
    /// The encoder the segments were made with, for the colour tags.
    encoder: Encoder,
    audio: bool,
};

/// Argv that turns the segments into the final file: a stream-copy remux (or concat) to
/// MP4, or a conversion to WebM or GIF.
pub fn finishArgs(arena: Allocator, f: FinishOpts) ![]const []const u8 {
    var a: std.ArrayList([]const u8) = .empty;
    try a.appendSlice(arena, &.{ "ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "warning", "-nostats", "-progress", "pipe:4" });
    try a.appendSlice(arena, &.{ "-f", "concat", "-safe", "0", "-i", f.list_path });
    switch (f.format) {
        .mp4 => {
            try a.appendSlice(arena, &.{ "-map", "0", "-c", "copy", "-movflags", "+faststart" });
            try a.appendSlice(arena, colorTags(f.encoder));
            try a.appendSlice(arena, &.{ "-f", "mp4" });
        },
        .webm => {
            try a.appendSlice(arena, &.{ "-map", "0:v", "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-row-mt", "1", "-crf", "32", "-b:v", "0" });
            try a.appendSlice(arena, colorTags(f.encoder));
            if (f.audio) try a.appendSlice(arena, &.{ "-map", "0:a?", "-c:a", "libopus", "-b:a", "128k" });
            try a.appendSlice(arena, &.{ "-f", "webm" });
        },
        .gif => {
            try a.appendSlice(arena, &.{
                "-filter_complex",
                "[0:v]fps=15,scale='min(960,iw)':-1:flags=lanczos,split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=4",
                "-an",
                "-loop",
                "0",
                "-f",
                "gif",
            });
        },
    }
    try a.appendSlice(arena, &.{ "-y", f.out });
    return a.items;
}

/// An ffconcat list of `inputs`, for `-f concat`.
pub fn concatList(arena: Allocator, inputs: []const Segment) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "ffconcat version 1.0\n");
    for (inputs) |seg| {
        try out.appendSlice(arena, "file '");
        for (seg.path) |ch| {
            if (ch == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, ch);
        }
        try out.appendSlice(arena, "'\n");
        if (seg.outpoint) |op| try out.print(arena, "outpoint {d:.6}\n", .{op});
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// Encoder selection

/// The encoders worth trying on this machine, best first.
pub fn candidates(buf: *[3]Encoder) []Encoder {
    var n: usize = 0;
    if (exists("/dev/nvidia0")) {
        buf[n] = .nvenc;
        n += 1;
    }
    if (renderNodeIsIntelOrAmd()) {
        buf[n] = .vaapi;
        n += 1;
    }
    buf[n] = .x264;
    n += 1;
    return buf[0..n];
}

fn exists(path: [*:0]const u8) bool {
    return c.access(path, c.F_OK) == 0;
}

fn renderNodeIsIntelOrAmd() bool {
    const fd = c.open("/sys/class/drm/renderD128/device/vendor", c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return false;
    defer _ = c.close(fd);
    var b: [16]u8 = undefined;
    const n = c.read(fd, &b, b.len);
    if (n <= 0) return false;
    const v = std.mem.trim(u8, b[0..@intCast(n)], " \n");
    return std.mem.eql(u8, v, "0x8086") or std.mem.eql(u8, v, "0x1002");
}

/// A short trial encode: does `e` work on this machine right now?
pub fn probe(arena: Allocator, e: Encoder, vaapi_device: []const u8) bool {
    var a: std.ArrayList([]const u8) = .empty;
    a.appendSlice(arena, &.{ "ffmpeg", "-hide_banner", "-nostdin", "-loglevel", "error" }) catch return false;
    if (e == .vaapi) a.appendSlice(arena, &.{ "-vaapi_device", vaapi_device }) catch return false;
    a.appendSlice(arena, &.{ "-f", "lavfi", "-i", "color=c=black:s=320x240:r=30", "-frames:v", "5" }) catch return false;
    switch (e) {
        .nvenc => a.appendSlice(arena, &.{ "-pix_fmt", "bgr0", "-c:v", "h264_nvenc" }) catch return false,
        .vaapi => a.appendSlice(arena, &.{ "-vf", "format=nv12,hwupload", "-c:v", "h264_vaapi" }) catch return false,
        .x264 => a.appendSlice(arena, &.{ "-pix_fmt", "yuv420p", "-c:v", "libx264" }) catch return false,
    }
    a.appendSlice(arena, &.{ "-f", "null", "-" }) catch return false;
    const code = run(arena, a.items, null, 15_000) catch return false;
    return code == 0;
}

/// The cached choice in $XDG_CACHE_HOME/pict/encoder, if any.
pub fn cachedEncoder(io: Io, arena: Allocator, cache_dir: []const u8) ?Encoder {
    const path = std.fmt.allocPrint(arena, "{s}/encoder", .{cache_dir}) catch return null;
    const text = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64)) catch return null;
    return Encoder.fromName(std.mem.trim(u8, text, " \n"));
}

pub fn storeEncoder(io: Io, arena: Allocator, cache_dir: []const u8, e: Encoder) void {
    Io.Dir.cwd().createDirPath(io, cache_dir) catch return;
    const path = std.fmt.allocPrint(arena, "{s}/encoder", .{cache_dir}) catch return;
    const f = Io.Dir.cwd().createFile(io, path, .{}) catch return;
    defer f.close(io);
    f.writeStreamingAll(io, @tagName(e)) catch {};
    f.writeStreamingAll(io, "\n") catch {};
}

pub fn forgetEncoder(io: Io, arena: Allocator, cache_dir: []const u8) void {
    const path = std.fmt.allocPrint(arena, "{s}/encoder", .{cache_dir}) catch return;
    Io.Dir.cwd().deleteFile(io, path) catch {};
}

/// The encoder to use: the cached one, else the first candidate that passes a probe.
pub fn pick(io: Io, arena: Allocator, cache_dir: []const u8, vaapi_device: []const u8) Encoder {
    if (cachedEncoder(io, arena, cache_dir)) |e| return e;
    var buf: [3]Encoder = undefined;
    for (candidates(&buf)) |e| {
        if (e == .x264 or probe(arena, e, vaapi_device)) {
            storeEncoder(io, arena, cache_dir, e);
            return e;
        }
    }
    return .x264;
}

// ---------------------------------------------------------------------------
// Child processes

pub const Progress = struct {
    frame: u64 = 0,
    fps: f64 = 0,
    out_time_us: i64 = 0,
    dup: u64 = 0,
    drop: u64 = 0,
    speed: f64 = 0,
    total_size: u64 = 0,
    ended: bool = false,
    updates: u64 = 0,

    fn apply(p: *Progress, key: []const u8, val: []const u8) void {
        if (eq(key, "frame")) p.frame = std.fmt.parseInt(u64, val, 10) catch p.frame;
        if (eq(key, "fps")) p.fps = std.fmt.parseFloat(f64, val) catch p.fps;
        if (eq(key, "out_time_us")) p.out_time_us = std.fmt.parseInt(i64, val, 10) catch p.out_time_us;
        if (eq(key, "dup_frames")) p.dup = std.fmt.parseInt(u64, val, 10) catch p.dup;
        if (eq(key, "drop_frames")) p.drop = std.fmt.parseInt(u64, val, 10) catch p.drop;
        if (eq(key, "total_size")) p.total_size = std.fmt.parseInt(u64, val, 10) catch p.total_size;
        if (eq(key, "speed")) p.speed = std.fmt.parseFloat(f64, std.mem.trimEnd(u8, val, "x ")) catch p.speed;
        if (eq(key, "progress")) {
            p.updates += 1;
            if (eq(val, "end")) p.ended = true;
        }
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const Proc = struct {
    pid: c.pid_t,
    /// Our end of ffmpeg's pipe:3 (raw video), or -1.
    video_fd: c_int = -1,
    /// Our end of ffmpeg's pipe:4 (`-progress`), or -1.
    progress_fd: c_int = -1,
    progress: Progress = .{},
    pbuf: [4096]u8 = undefined,
    plen: usize = 0,
    /// Exit code once reaped (signals map to 128+n).
    exit_code: ?u8 = null,
    /// CPU seconds (user+sys) of the child, read at reap time.
    cpu_s: f64 = 0,

    pub const Fds = struct { video: bool = false, progress: bool = false };

    /// Start `argv` (argv[0] is looked up on PATH). stderr goes to `log_path` (appended)
    /// or /dev/null. The child gets its own process group, so a terminal's Ctrl+C reaches
    /// only pict, and SIGTERM if pict dies first.
    pub fn spawn(arena: Allocator, argv: []const []const u8, fds: Fds, log_path: ?[]const u8) !Proc {
        const cargv = try arena.alloc(?[*:0]const u8, argv.len + 1);
        for (argv, 0..) |s, i| cargv[i] = (try arena.dupeSentinel(u8, s, 0)).ptr;
        cargv[argv.len] = null;
        const log_z: ?[:0]const u8 = if (log_path) |p| try arena.dupeSentinel(u8, p, 0) else null;

        var video: [2]c_int = .{ -1, -1 };
        var prog: [2]c_int = .{ -1, -1 };
        errdefer for ([_]c_int{ video[0], video[1], prog[0], prog[1] }) |fd| if (fd >= 0) {
            _ = c.close(fd);
        };
        if (fds.video) try pipeHigh(&video);
        if (fds.progress) try pipeHigh(&prog);

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            _ = c.setpgid(0, 0);
            _ = c.prctl(c.PR_SET_PDEATHSIG, @as(c_ulong, c.SIGTERM));
            const devnull = c.open("/dev/null", c.O_RDWR);
            _ = c.dup2(devnull, 0);
            _ = c.dup2(devnull, 1);
            const logfd = if (log_z) |p| c.open(p.ptr, c.O_WRONLY | c.O_CREAT | c.O_APPEND, @as(c_uint, 0o600)) else -1;
            _ = c.dup2(if (logfd >= 0) logfd else devnull, 2);
            if (fds.video) _ = c.dup2(video[0], 3);
            if (fds.progress) _ = c.dup2(prog[1], 4);
            // Restore default signal dispositions the recorder changed.
            _ = c.signal(c.SIGPIPE, @ptrFromInt(0));
            var empty: c.sigset_t = undefined;
            _ = c.sigemptyset(&empty);
            _ = c.sigprocmask(c.SIG_SETMASK, &empty, null);
            _ = c.execvp(cargv[0].?, @ptrCast(cargv.ptr));
            c._exit(127);
        }
        var p: Proc = .{ .pid = pid };
        if (fds.video) {
            _ = c.close(video[0]);
            p.video_fd = video[1];
        }
        if (fds.progress) {
            _ = c.close(prog[1]);
            p.progress_fd = prog[0];
            const fl = c.fcntl(p.progress_fd, c.F_GETFL);
            _ = c.fcntl(p.progress_fd, c.F_SETFL, fl | c.O_NONBLOCK);
        }
        return p;
    }

    /// Read whatever `-progress` output is available.
    pub fn readProgress(p: *Proc) void {
        if (p.progress_fd < 0) return;
        while (true) {
            if (p.plen == p.pbuf.len) p.plen = 0; // a line longer than the buffer: drop it
            const n = c.read(p.progress_fd, p.pbuf[p.plen..].ptr, p.pbuf.len - p.plen);
            if (n <= 0) {
                if (n == 0) {
                    _ = c.close(p.progress_fd);
                    p.progress_fd = -1;
                }
                break;
            }
            p.plen += @intCast(n);
            var start: usize = 0;
            while (std.mem.indexOfScalarPos(u8, p.pbuf[0..p.plen], start, '\n')) |nl| {
                const line = p.pbuf[start..nl];
                if (std.mem.indexOfScalar(u8, line, '=')) |eqi| p.progress.apply(std.mem.trim(u8, line[0..eqi], " "), std.mem.trim(u8, line[eqi + 1 ..], " \r"));
                start = nl + 1;
            }
            std.mem.copyForwards(u8, p.pbuf[0 .. p.plen - start], p.pbuf[start..p.plen]);
            p.plen -= start;
        }
    }

    pub fn closeVideo(p: *Proc) void {
        if (p.video_fd >= 0) _ = c.close(p.video_fd);
        p.video_fd = -1;
    }

    /// Reap the child if it has exited. Returns true once it has.
    pub fn poll(p: *Proc) bool {
        if (p.exit_code != null) return true;
        var status: c_int = 0;
        var ru: c.struct_rusage = undefined;
        const r = c.wait4(p.pid, &status, c.WNOHANG, &ru);
        if (r == 0) return false;
        if (r < 0) {
            p.exit_code = 255;
            return true;
        }
        p.exit_code = if (c.WIFEXITED(status)) @intCast(c.WEXITSTATUS(status)) else if (c.WIFSIGNALED(status)) @intCast(128 + @as(u32, @intCast(c.WTERMSIG(status))) % 128) else 255;
        p.cpu_s = tvSecs(ru.ru_utime) + tvSecs(ru.ru_stime);
        return true;
    }

    /// Wait for exit, signalling after `term_ms` and killing after `kill_ms`.
    pub fn wait(p: *Proc, term_ms: i32, kill_ms: i32) u8 {
        var waited: i32 = 0;
        var termed = false;
        while (!p.poll()) {
            p.readProgress();
            if (!termed and waited >= term_ms) {
                _ = c.kill(p.pid, c.SIGINT);
                termed = true;
            }
            if (waited >= kill_ms) _ = c.kill(p.pid, c.SIGKILL);
            if (p.progress_fd >= 0) {
                var pfd = [_]std.posix.pollfd{.{ .fd = p.progress_fd, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = std.posix.poll(&pfd, 20) catch {};
            } else {
                sleepMs(20);
            }
            waited += 20;
        }
        p.readProgress();
        if (p.progress_fd >= 0) _ = c.close(p.progress_fd);
        p.progress_fd = -1;
        p.closeVideo();
        return p.exit_code.?;
    }

    /// CPU seconds used so far by a running child (from /proc).
    pub fn cpuNow(p: *const Proc) f64 {
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{p.pid}, 0) catch return 0;
        const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return 0;
        defer _ = c.close(fd);
        var b: [1024]u8 = undefined;
        const n = c.read(fd, &b, b.len);
        if (n <= 0) return 0;
        const s = b[0..@intCast(n)];
        const rp = std.mem.lastIndexOfScalar(u8, s, ')') orelse return 0;
        var it = std.mem.tokenizeScalar(u8, s[rp + 1 ..], ' ');
        // Fields after the comm: state(3) ... utime(14) stime(15).
        var i: usize = 3;
        var ut: f64 = 0;
        var st: f64 = 0;
        while (it.next()) |tok| : (i += 1) {
            if (i == 14) ut = @floatFromInt(std.fmt.parseInt(u64, tok, 10) catch 0);
            if (i == 15) {
                st = @floatFromInt(std.fmt.parseInt(u64, tok, 10) catch 0);
                break;
            }
        }
        const hz: f64 = @floatFromInt(c.sysconf(c._SC_CLK_TCK));
        return (ut + st) / hz;
    }
};

fn tvSecs(tv: c.struct_timeval) f64 {
    return @as(f64, @floatFromInt(tv.tv_sec)) + @as(f64, @floatFromInt(tv.tv_usec)) / 1e6;
}

/// A pipe whose fds are >= 10, so dup2 onto 3 and 4 in the child can't clobber them.
fn pipeHigh(out: *[2]c_int) !void {
    var fds: [2]c_int = undefined;
    if (c.pipe2(&fds, c.O_CLOEXEC) != 0) return error.PipeFailed;
    for (&fds, 0..) |*fd, i| {
        const hi = c.fcntl(fd.*, c.F_DUPFD_CLOEXEC, @as(c_int, 10));
        _ = c.close(fd.*);
        if (hi < 0) {
            if (i == 1) _ = c.close(out[0]);
            return error.PipeFailed;
        }
        out[i] = hi;
    }
}

pub fn sleepMs(ms: u32) void {
    var ts: c.struct_timespec = .{ .tv_sec = @intCast(ms / 1000), .tv_nsec = @intCast(@as(u64, ms % 1000) * 1_000_000) };
    while (c.nanosleep(&ts, &ts) != 0) {}
}

/// Run `argv` to completion (stderr to `log_path` or /dev/null). Returns the exit code.
pub fn run(arena: Allocator, argv: []const []const u8, log_path: ?[]const u8, timeout_ms: i32) !u8 {
    var p = try Proc.spawn(arena, argv, .{}, log_path);
    return p.wait(timeout_ms, timeout_ms + 5000);
}

test "audio spec parsing" {
    try std.testing.expectEqual(Audio{}, Audio.parse("none").?);
    try std.testing.expectEqual(Audio{ .system = true, .mic = true }, Audio.parse("system,mic").?);
    try std.testing.expectEqual(Audio{ .mic = true }, Audio.parse("mic").?);
    try std.testing.expect(Audio.parse("speakers") == null);
    try std.testing.expect(Audio.parse("") == null);
}

test "record argv: audio is trimmed to the segment start" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const one = try std.mem.join(arena, " ", try recordArgs(arena, .{ .width = 64, .height = 64, .pix_fmt = "bgr0", .fps = 30, .encoder = .x264, .quality = 23, .audio = .{ .mic = true }, .t0_us = 1_000_000, .out = "o.mkv" }));
    try std.testing.expect(std.mem.indexOf(u8, one, "-itsoffset -1.000000 -i pipe:3") != null);
    try std.testing.expect(std.mem.indexOf(u8, one, "-map 1:a -af atrim=start=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, one, "@DEFAULT_SOURCE@") != null);
    const both = try std.mem.join(arena, " ", try recordArgs(arena, .{ .width = 64, .height = 64, .pix_fmt = "bgr0", .fps = 30, .encoder = .x264, .quality = 23, .audio = .{ .system = true, .mic = true }, .out = "o.mkv" }));
    try std.testing.expect(std.mem.indexOf(u8, both, "amix=inputs=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, both, "-copyts") != null);
}

test "finish argv and concat list" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mp4 = try std.mem.join(arena, " ", try finishArgs(arena, .{ .inputs = &.{.{ .path = "a.mkv" }}, .list_path = "l.txt", .out = "o.mp4", .format = .mp4, .encoder = .nvenc, .audio = false }));
    try std.testing.expect(std.mem.indexOf(u8, mp4, "-f concat -safe 0 -i l.txt -map 0 -c copy -movflags +faststart -colorspace smpte170m") != null);
    const gif = try std.mem.join(arena, " ", try finishArgs(arena, .{ .inputs = &.{ .{ .path = "a.mkv" }, .{ .path = "b.mkv" } }, .list_path = "l.txt", .out = "o.gif", .format = .gif, .encoder = .x264, .audio = true }));
    try std.testing.expect(std.mem.endsWith(u8, gif, "-f gif -y o.gif"));
    try std.testing.expectEqualStrings("ffconcat version 1.0\nfile '/x/it'\\''s.mkv'\noutpoint 2.500000\n", try concatList(arena, &.{.{ .path = "/x/it's.mkv", .outpoint = 2.5 }}));
}

test "record argv: no audio, nvenc" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const args = try recordArgs(arena_state.allocator(), .{ .width = 800, .height = 600, .pix_fmt = "bgr0", .fps = 30, .encoder = .nvenc, .quality = 23, .out = "/tmp/x.mkv" });
    const joined = try std.mem.join(arena_state.allocator(), " ", args);
    try std.testing.expect(std.mem.indexOf(u8, joined, "-video_size 800x600") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "-c:v h264_nvenc") != null);
    try std.testing.expect(std.mem.indexOf(u8, joined, "-copyts") == null);
    try std.testing.expect(std.mem.endsWith(u8, joined, "-f matroska -y /tmp/x.mkv"));
}
