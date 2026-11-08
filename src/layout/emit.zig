const std = @import("std");
const Backend = @import("../backend.zig");
const Node = @import("node.zig");

const Rect = Backend.BoundingBox;

fn withAlpha(color: Backend.Rgba, alpha: f32) Backend.Rgba {
    var output = color;
    output.a = @intFromFloat(@as(f32, @floatFromInt(color.a)) * std.math.clamp(alpha, 0, 1));
    return output;
}

fn push(alloc: std.mem.Allocator, cmds: *std.ArrayList(Backend.DrawCmd), cmd: Backend.DrawCmd) void {
    cmds.append(alloc, cmd) catch @panic("OOM");
}

fn overlaps(a: Rect, b: Rect) bool {
    return a.x < b.x + b.w and a.x + a.w > b.x and
        a.y < b.y + b.h and a.y + a.h > b.y;
}

fn intersect(a: Rect, b: Rect) Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
}

/// Nodes in creation order are also paint in order
pub fn run(
    n: []const Node,
    alloc: std.mem.Allocator,
    cmds: *std.ArrayList(Backend.DrawCmd),
    screen_size: Backend.Vec2,
) void {
    var clip_ends: [16]u32 = undefined;
    var clip_rects: [16]Rect = undefined;
    var depth: usize = 0;
    const screen = Rect{ .x = 0, .y = 0, .w = screen_size.x, .h = screen_size.y };

    var i: usize = 0;
    while (i < n.len) {
        const nd = n[i];

        while (depth > 0 and clip_ends[depth - 1] <= i) {
            depth -= 1;
            push(alloc, cmds, .clip_pop);
        }

        const view = if (depth > 0) clip_rects[depth - 1] else screen;

        if (nd.alpha <= 0 or !overlaps(nd.rect, view)) {
            // skip clipping tree
            i = if (nd.style.clip) nd.end else i + 1;
            continue;
        }

        if (nd.style.bg.value.a > 0) push(alloc, cmds, .{ .rectangle = .{
            .bounding_box = nd.rect,
            .color = withAlpha(nd.style.bg.value, nd.alpha),
            .radius = nd.style.radius.value,
        } });

        if (nd.text) |str| push(alloc, cmds, .{ .text = .{
            .pos = .{ .x = nd.rect.x, .y = nd.rect.y },
            .str = str,
            .font_id = nd.font_id,
            .font_size = nd.font_size,
            .color = withAlpha(nd.color, nd.alpha),
        } });

        if (nd.tex) |t| push(alloc, cmds, .{ .image = .{
            .bounding_box = nd.rect,
            .tex = t,
            .tint = withAlpha(.{}, nd.alpha),
        } });

        if (nd.style.clip and depth < clip_ends.len) {
            push(alloc, cmds, .{ .clip_push = nd.rect });
            clip_ends[depth] = nd.end;
            clip_rects[depth] = intersect(nd.rect, view);
            depth += 1;
        }

        i += 1;
    }
    while (depth > 0) : (depth -= 1) push(alloc, cmds, .clip_pop);
}
