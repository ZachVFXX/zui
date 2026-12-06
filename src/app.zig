const std = @import("std");
const Backend = @import("backend.zig");
const Style = @import("layout/style.zig");
const Node = @import("layout/node.zig");
const layout = @import("layout/layout.zig");
const emit = @import("layout/emit.zig");
const Animator = @import("animation/animator.zig").Animator;
const Id = @import("root.zig").Id;

const Palette = @import("palette.zig");
const Motion = Style.Motion;
const Axis = Style.Axis;
const Size = Style.Size;
const Prop = Style.Prop;
const none = Node.none;

const Button = @import("widget/button.zig");
const Scroll = @import("widget/scroll.zig");
const Slider = @import("widget/slider.zig");
const TextInput = @import("widget/text_input.zig");
const Text = @import("widget/text.zig");
const Image = @import("widget/image.zig");

pub const Response = struct { hovered: bool = false, held: bool = false, clicked: bool = false };

pub const ScrollInfo = struct {
    rect: Backend.BoundingBox = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    content_w: f32 = 0,
    content_h: f32 = 0,

    pub fn contains(self: ScrollInfo, p: Backend.Vec2) bool {
        return p.x >= self.rect.x and p.x < self.rect.x + self.rect.w and
            p.y >= self.rect.y and p.y < self.rect.y + self.rect.h;
    }
    pub fn maxY(self: ScrollInfo) f32 {
        return @max(0, self.content_h - self.rect.h);
    }
};

