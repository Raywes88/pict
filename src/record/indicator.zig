//! What's on screen while recording, on the recorded output only:
//!
//! - A click-through layer surface over the whole output with the countdown (centred on
//!   the region) and a dashed border drawn just *outside* the region. Capture is limited
//!   to the region, so the border never appears in the video.
//! - The pill: a small clickable surface outside the region with a dot, the elapsed
//!   time, pause/resume and stop. Below the region if there's room, else above, else
//!   beside it; hidden when there's no room outside (a full-monitor recording).
//!
//! Both are drawn with Cairo into wl_shm buffers at the output's physical resolution and
//! scaled to logical size with wp_viewporter, like the selection overlay.

const std = @import("std");
const Allocator = std.mem.Allocator;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const wp = wayland.client.wp;
const zwlr = wayland.client.zwlr;
const c = @import("c");

const Client = @import("../wl/Client.zig");
const shm = @import("../wl/shm.zig");
const Rect = @import("../geom.zig").Rect;

/// Pill size and spacing in logical pixels.
const pill_w = 176;
const pill_h = 40;
const pill_wf: f64 = pill_w;
const pill_hf: f64 = pill_h;
const pill_gap = 10;
const btn_left = 0x110;

pub const Action = enum { pause, stop };

pub const Indicator = struct {
    gpa: Allocator,
    client: *Client,
    output: *Client.Output,
    /// Recording rect in the output's upright physical pixels.
    region: Rect,
    /// Physical and logical output size.
    pw: u32,
    ph: u32,
    lw: u32,
    lh: u32,
    show_border: bool,

    frame: Surf = .{},
    pill: Surf = .{},
    /// Pill position on the output (logical), or null when it's hidden.
    pill_pos: ?[2]i32 = null,

    pointer: ?*wl.Pointer = null,
    cursor_dev: ?*wp.CursorShapeDeviceV1 = null,
    pointer_in_pill: bool = false,
    pointer_pos: [2]f64 = .{ 0, 0 },
    hover: ?Action = null,

    /// Digit shown by the countdown, or null.
    countdown: ?u32 = null,
    paused: bool = false,
    elapsed_s: u64 = 0,
    /// Set by a click on the pill; the recorder takes it.
    action: ?Action = null,
    /// The output went away or the compositor closed a surface.
    closed: bool = false,
    /// Frame callbacks seen on the frame surface since `clearCountdown`.
    cleared_presented: bool = false,
    clearing: bool = false,

    measure_surf: ?*c.cairo_surface_t = null,

    pub fn create(gpa: Allocator, client: *Client, output: *Client.Output, region: Rect, pw: u32, ph: u32, show_border: bool, full: bool) !*Indicator {
        const ind = try gpa.create(Indicator);
        const lw: u32 = @intCast(if (output.logical_w > 0) output.logical_w else @as(i32, @intCast(pw)));
        const lh: u32 = @intCast(if (output.logical_h > 0) output.logical_h else @as(i32, @intCast(ph)));
        ind.* = .{ .gpa = gpa, .client = client, .output = output, .region = region, .pw = pw, .ph = ph, .lw = lw, .lh = lh, .show_border = show_border and !full };
        errdefer ind.destroy();

        try ind.frame.initLayer(ind, .full, pw, ph, @intCast(lw), @intCast(lh));
        if (!full) {
            const s = ind.scale();
            const lr = logicalOuter(region, s, if (ind.show_border) 3 else 0);
            ind.pill_pos = placePill(@intCast(lw), @intCast(lh), lr, pill_w, pill_h, pill_gap);
            if (ind.pill_pos) |pos| {
                const bw: u32 = @intFromFloat(@ceil(pill_w * s));
                const bh: u32 = @intFromFloat(@ceil(pill_h * s));
                try ind.pill.initLayer(ind, .{ .at = pos }, bw, bh, pill_w, pill_h);
                ind.setupPointer();
            }
        }
        return ind;
    }

    pub fn destroy(ind: *Indicator) void {
        if (ind.cursor_dev) |d| d.destroy();
        if (ind.pointer) |p| p.release();
        ind.frame.deinit(ind.gpa);
        ind.pill.deinit(ind.gpa);
        ind.client.roundtrip() catch {};
        ind.gpa.destroy(ind);
    }

    /// Physical px per logical px on this output.
    pub fn scale(ind: *const Indicator) f64 {
        if (ind.frame.exact_scale) |s| return s;
        return @as(f64, @floatFromInt(ind.pw)) / @as(f64, @floatFromInt(@max(1, ind.lw)));
    }

    pub fn setCountdown(ind: *Indicator, digit: ?u32) void {
        if (ind.countdown == digit) return;
        ind.countdown = digit;
        ind.frame.dirty = true;
    }

    /// Remove the countdown; `cleared_presented` turns true once the compositor has shown
    /// a frame without it.
    pub fn clearCountdown(ind: *Indicator) void {
        ind.countdown = null;
        ind.frame.dirty = true;
        ind.clearing = true;
        ind.cleared_presented = false;
    }

    pub fn setPaused(ind: *Indicator, paused: bool) void {
        if (ind.paused == paused) return;
        ind.paused = paused;
        ind.frame.dirty = true;
        ind.pill.dirty = true;
    }

    pub fn setElapsed(ind: *Indicator, s: u64) void {
        if (ind.elapsed_s == s) return;
        ind.elapsed_s = s;
        ind.pill.dirty = true;
    }

    /// Unmap the frame surface for good (full-monitor recordings, after the countdown).
    pub fn hideFrame(ind: *Indicator) void {
        ind.frame.deinit(ind.gpa);
    }

    /// Draw whatever changed. Call after dispatching events.
    pub fn render(ind: *Indicator) void {
        if (ind.frame.surface != null and ind.frame.dirty) ind.frame.render(ind, paintFrame);
        if (ind.pill.surface != null and ind.pill.dirty) ind.pill.render(ind, paintPill);
    }

    fn setupPointer(ind: *Indicator) void {
        const seat = ind.client.seat orelse return;
        if (!ind.client.seat_caps.pointer) return;
        const p = seat.getPointer() catch return;
        ind.pointer = p;
        p.setListener(*Indicator, pointerListener, ind);
        if (ind.client.cursor_shape) |cs| ind.cursor_dev = cs.getPointer(p) catch null;
    }

    fn updateHover(ind: *Indicator) void {
        const h = if (ind.pointer_in_pill) buttonAt(ind.pointer_pos[0], ind.pointer_pos[1]) else null;
        if (h != ind.hover) {
            ind.hover = h;
            ind.pill.dirty = true;
        }
    }

    fn buttonAt(x: f64, y: f64) ?Action {
        _ = y;
        if (x >= pill_wf - 80 and x < pill_wf - 44) return .pause;
        if (x >= pill_wf - 44) return .stop;
        return null;
    }
};

