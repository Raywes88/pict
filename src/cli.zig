//! Command-line parsing. Pure (no I/O) so it can be unit-tested.

const std = @import("std");
const Format = @import("image/codec.zig").Format;
const ffmpeg = @import("record/ffmpeg.zig");
pub const Audio = ffmpeg.Audio;
pub const Encoder = ffmpeg.Encoder;

/// Container/codec of a finished recording.
pub const RecFormat = ffmpeg.OutFormat;

/// Commands for a running recorder.
pub const RecordCtl = enum { stop, pause, status };

pub const Mode = enum { region, window, fullscreen, freeform };

pub const Options = struct {
    mode: Mode = .region,
    delay_s: u32 = 0,
    cursor: bool = false,
    /// Copy the result to the clipboard.
    copy: bool = true,
    /// Write the result to disk.
    save: bool = true,
    /// Explicit output path; "-" means stdout. Null means the default directory and template.
    output_path: ?[]const u8 = null,
    /// `--edit <path>`: open an existing image in the editor.
    edit_path: ?[]const u8 = null,
    /// Open the annotation editor after capturing.
    editor: bool = true,
    /// Keep the selection editable after mouse release; Enter confirms.
    adjust: bool = false,
    /// `--fullscreen --all`: every output stitched into one image.
    all_outputs: bool = false,
    /// `--ocr`: recognise the text in the capture and copy that instead of the image.
    ocr: bool = false,
    /// Format for saved files (the clipboard always gets PNG). `-o` with a known
    /// extension overrides it.
    format: Format = .png,
    jpeg_quality: u8 = 92,
    timings: bool = false,

    // Recording (`--record`). Null fields fall back to the [record] config.
    record: bool = false,
    fps: ?u32 = null,
    audio: ?Audio = null,
    /// Null: auto-select.
    encoder: ?Encoder = null,
    rec_format: ?RecFormat = null,
    /// --cursor or --no-cursor was given (recordings default to [record] cursor).
    cursor_set: bool = false,
    /// `--record-bench`: seconds to stream, and whether to use copy_with_damage.
    bench_seconds: u32 = 10,
    bench_damage: bool = true,
    /// `--record-bench --encoder none`: stream-copy, no encoding.
    bench_no_encode: bool = false,
    /// `--no-copy` was given (recordings otherwise follow [record] copy).
    no_copy: bool = false,
};

pub const ServeArgs = struct { data_fd: i32, ready_fd: i32, kind: ServeKind = .png };
pub const ServeKind = enum { png, text, file };

pub const Action = union(enum) {
    run: Options,
    help,
    version,
    print_config,
    print_niri_binds,
    /// Internal: the forked clipboard owner (`pict __serve-clipboard <data_fd> <ready_fd>`).
    serve_clipboard: ServeArgs,
    /// `--record-stop`, `--record-pause`, `--record-status`.
    record_ctl: RecordCtl,
    /// `--record-bench`: the capture/encode measurement spike.
    record_bench: Options,
};

pub const Error = error{ UnknownFlag, MissingValue, InvalidValue, ConflictingFlags };

pub const Diag = struct {
    arg: []const u8 = "",
    msg: []const u8 = "",
};