pub const App = struct {
    alloc: std.mem.Allocator,
    backend: Backend,

    nodes: std.ArrayList(Node) = .empty,
    stack: std.ArrayList(u32) = .empty,
    cmds: std.ArrayList(Backend.DrawCmd) = .empty,
    events: std.ArrayList(Backend.InputEvent) = .empty,

    /// Formatted strings live here until the frame is rendered
    arena: std.heap.ArenaAllocator,

    // input state
    mouse: Backend.Vec2 = .{ .x = 0, .y = 0 },
    mouse_delta: Backend.Vec2 = .{ .x = 0, .y = 0 },
    pressed: bool = false,
    released: bool = false,
    down: bool = false,

    ctrl: bool = false,
    shift: bool = false,

    // Mouse wheel delta for the current frame
    scroll_delta: Backend.Vec2 = .{ .x = 0, .y = 0 },
    // Map container node IDs to their current scroll state
    scroll_offsets: std.AutoHashMap(u32, Backend.Vec2),
    scroll_info: std.AutoHashMap(u32, ScrollInfo),

    prev_rects: std.AutoHashMap(u32, Backend.BoundingBox),

    id_stack: std.ArrayList(u32) = .empty,

    /// topmost interactive node under the mouse from last frame
    hot: u32 = 0,
    /// node that received the press
    active: u32 = 0,

    // time and animation
    delta_time: f32 = 0,
    last_time: f64 = 0,
    animator: Animator(Style) = .{},

    view_stack: std.ArrayList(Backend.BoundingBox) = .empty,

    /// True if anything has not settled yet, valid after `end()`
    animating: bool = false,

    /// Interactive node that received the last press (0 = none).
    focus: u32 = 0,
    /// True when a text widget had focus last frame. Use it to disable hotkeys.
    typing: bool = false,
    /// Set by text widgets while building, moved into `typing` next frame.
    wants_text: bool = false,

    // window
    window_size: Backend.Vec2,
    resized: bool = false,

    palette: Palette = .{},
    quit: bool = false,

    pub fn init(alloc: std.mem.Allocator, backend: Backend, palette: Palette) App {
        return .{
            .alloc = alloc,
            .backend = backend,
            .arena = .init(alloc),
            .scroll_offsets = .init(alloc),
            .scroll_info = .init(alloc),
            .window_size = backend.size(),
            .prev_rects = .init(alloc),
            .palette = palette,
        };
    }

    pub fn deinit(self: *App) void {
        self.prev_rects.deinit();
        self.scroll_offsets.deinit();
        self.scroll_info.deinit(); // TODO: deinit key value
        self.nodes.deinit(self.alloc);
        self.stack.deinit(self.alloc);
        self.cmds.deinit(self.alloc);
        self.events.deinit(self.alloc);
        self.view_stack.deinit(self.alloc);
        self.animator.deinit(self.alloc);
        self.arena.deinit();
    }

    pub fn beginLayout(self: *App) void {
        _ = self.arena.reset(.retain_capacity);
        self.nodes.clearRetainingCapacity();
        self.stack.clearRetainingCapacity();
        self.cmds.clearRetainingCapacity();
        self.events.clearRetainingCapacity();
        self.view_stack.clearRetainingCapacity();
        self.pressed = false;
        self.released = false;
        self.resized = false;
        self.animator.beginFrame(self.alloc);

        const t = self.backend.now();
        self.delta_time = @floatCast(@min(t - self.last_time, 0.1));
        self.last_time = t;

        self.scroll_delta = .{ .x = 0, .y = 0 };
        self.mouse_delta = .{ .x = 0, .y = 0 };

        self.typing = self.wants_text;
        self.wants_text = false;

        self.backend.pollEvents(self.alloc, &self.events);
        for (self.events.items) |ev| switch (ev) {
            .mouse_move => |p| {
                self.mouse_delta = .{ .x = p.x - self.mouse.x, .y = p.y - self.mouse.y };
                self.mouse = p;
            },
            .mouse_button => |m| if (m.button == .left) {
                if (m.down) {
                    self.pressed = true;
                    self.down = true;
                } else {
                    self.released = true;
                    self.down = false;
                }
            },
            .key => |k| switch (k.code) {
                .left_control, .right_control => self.ctrl = k.down,
                .left_shift, .right_shift => self.shift = k.down,
                else => {},
            },
            .resize => |size| {
                self.window_size = .{ .x = size.x, .y = size.y };
                self.resized = true;
            },
            .wheel => |wheel| {
                self.scroll_delta.x += wheel.x;
                self.scroll_delta.y += wheel.y;
            },
            .quit => self.quit = true,
            else => {},
        };

        if (self.pressed) self.focus = self.hot;
    }

    pub fn endLayout(self: *App) void {
        if (self.stack.items.len != 0) {
            for (self.stack.items) |n| {
                std.log.err("{} is not closed.", .{n});
            }
        }
        if (self.nodes.items.len > 0) {
            layout.run(self.nodes.items, self.window_size);

            self.prev_rects.clearRetainingCapacity();
            for (self.nodes.items) |n| {
                self.prev_rects.put(n.id, n.rect) catch {};
            }

            self.hitTest();
            self.measureScrolls();
            emit.run(self.nodes.items, self.alloc, &self.cmds, self.window_size);
        }
        self.animating = self.animator.any_running;
        if (self.released) self.active = 0;
        self.backend.render(self.cmds.items);
    }

    pub fn resolveId(_: *App, id_val: Id) u32 {
        return id_val.hash;
    }

    pub fn getFps(self: *App) f32 {
        return self.backend.getFps();
    }

    fn overlaps(a: Backend.BoundingBox, b: Backend.BoundingBox) bool {
        return a.x < b.x + b.w and a.x + a.w > b.x and
            a.y < b.y + b.h and a.y + a.h > b.y;
    }

    fn intersect(a: Backend.BoundingBox, b: Backend.BoundingBox) Backend.BoundingBox {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }

    fn currentView(self: *App) Backend.BoundingBox {
        if (self.view_stack.items.len > 0) return self.view_stack.getLast();
        return .{ .x = 0, .y = 0, .w = self.window_size.x, .h = self.window_size.y };
    }

    /// True if last frame this node was entirely outside the visible area
    /// Unknown (first frame) counts as visible
    fn wasCulled(self: *App, id: u32) bool {
        const r = self.prev_rects.get(id) orelse return false;
        return !overlaps(r, self.currentView());
    }

    fn measureScrolls(self: *App) void {
        const n = self.nodes.items;
        for (n) |nd| {
            if (!nd.style.scroll_x and !nd.style.scroll_y) continue;
            var cw: f32 = 0;
            var ch: f32 = 0;
            var c = nd.first;
            while (c != none) : (c = n[c].next) {
                const k = n[c];
                if (k.style.floating) continue;
                ch = @max(ch, k.rect.y + nd.style.scroll_offset.y + k.rect.h - nd.rect.y + nd.style.padding.value);
                cw = @max(cw, k.rect.x + nd.style.scroll_offset.x + k.rect.w - nd.rect.x + nd.style.padding.value);
            }
            self.scroll_info.put(nd.id, .{ .rect = nd.rect, .content_w = cw, .content_h = ch }) catch {};
        }
    }

    pub fn addFontFile(self: *App, font_file: [:0]const u8, font_id: Backend.FontId) void {
        self.backend.addFontFile(font_file, font_id);
    }

    /// Uses last frame hit-test so its valid before you open the node
    pub fn response(self: *App, id_val: Id) Response {
        const id = self.resolveId(id_val);
        const hovered = self.hot == id;
        if (hovered and self.pressed) self.active = id;
        return .{
            .hovered = hovered,
            .held = self.active == id and self.down,
            .clicked = self.released and self.active == id and hovered,
        };
    }

    /// Final rectangle of a node from the previous frame
    pub fn rectOf(self: *App, id_val: Id) ?Backend.BoundingBox {
        const id = self.resolveId(id_val);
        return self.prev_rects.get(id);
    }

    fn visibleAt(self: *App, i: usize, p: Backend.Vec2) bool {
        const n = self.nodes.items;
        var a = n[i].parent;
        while (a != none) : (a = n[a].parent) {
            if (!n[a].style.clip) continue;
            const r = n[a].rect;
            if (p.x < r.x or p.x >= r.x + r.w or p.y < r.y or p.y >= r.y + r.h) return false;
        }
        return true;
    }

    fn hitTest(self: *App) void {
        self.hot = 0;
        const n = self.nodes.items;
        var i: usize = n.len;
        while (i > 0) {
            i -= 1;
            const r = n[i].rect;
            if (n[i].style.interactive and
                self.mouse.x >= r.x and self.mouse.x < r.x + r.w and
                self.mouse.y >= r.y and self.mouse.y < r.y + r.h and
                self.visibleAt(i, self.mouse))
            {
                self.hot = n[i].id;
                break;
            }
        }
    }

    pub fn open(self: *App, id_val: Id, style: Style) void {
        const id = self.resolveId(id_val);
        const idx: u32 = @intCast(self.nodes.items.len);

        const culled = !self.resized and self.wasCulled(id);
        // Culled: use the target values directly, no tween and no hash lookup.
        const resolved = if (culled) style else self.animator.resolve(self.alloc, id, style, self.delta_time, self.resized);

        self.link(.{ .id = id, .style = resolved, .end = idx + 1 });
        self.stack.append(self.alloc, idx) catch @panic("OOM");

        if (style.clip) {
            const r = self.prev_rects.get(id) orelse self.currentView();
            self.view_stack.append(self.alloc, intersect(r, self.currentView())) catch {};
        }
    }

    pub fn close(self: *App) void {
        const idx = self.stack.pop().?;
        self.nodes.items[idx].end = @intCast(self.nodes.items.len);
        if (self.nodes.items[idx].style.clip) _ = self.view_stack.pop();
    }

    pub inline fn button(self: *App, id: Id, label: []const u8, config: Button.Config) bool {
        return Button.buttonImpl(self, id, label, config);
    }

    pub inline fn beginScroll(self: *App, id: Id, config: Scroll.Config) void {
        Scroll.beginScrollImpl(self, id, config);
    }

    pub inline fn endScroll(self: *App, id: Id) void {
        Scroll.endScrollImpl(self, id);
    }

    pub inline fn slider(self: *App, id: Id, comptime T: type, config: Slider.Config(T)) Slider.Result {
        return Slider.sliderImpl(self, id, T, config);
    }

    pub inline fn textInput(self: *App, id: Id, state: *TextInput.TextInputState, config: TextInput.Config) TextInput.Result {
        return TextInput.textInputImpl(self, id, state, config);
    }

    pub inline fn text(self: *App, id: Id, str: []const u8, config: Text.Config) void {
        self.link(Text.textImpl(self, id, str, config));
    }

    pub inline fn image(self: *App, id: Id, texture_id: Backend.TextureId, config: Style) void {
        self.link(Image.imgImp(self, id, texture_id, config));
    }

    /// Store the result string for one frame in the arena
    pub fn fmt(self: *App, comptime f: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), f, args) catch "?";
    }

    fn link(self: *App, node: Node) void {
        const idx: u32 = @intCast(self.nodes.items.len);
        var n = node;
        n.parent = if (self.stack.items.len > 0) self.stack.getLast() else none;
        self.nodes.append(self.alloc, n) catch @panic("OOM");
        if (n.parent != none) {
            const p = &self.nodes.items[n.parent];
            if (p.last == none) p.first = idx else self.nodes.items[p.last].next = idx;
            p.last = idx;
        }
    }
};