// ---------------------------------------------------------------------------
// Placement (pure)

/// The region in logical px, rounded outwards and grown by `margin` physical px.
pub fn logicalOuter(r: Rect, s: f64, margin: i32) Rect {
    const g = r.inflate(margin);
    const x0: i32 = @intFromFloat(@floor(@as(f64, @floatFromInt(g.x)) / s));
    const y0: i32 = @intFromFloat(@floor(@as(f64, @floatFromInt(g.y)) / s));
    const x1: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(g.x2())) / s));
    const y1: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(g.y2())) / s));
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// Top-left of a w×h pill outside `region` (logical px) on an out_w×out_h output: below
/// it, else above, else right, else left. Null when none fits.
pub fn placePill(out_w: i32, out_h: i32, region: Rect, w: i32, h: i32, gap: i32) ?[2]i32 {
    const edge = 4;
    const cx = std.math.clamp(region.x + @divTrunc(region.w - w, 2), edge, @max(edge, out_w - w - edge));
    const cy = std.math.clamp(region.y + @divTrunc(region.h - h, 2), edge, @max(edge, out_h - h - edge));
    if (region.y2() + gap + h <= out_h - edge) return .{ cx, region.y2() + gap };
    if (region.y - gap - h >= edge) return .{ cx, region.y - gap - h };
    if (region.x2() + gap + w <= out_w - edge) return .{ region.x2() + gap, cy };
    if (region.x - gap - w >= edge) return .{ region.x - gap - w, cy };
    return null;
}