pub const usage =
    \\Usage: pict [MODE] [OPTIONS]
    \\
    \\Modes (default: --region):
    \\  --region            Drag a rectangle on a frozen screen
    \\  --fullscreen        Capture the focused output (--all: every output)
    \\  --window            Hover a window, click to capture it (niri)
    \\  --freeform          Draw a lasso; outside it is transparent
    \\  --edit <path>       Open an image (PNG, JPEG, WebP) in the editor
    \\  --ocr               Select an area, copy its text (no image, no editor)
    \\  --record            Record a video of an area (click: the whole monitor) or,
    \\                      with --fullscreen, the focused monitor. Run it again to stop
    \\
    \\Recording:
    \\  --record-stop       Stop the running recording
    \\  --record-pause      Pause or resume it
    \\  --record-status     Print its state as JSON (a waybar custom module)
    \\  --fps <n>           Frames per second, 1-60 (default 30)
    \\  --audio <what>      none, system, mic or both (default none)
    \\  --encoder <name>    auto, nvenc, vaapi or x264
    \\  --format <fmt>      mp4, webm or gif (default mp4)
    \\
    \\Options:
    \\  --all               With --fullscreen: all outputs in one image
    \\  --delay <seconds>   Wait before capturing
    \\  --cursor            Include the mouse cursor
    \\  --no-cursor         Exclude the mouse cursor (default)
    \\  --copy-only         Copy to the clipboard; no file, no editor
    \\  --no-copy           Save a file, don't touch the clipboard
    \\  --no-edit           Save and copy, but don't open the editor
    \\  -o, --output <path> Save to <path> ("-" writes PNG to stdout)
    \\  --format <fmt>      Save as png, jpg or webp (default from the config)
    \\  --adjust            Keep the selection editable after release; Enter confirms
    \\  --timings           Print stage timings to stderr
    \\  --print-config      Print a documented default config.toml
    \\  --print-niri-binds  Print a niri binds {} block for pict
    \\  -h, --help          Show this help
    \\  -V, --version       Show the version
    \\
    \\Keys in the overlay: Esc or right-click cancels. With --adjust, arrows move the
    \\selection, Shift+arrows resize it, Enter confirms. Selections may span monitors.
    \\
    \\After a capture the editor opens (unless --copy-only, --no-edit or -o -). The snip
    \\is saved and copied first; every edit is re-copied to the clipboard. Editor keys:
    \\  P pen  H highlighter  E eraser  L line  A arrow  R rectangle  O ellipse  T text
    \\  B blur  X pixelate  C crop  I pick colour  1-8 colours  [ ] size
    \\  Ctrl+Z / Ctrl+Shift+Z undo/redo   Ctrl+C copy   Ctrl+Shift+C copy text (OCR)
    \\  Ctrl+S save   Ctrl+Shift+S save as
    \\  Ctrl+scroll zoom   Ctrl+0 fit   Ctrl+1 100%   scroll, middle-drag, Space+drag pan
    \\  Esc closes (twice with unsaved changes)
    \\
    \\Defaults come from ~/.config/pict/config.toml (see --print-config); flags win.
    \\
    \\While recording, a dashed border marks the area and a pill below it shows the time,
    \\pause and stop. Recordings are saved to ~/Videos/Screencasts and copied as a file.
    \\
    \\Exit status: 0 captured, 1 cancelled, 2 error.
    \\
;

