const App = @import("../app.zig").App;
const ScrollInfo = @import("../app.zig").ScrollInfo;
const Id = @import("../root.zig").Id;
const Style = @import("../layout/style.zig");
const Motion = @import("../animation/animation.zig").Motion;
const Palette = @import("../palette.zig");
const Backend = @import("../backend.zig");
const std = @import("std");

pub const Result = struct {
    changed: bool = false, // value was modified this frame
    pressed: bool = false, // grabbed this frame
    held: bool = false, // currently being dragged
    released: bool = false, // let go this frame
    hovered: bool = false,
};

pub fn Config(comptime T: type) type {
    return struct {
        base: Style = .{
            .interactive = true,
            .height = .init(.{ .fixed = 12 }),
            .width = .init(.grow),
        },
        min: T = 0,
        max: T,
        value: *T,

        slide_motion: Motion = .fast,
        color_motion: Motion = .fast,
        color_track: Palette.Color = .{ .role = .surface_overlay },
        color_normal: Palette.Color = .{ .role = .primary },
        color_hover: Palette.Color = .{ .role = .primary_hover },
        color_active: Palette.Color = .{ .role = .primary_active },
    };
}

fn toF64(v: anytype) f64 {
    return switch (@typeInfo(@TypeOf(v))) {
        .int, .comptime_int => @floatFromInt(v),
        .float, .comptime_float => @floatCast(v),
        else => @compileError("slider value must be an int or float"),
    };
}

fn fromF64(comptime T: type, f: f64, lo: T, hi: T) T {
    return switch (@typeInfo(T)) {
        .int => blk: {
            const c = std.math.clamp(@round(f), toF64(lo), toF64(hi));
            break :blk @intFromFloat(c);
        },
        .float => @floatCast(f),
        else => @compileError("slider value must be an int or float"),
    };
}

pub fn sliderImpl(app: *App, id_val: Id, comptime T: type, config: Config(T)) Result {
    const id = app.resolveId(id_val);
    const was_active = app.active == id;
    const r = app.response(id_val);
    var changed = false;
    var final_style = config.base;

    final_style.interactive = true;
    final_style.dir = .x;
    final_style.bg = .{
        .value = config.color_track.resolve(app.palette),
        .motion = config.color_motion,
    };

    const lo = toF64(config.min);
    const span = toF64(config.max) - lo;

    if (r.held and span > 0) {
        if (app.rectOf(id_val)) |rect| {
            if (rect.w > 0) {
                const t = std.math.clamp((app.mouse.x - rect.x) / rect.w, 0.0, 1.0);
                const new_value = fromF64(T, lo + t * span, config.min, config.max);
                if (config.value.* != new_value) {
                    config.value.* = new_value;
                    changed = true;
                }
            }
        }
    }

    app.open(id_val, final_style);

    const container_w = if (app.rectOf(id_val)) |rect| rect.w else 0;
    const percent: f32 = if (span > 0) @floatCast(std.math.clamp((toF64(config.value.*) - lo) / span, 0.0, 1.0)) else 0;
    const fill_w = percent * container_w;

    const fill_color = if (r.held) config.color_active.resolve(app.palette) else if (r.hovered) config.color_hover.resolve(app.palette) else config.color_normal.resolve(app.palette);

    const fill_motion: Motion = if (r.held) .none else config.slide_motion;

    if (fill_w > 0) {
        app.open(.idId("fill", id), .{
            .width = .animate(.{ .fixed = fill_w }, fill_motion),
            .height = .init(.grow),
            .bg = .animate(fill_color, config.color_motion),
        });
        app.close();
    }

    app.close();

    return .{
        .changed = changed,
        .pressed = r.hovered and app.pressed,
        .held = r.held,
        .released = was_active and app.released,
        .hovered = r.hovered,
    };
}