// ---------------------------------------------------------------------------
// Surfaces

const Placement = union(enum) { full, at: [2]i32 };

const Surf = struct {
    surface: ?*wl.Surface = null,
    layer: ?*zwlr.LayerSurfaceV1 = null,
    viewport: ?*wp.Viewport = null,
    fractional: ?*wp.FractionalScaleV1 = null,
    bufs: [2]?*shm.Buffer = .{ null, null },
    frame_cb: ?*wl.Callback = null,
    configured: bool = false,
    dirty: bool = true,
    /// Buffer size (physical) and destination size (logical).
    bw: u32 = 0,
    bh: u32 = 0,
    dw: i32 = 0,
    dh: i32 = 0,
    exact_scale: ?f64 = null,
    ind: *Indicator = undefined,
    is_frame: bool = false,

    fn initLayer(sf: *Surf, ind: *Indicator, place: Placement, bw: u32, bh: u32, dw: i32, dh: i32) !void {
        const client = ind.client;
        const compositor = client.compositor orelse return error.NoCompositor;
        const layer_shell = client.layer_shell orelse return error.NoLayerShell;
        const viewporter = client.viewporter orelse return error.NoViewporter;
        sf.* = .{ .bw = bw, .bh = bh, .dw = dw, .dh = dh, .ind = ind, .is_frame = place == .full };

        const surface = try compositor.createSurface();
        sf.surface = surface;
        sf.viewport = try viewporter.getViewport(surface);
        if (client.fractional_scale) |fs| {
            if (fs.getFractionalScale(surface)) |f| {
                sf.fractional = f;
                f.setListener(*Surf, fractionalListener, sf);
            } else |_| {}
        }
        if (place == .full) {
            // Clicks pass through the frame surface.
            const empty = try compositor.createRegion();
            surface.setInputRegion(empty);
            empty.destroy();
        }
        const layer = try layer_shell.getLayerSurface(surface, ind.output.wl_output, .overlay, if (place == .full) "pict-rec-frame" else "pict-rec-pill");
        sf.layer = layer;
        switch (place) {
            .full => layer.setAnchor(.{ .top = true, .bottom = true, .left = true, .right = true }),
            .at => |pos| {
                layer.setAnchor(.{ .top = true, .left = true });
                layer.setMargin(pos[1], 0, 0, pos[0]);
                layer.setSize(@intCast(dw), @intCast(dh));
            },
        }
        layer.setExclusiveZone(-1);
        layer.setKeyboardInteractivity(.none);
        layer.setListener(*Surf, layerListener, sf);
        surface.commit();
    }

    fn deinit(sf: *Surf, gpa: Allocator) void {
        if (sf.frame_cb) |cb| cb.destroy();
        if (sf.fractional) |f| f.destroy();
        if (sf.viewport) |v| v.destroy();
        if (sf.layer) |l| l.destroy();
        if (sf.surface) |s| s.destroy();
        for (sf.bufs) |b| if (b) |buf| buf.destroy(gpa);
        const ind = sf.ind;
        sf.* = .{ .ind = ind };
    }

    fn freeBuffer(sf: *Surf, gpa: Allocator, client: *Client) ?*shm.Buffer {
        for (&sf.bufs) |*slot| {
            if (slot.*) |b| {
                if (!b.busy) return b;
            } else {
                const b = shm.Buffer.create(gpa, client.shm.?, sf.bw, sf.bh, sf.bw * 4, .argb8888) catch return null;
                slot.* = b;
                return b;
            }
        }
        return null;
    }

    fn render(sf: *Surf, ind: *Indicator, comptime paint: fn (*Indicator, *c.cairo_t, u32, u32) void) void {
        if (!sf.configured or sf.frame_cb != null) return;
        const buf = sf.freeBuffer(ind.gpa, ind.client) orelse return;
        const cs = c.cairo_image_surface_create_for_data(buf.data.ptr, c.CAIRO_FORMAT_ARGB32, @intCast(buf.width), @intCast(buf.height), @intCast(buf.stride));
        defer c.cairo_surface_destroy(cs);
        const cr = c.cairo_create(cs) orelse return;
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_CLEAR);
        c.cairo_paint(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_OVER);
        paint(ind, cr, buf.width, buf.height);
        c.cairo_destroy(cr);
        c.cairo_surface_flush(cs);

        const surface = sf.surface.?;
        surface.attach(buf.wl_buffer, 0, 0);
        buf.busy = true;
        surface.damageBuffer(0, 0, @intCast(buf.width), @intCast(buf.height));
        if (surface.frame()) |cb| {
            sf.frame_cb = cb;
            cb.setListener(*Surf, frameListener, sf);
        } else |_| {}
        surface.commit();
        sf.dirty = false;
    }
};