/// Parse `args` over `base` (the config file's defaults).
pub fn parse(args: []const []const u8, base: Options, diag: *Diag) Error!Action {
    var o = base;
    var mode_set = false;
    var copy_only = false;
    var no_copy = false;
    var format_arg: ?[]const u8 = null;
    var bench = false;
    var encoder_arg: ?[]const u8 = null;

    if (args.len >= 1 and std.mem.eql(u8, args[0], "__serve-clipboard")) {
        if (args.len != 3 and args.len != 4) return fail(diag, args[0], "expects <data_fd> <ready_fd> [png|text|file]", error.MissingValue);
        const data_fd = std.fmt.parseInt(i32, args[1], 10) catch return fail(diag, args[1], "not an fd", error.InvalidValue);
        const ready_fd = std.fmt.parseInt(i32, args[2], 10) catch return fail(diag, args[2], "not an fd", error.InvalidValue);
        const kind: ServeKind = if (args.len == 4) std.meta.stringToEnum(ServeKind, args[3]) orelse
            return fail(diag, args[3], "kind must be png, text or file", error.InvalidValue) else .png;
        return .{ .serve_clipboard = .{ .data_fd = data_fd, .ready_fd = ready_fd, .kind = kind } };
    }

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (eq(a, "-h") or eq(a, "--help")) return .help;
        if (eq(a, "-V") or eq(a, "--version")) return .version;
        if (eq(a, "--print-config")) return .print_config;
        if (eq(a, "--print-niri-binds")) return .print_niri_binds;

        if (modeFlag(a)) |m| {
            if (mode_set and o.mode != m) return fail(diag, a, "only one mode may be given", error.ConflictingFlags);
            o.mode = m;
            mode_set = true;
        } else if (eq(a, "--edit")) {
            if (mode_set) return fail(diag, a, "--edit cannot be combined with a capture mode", error.ConflictingFlags);
            o.edit_path = try value(args, &i, diag);
        } else if (eq(a, "--delay")) {
            const v = try value(args, &i, diag);
            o.delay_s = std.fmt.parseInt(u32, v, 10) catch return fail(diag, v, "delay must be a whole number of seconds", error.InvalidValue);
            if (o.delay_s > 600) return fail(diag, v, "delay is capped at 600 seconds", error.InvalidValue);
        } else if (eq(a, "--cursor")) {
            o.cursor = true;
            o.cursor_set = true;
        } else if (eq(a, "--no-cursor")) {
            o.cursor = false;
            o.cursor_set = true;
        } else if (eq(a, "--record")) {
            o.record = true;
        } else if (eq(a, "--record-stop")) {
            return .{ .record_ctl = .stop };
        } else if (eq(a, "--record-pause")) {
            return .{ .record_ctl = .pause };
        } else if (eq(a, "--record-status")) {
            return .{ .record_ctl = .status };
        } else if (eq(a, "--record-bench")) {
            bench = true;
        } else if (eq(a, "--seconds")) {
            const v = try value(args, &i, diag);
            o.bench_seconds = std.fmt.parseInt(u32, v, 10) catch return fail(diag, v, "seconds must be a whole number", error.InvalidValue);
            if (o.bench_seconds == 0 or o.bench_seconds > 600) return fail(diag, v, "seconds must be between 1 and 600", error.InvalidValue);
        } else if (eq(a, "--no-damage")) {
            o.bench_damage = false;
        } else if (eq(a, "--fps")) {
            const v = try value(args, &i, diag);
            const f = std.fmt.parseInt(u32, v, 10) catch return fail(diag, v, "fps must be a whole number", error.InvalidValue);
            if (f < 1 or f > 60) return fail(diag, v, "fps must be between 1 and 60", error.InvalidValue);
            o.fps = f;
        } else if (eq(a, "--audio")) {
            const v = try value(args, &i, diag);
            o.audio = Audio.parse(v) orelse return fail(diag, v, "audio must be none, system, mic, both or a list like system,mic", error.InvalidValue);
        } else if (eq(a, "--encoder")) {
            encoder_arg = try value(args, &i, diag);
        } else if (eq(a, "--copy-only")) {
            copy_only = true;
        } else if (eq(a, "--no-copy")) {
            no_copy = true;
        } else if (eq(a, "--no-edit")) {
            o.editor = false;
        } else if (eq(a, "-o") or eq(a, "--output")) {
            o.output_path = try value(args, &i, diag);
        } else if (eq(a, "--ocr")) {
            o.ocr = true;
        } else if (eq(a, "--format")) {
            format_arg = try value(args, &i, diag);
        } else if (eq(a, "--all")) {
            o.all_outputs = true;
        } else if (eq(a, "--adjust")) {
            o.adjust = true;
        } else if (eq(a, "--timings")) {
            o.timings = true;
        } else {
            return fail(diag, a, "unknown flag", error.UnknownFlag);
        }
    }

    if (bench) o.record = true;
    if (format_arg) |v| {
        if (o.record) {
            o.rec_format = RecFormat.fromName(v) orelse return fail(diag, v, "recording format must be mp4, webm or gif", error.InvalidValue);
        } else {
            o.format = Format.fromName(v) orelse return fail(diag, v, "format must be png, jpg or webp", error.InvalidValue);
        }
    }
    if (encoder_arg) |v| {
        if (bench and eq(v, "none")) {
            o.bench_no_encode = true;
        } else if (!eq(v, "auto")) {
            o.encoder = Encoder.fromName(v) orelse return fail(diag, v, "encoder must be auto, nvenc, vaapi or x264", error.InvalidValue);
        }
    }
    if (!o.record) {
        if (o.fps != null) return fail(diag, "--fps", "only applies to --record", error.ConflictingFlags);
        if (o.audio != null) return fail(diag, "--audio", "only applies to --record", error.ConflictingFlags);
        if (encoder_arg != null) return fail(diag, "--encoder", "only applies to --record", error.ConflictingFlags);
    }
    if (o.record) {
        if (mode_set and (o.mode == .window or o.mode == .freeform))
            return fail(diag, if (o.mode == .window) "--window" else "--freeform", "can't be recorded yet (region and fullscreen only; see RECORDING.md)", error.ConflictingFlags);
        if (!mode_set) o.mode = .region; // a config default of window/freeform doesn't apply
        if (o.edit_path != null) return fail(diag, "--edit", "conflicts with --record", error.ConflictingFlags);
        if (o.ocr) return fail(diag, "--ocr", "conflicts with --record", error.ConflictingFlags);
        if (copy_only) return fail(diag, "--copy-only", "conflicts with --record (recordings are files)", error.ConflictingFlags);
        if (o.all_outputs) return fail(diag, "--all", "recordings cover one monitor", error.ConflictingFlags);
        if (o.output_path) |p| {
            if (eq(p, "-")) return fail(diag, "-o", "a recording can't go to stdout", error.InvalidValue);
            if (format_arg == null) {
                o.rec_format = RecFormat.fromPath(p) orelse return fail(diag, p, "recording path must end in .mp4, .webm or .gif (or pass --format)", error.InvalidValue);
            }
        }
        if (no_copy) o.copy = false;
        o.no_copy = no_copy;
        o.editor = false;
        if (bench) return .{ .record_bench = o };
        return .{ .run = o };
    }
    if (o.edit_path != null and mode_set) return fail(diag, "--edit", "--edit cannot be combined with a capture mode", error.ConflictingFlags);
    if (copy_only and no_copy) return fail(diag, "--copy-only", "conflicts with --no-copy", error.ConflictingFlags);
    if (copy_only and o.output_path != null) return fail(diag, "--copy-only", "conflicts with --output", error.ConflictingFlags);
    if (o.all_outputs and o.mode != .fullscreen) return fail(diag, "--all", "only applies to --fullscreen", error.ConflictingFlags);
    if (o.ocr and o.edit_path != null) return fail(diag, "--ocr", "conflicts with --edit (the editor has Ctrl+Shift+C)", error.ConflictingFlags);
    if (o.ocr and o.output_path != null) return fail(diag, "--ocr", "conflicts with --output", error.ConflictingFlags);
    if (o.ocr) {
        o.save = false;
        o.editor = false;
    }
    if (copy_only) {
        o.save = false;
        o.editor = false;
    }
    if (o.output_path) |p| if (std.mem.eql(u8, p, "-")) {
        o.editor = false;
    };
    if (no_copy) o.copy = false;
    return .{ .run = o };
}