fn layerListener(layer: *zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event, sf: *Surf) void {
    switch (event) {
        .configure => |cfg| {
            layer.ackConfigure(cfg.serial);
            if (sf.is_frame) {
                if (cfg.width > 0) sf.dw = @intCast(cfg.width);
                if (cfg.height > 0) sf.dh = @intCast(cfg.height);
            }
            sf.viewport.?.setDestination(sf.dw, sf.dh);
            sf.configured = true;
            sf.dirty = true;
            sf.ind.render();
            if (sf.dirty) sf.surface.?.commit();
        },
        .closed => sf.ind.closed = true,
    }
}

fn frameListener(cb: *wl.Callback, event: wl.Callback.Event, sf: *Surf) void {
    switch (event) {
        .done => {
            cb.destroy();
            sf.frame_cb = null;
            const ind = sf.ind;
            if (sf.is_frame and ind.clearing and ind.countdown == null and !sf.dirty) {
                ind.clearing = false;
                ind.cleared_presented = true;
            }
        },
    }
}

fn fractionalListener(_: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, sf: *Surf) void {
    switch (event) {
        .preferred_scale => |p| sf.exact_scale = @as(f64, @floatFromInt(p.scale)) / 120.0,
    }
}

fn pointerListener(_: *wl.Pointer, event: wl.Pointer.Event, ind: *Indicator) void {
    switch (event) {
        .enter => |e| {
            ind.pointer_in_pill = e.surface != null and e.surface == ind.pill.surface;
            ind.pointer_pos = .{ e.surface_x.toDouble(), e.surface_y.toDouble() };
            if (ind.cursor_dev) |d| d.setShape(e.serial, .pointer);
            ind.updateHover();
        },
        .leave => {
            ind.pointer_in_pill = false;
            ind.updateHover();
        },
        .motion => |m| {
            ind.pointer_pos = .{ m.surface_x.toDouble(), m.surface_y.toDouble() };
            ind.updateHover();
        },
        .button => |b| {
            if (b.button == btn_left and b.state == .pressed and ind.pointer_in_pill) {
                if (Indicator.buttonAt(ind.pointer_pos[0], ind.pointer_pos[1])) |a| ind.action = a;
            }
        },
        else => {},
    }
}

// ---------------------------------------------------------------------------
// Painting

const red = [3]f64{ 0.898, 0.224, 0.208 };
const amber = [3]f64{ 0.992, 0.847, 0.208 };

fn paintFrame(ind: *Indicator, cr: *c.cairo_t, _: u32, _: u32) void {
    const s = ind.scale();
    const r = ind.region;
    if (ind.show_border) {
        // A 2 px dashed line whose inner edge is one pixel outside the region.
        const bw = @max(2.0, @round(2.0 * s));
        const inset = bw / 2.0 + 1.0;
        c.cairo_rectangle(cr, @as(f64, @floatFromInt(r.x)) - inset, @as(f64, @floatFromInt(r.y)) - inset, @as(f64, @floatFromInt(r.w)) + 2 * inset, @as(f64, @floatFromInt(r.h)) + 2 * inset);
        const dash = [2]f64{ 8 * s, 5 * s };
        c.cairo_set_dash(cr, &dash, 2, 0);
        c.cairo_set_line_width(cr, bw);
        const col = if (ind.paused) amber else red;
        c.cairo_set_source_rgba(cr, col[0], col[1], col[2], 0.95);
        c.cairo_stroke(cr);
        c.cairo_set_dash(cr, null, 0, 0);
    }
    if (ind.countdown) |d| {
        const cx = @as(f64, @floatFromInt(r.x)) + @as(f64, @floatFromInt(r.w)) / 2;
        const cy = @as(f64, @floatFromInt(r.y)) + @as(f64, @floatFromInt(r.h)) / 2;
        const rad = @max(12.0, @min(72.0 * s, @as(f64, @floatFromInt(@min(r.w, r.h))) / 2.0 - 4));
        c.cairo_arc(cr, cx, cy, rad, 0, 2 * std.math.pi);
        c.cairo_set_source_rgba(cr, 0.06, 0.06, 0.08, 0.72);
        c.cairo_fill(cr);
        var buf: [4]u8 = undefined;
        const txt = std.fmt.bufPrintSentinel(&buf, "{d}", .{d}, 0) catch return;
        c.cairo_select_font_face(cr, "sans-serif", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
        c.cairo_set_font_size(cr, rad * 1.15);
        var ext: c.cairo_text_extents_t = undefined;
        c.cairo_text_extents(cr, txt.ptr, &ext);
        c.cairo_move_to(cr, cx - ext.width / 2 - ext.x_bearing, cy - ext.height / 2 - ext.y_bearing);
        c.cairo_set_source_rgba(cr, 1, 1, 1, 1);
        c.cairo_show_text(cr, txt.ptr);
    }
}

fn paintPill(ind: *Indicator, cr: *c.cairo_t, bw: u32, _: u32) void {
    const s = @as(f64, @floatFromInt(bw)) / pill_wf;
    c.cairo_scale(cr, s, s);
    roundedRect(cr, 0.5, 0.5, pill_wf - 1, pill_hf - 1, (pill_hf - 1) / 2.0);
    c.cairo_set_source_rgba(cr, 0.08, 0.08, 0.10, 0.90);
    c.cairo_fill_preserve(cr);
    c.cairo_set_line_width(cr, 1);
    c.cairo_set_source_rgba(cr, 1, 1, 1, 0.12);
    c.cairo_stroke(cr);

    // Status dot.
    const col = if (ind.paused) amber else red;
    c.cairo_arc(cr, 20, pill_hf / 2.0, 6, 0, 2 * std.math.pi);
    c.cairo_set_source_rgba(cr, col[0], col[1], col[2], 1);
    c.cairo_fill(cr);

    // Elapsed time.
    var tbuf: [24]u8 = undefined;
    const t = ind.elapsed_s;
    const txt = if (t >= 3600)
        std.fmt.bufPrintSentinel(&tbuf, "{d}:{d:0>2}:{d:0>2}", .{ t / 3600, (t / 60) % 60, t % 60 }, 0) catch return
    else
        std.fmt.bufPrintSentinel(&tbuf, "{d}:{d:0>2}", .{ t / 60, t % 60 }, 0) catch return;
    c.cairo_select_font_face(cr, "monospace", c.CAIRO_FONT_SLANT_NORMAL, c.CAIRO_FONT_WEIGHT_BOLD);
    c.cairo_set_font_size(cr, 15);
    var fe: c.cairo_font_extents_t = undefined;
    c.cairo_font_extents(cr, &fe);
    c.cairo_move_to(cr, 34, pill_hf / 2.0 + (fe.ascent - fe.descent) / 2.0);
    c.cairo_set_source_rgba(cr, 1, 1, 1, if (ind.paused) 0.6 else 1);
    c.cairo_show_text(cr, txt.ptr);

    // Pause / resume.
    const px: f64 = pill_wf - 62;
    const cy: f64 = pill_hf / 2.0;
    if (ind.hover == .pause) {
        c.cairo_arc(cr, px, cy, 15, 0, 2 * std.math.pi);
        c.cairo_set_source_rgba(cr, 1, 1, 1, 0.16);
        c.cairo_fill(cr);
    }
    c.cairo_set_source_rgba(cr, 1, 1, 1, 0.95);
    if (ind.paused) {
        c.cairo_move_to(cr, px - 4, cy - 7);
        c.cairo_line_to(cr, px + 7, cy);
        c.cairo_line_to(cr, px - 4, cy + 7);
        c.cairo_close_path(cr);
        c.cairo_fill(cr);
    } else {
        c.cairo_rectangle(cr, px - 6, cy - 7, 4, 14);
        c.cairo_rectangle(cr, px + 2, cy - 7, 4, 14);
        c.cairo_fill(cr);
    }

    // Stop.
    const sx: f64 = pill_wf - 26;
    if (ind.hover == .stop) {
        c.cairo_arc(cr, sx, cy, 15, 0, 2 * std.math.pi);
        c.cairo_set_source_rgba(cr, 1, 1, 1, 0.16);
        c.cairo_fill(cr);
    }
    roundedRect(cr, sx - 7, cy - 7, 14, 14, 2.5);
    c.cairo_set_source_rgba(cr, red[0], red[1], red[2], 1);
    c.cairo_fill(cr);
}

fn roundedRect(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64, radius: f64) void {
    const rad = @min(radius, @min(w, h) / 2.0);
    const pi = std.math.pi;
    c.cairo_new_sub_path(cr);
    c.cairo_arc(cr, x + w - rad, y + rad, rad, -pi / 2.0, 0);
    c.cairo_arc(cr, x + w - rad, y + h - rad, rad, 0, pi / 2.0);
    c.cairo_arc(cr, x + rad, y + h - rad, rad, pi / 2.0, pi);
    c.cairo_arc(cr, x + rad, y + rad, rad, pi, 3.0 * pi / 2.0);
    c.cairo_close_path(cr);
}

// ---- tests ----

test "pill goes below, then above, then beside, else nowhere" {
    const out_w = 2560;
    const out_h = 1440;
    // Room below.
    try std.testing.expectEqual([2]i32{ 412, 710 }, placePill(out_w, out_h, .{ .x = 100, .y = 100, .w = 800, .h = 600 }, 176, 40, 10).?);
    // Touching the bottom: above.
    try std.testing.expectEqual([2]i32{ 412, 790 }, placePill(out_w, out_h, .{ .x = 100, .y = 840, .w = 800, .h = 600 }, 176, 40, 10).?);
    // Full height, room on the right.
    try std.testing.expectEqual([2]i32{ 910, 700 }, placePill(out_w, out_h, .{ .x = 100, .y = 0, .w = 800, .h = 1440 }, 176, 40, 10).?);
    // The whole output: nowhere.
    try std.testing.expect(placePill(out_w, out_h, .{ .x = 0, .y = 0, .w = 2560, .h = 1440 }, 176, 40, 10) == null);
}

test "logicalOuter rounds outwards" {
    const r = logicalOuter(.{ .x = 301, .y = 150, .w = 600, .h = 451 }, 1.5, 0);
    try std.testing.expectEqual(Rect{ .x = 200, .y = 100, .w = 401, .h = 301 }, r);
}