fn modeFlag(a: []const u8) ?Mode {
    if (eq(a, "--region")) return .region;
    if (eq(a, "--window")) return .window;
    if (eq(a, "--fullscreen")) return .fullscreen;
    if (eq(a, "--freeform")) return .freeform;
    return null;
}

fn value(args: []const []const u8, i: *usize, diag: *Diag) Error![]const u8 {
    if (i.* + 1 >= args.len) return fail(diag, args[i.*], "needs a value", error.MissingValue);
    i.* += 1;
    return args[i.*];
}

fn fail(diag: *Diag, arg: []const u8, msg: []const u8, err: Error) Error {
    diag.* = .{ .arg = arg, .msg = msg };
    return err;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// ---- tests ----

fn parseOk(args: []const []const u8) !Options {
    var d: Diag = .{};
    return switch (try parse(args, .{}, &d)) {
        .run => |o| o,
        else => error.TestUnexpectedResult,
    };
}

test "defaults to region, save, copy and edit" {
    const o = try parseOk(&.{});
    try std.testing.expectEqual(Mode.region, o.mode);
    try std.testing.expect(o.save and o.copy and !o.cursor and o.editor);
    try std.testing.expect(!(try parseOk(&.{ "-o", "-" })).editor);
    try std.testing.expect(!(try parseOk(&.{"--no-edit"})).editor);
}

test "copy-only disables save and the editor" {
    const o = try parseOk(&.{ "--fullscreen", "--copy-only", "--cursor", "--delay", "3" });
    try std.testing.expectEqual(Mode.fullscreen, o.mode);
    try std.testing.expect(!o.save and o.copy and o.cursor and !o.editor);
    try std.testing.expectEqual(@as(u32, 3), o.delay_s);
}

test "rejects conflicting modes and bad values" {
    var d: Diag = .{};
    try std.testing.expectError(error.ConflictingFlags, parse(&.{ "--region", "--window" }, .{}, &d));
    try std.testing.expectError(error.InvalidValue, parse(&.{ "--delay", "abc" }, .{}, &d));
    try std.testing.expectError(error.MissingValue, parse(&.{"--delay"}, .{}, &d));
    try std.testing.expectError(error.UnknownFlag, parse(&.{"--bogus"}, .{}, &d));
    try std.testing.expectError(error.ConflictingFlags, parse(&.{ "--copy-only", "--no-copy" }, .{}, &d));
}

test "--all only with --fullscreen" {
    const o = try parseOk(&.{ "--fullscreen", "--all" });
    try std.testing.expect(o.all_outputs);
    var d: Diag = .{};
    try std.testing.expectError(error.ConflictingFlags, parse(&.{ "--region", "--all" }, .{}, &d));
}

test "config defaults apply and flags override them" {
    var d: Diag = .{};
    const base: Options = .{ .mode = .window, .editor = false, .cursor = true, .format = .webp };
    const a = (try parse(&.{}, base, &d)).run;
    try std.testing.expectEqual(Mode.window, a.mode);
    try std.testing.expect(!a.editor and a.cursor);
    const b = (try parse(&.{ "--region", "--no-cursor", "--format", "jpg" }, base, &d)).run;
    try std.testing.expectEqual(Mode.region, b.mode);
    try std.testing.expect(!b.cursor);
    try std.testing.expectEqual(Format.jpeg, b.format);
    // A config mode doesn't conflict with --edit.
    _ = (try parse(&.{ "--edit", "x.png" }, base, &d)).run;
}

test "--ocr implies no file and no editor" {
    const o = try parseOk(&.{ "--ocr", "--freeform" });
    try std.testing.expect(o.ocr and !o.save and !o.editor and o.copy);
    var d: Diag = .{};
    try std.testing.expectError(error.ConflictingFlags, parse(&.{ "--ocr", "-o", "x.png" }, .{}, &d));
}

test "serve-clipboard internal command" {
    var d: Diag = .{};
    const a = try parse(&.{ "__serve-clipboard", "5", "7" }, .{}, &d);
    try std.testing.expectEqual(@as(i32, 5), a.serve_clipboard.data_fd);
    try std.testing.expectEqual(@as(i32, 7), a.serve_clipboard.ready_fd);
}
