const std = @import("std");
const zui = @import("../root.zig");
const App = zui.App;
const Id = zui.Id;
const Style = zui.Style;
const Backend = zui.Backend;

const DragMode = enum {
    char,
    word,
    line,
};

const Range = struct {
    start: usize,
    end: usize,
};

pub const TextInputState = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    /// Byte index always on a character boundary
    cursor: usize = 0,
    /// The other end of the selection. Equal to `cursor` when nothing is selected.
    anchor: usize = 0,
    scroll_x: f32 = 0,
    last_edit: f64 = 0,
    last_click: f64 = -1,
    /// 1 = single, 2 = double, 3 = triple click. Wraps back to 1 after 3.
    click_count: u8 = 0,
    /// How dragging extends the selection, set by the click that started it
    drag_mode: DragMode = .char,
    /// The word (or line) that was selected by the click, dragging grows from it
    drag_start: usize = 0,
    drag_end: usize = 0,

    pub fn init(alloc: std.mem.Allocator) TextInputState {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *TextInputState) void {
        self.buf.deinit(self.alloc);
    }

    /// Valid until the next edit
    pub fn text(self: *const TextInputState) []const u8 {
        return self.buf.items;
    }

    pub fn setText(self: *TextInputState, s: []const u8) void {
        self.buf.clearRetainingCapacity();
        self.buf.appendSlice(self.alloc, s) catch {};
        self.cursor = self.buf.items.len;
        self.anchor = self.cursor;
    }

    pub fn clear(self: *TextInputState) void {
        self.buf.clearRetainingCapacity();
        self.cursor = 0;
        self.anchor = 0;
        self.scroll_x = 0;
    }

    pub fn hasSelection(self: *const TextInputState) bool {
        return self.anchor != self.cursor;
    }

    pub fn selStart(self: *const TextInputState) usize {
        return @min(self.anchor, self.cursor);
    }

    pub fn selEnd(self: *const TextInputState) usize {
        return @max(self.anchor, self.cursor);
    }

    /// The selected text, empty when nothing is selected
    pub fn selection(self: *const TextInputState) []const u8 {
        return self.buf.items[self.selStart()..self.selEnd()];
    }
};

pub const Config = struct {
    placeholder: []const u8 = "",
    width: Style.Size = .grow,
    height: f32 = 34,
    font_size: u32 = 16,
    font_id: Backend.FontId = 0,
};

pub const Result = struct {
    changed: bool = false,
    submitted: bool = false,
};

const padding: f32 = 8;
const double_click_time: f64 = 0.35;
const triple_click_time: f64 = 0.70;

/// Swap for a palette color if you have one
const selection_color: Backend.Rgba = .{ .r = 60, .g = 110, .b = 200, .a = 140 };

/// The run of same-kind characters (word or whitespace) around byte index `idx`
fn wordRange(s: []const u8, idx: usize) Range {
    if (s.len == 0) return .{ .start = 0, .end = 0 };
    const at = @min(idx, s.len - 1);
    const space = isSpace(s[at]);
    var a = at;
    var b = at + 1;
    while (a > 0 and isSpace(s[a - 1]) == space) a -= 1;
    while (b < s.len and isSpace(s[b]) == space) b += 1;
    return .{ .start = a, .end = b };
}

fn prevBoundary(s: []const u8, i: usize) usize {
    var k = i;
    if (k == 0) return 0;
    k -= 1;
    while (k > 0 and (s[k] & 0xC0) == 0x80) k -= 1; // skip continuation bytes
    return k;
}

fn nextBoundary(s: []const u8, i: usize) usize {
    if (i >= s.len) return s.len;
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    return @min(s.len, i + n);
}

fn width(app: *App, s: []const u8, config: Config) f32 {
    if (s.len == 0) return 0;
    return app.backend.measureText(s, config.font_id, config.font_size, null).x;
}

/// Byte index whose left edge is closest to `x` (x relative to the start of the text).
fn indexAt(app: *App, s: []const u8, config: Config, x: f32) usize {
    var best: usize = 0;
    var best_d: f32 = @abs(x);
    var i: usize = 0;
    while (i < s.len) {
        i = nextBoundary(s, i);
        const d = @abs(width(app, s[0..i], config) - x);
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

fn child(id: Id, name: []const u8) Id {
    return .{ .hash = zui.hash(name, id.hash) };
}

fn removeRange(st: *TextInputState, start: usize, end: usize) void {
    st.buf.replaceRange(st.alloc, start, end - start, &[_]u8{}) catch {};
}

/// Removes the selected text. Returns true if there was something to remove.
fn deleteSelection(st: *TextInputState) bool {
    if (!st.hasSelection()) return false;
    const start = st.selStart();
    removeRange(st, start, st.selEnd());
    st.cursor = start;
    st.anchor = start;
    return true;
}

/// Moves the cursor, drops the selection unless `extend` is set (Shift held).
fn moveTo(st: *TextInputState, pos: usize, extend: bool) void {
    st.cursor = pos;
    if (!extend) st.anchor = pos;
}

/// Replaces the selection (if any) with `s`. `s` must be valid UTF-8.
fn insertText(st: *TextInputState, s: []const u8) bool {
    const deleted = deleteSelection(st);
    if (s.len == 0) return deleted;
    st.buf.insertSlice(st.alloc, st.cursor, s) catch return deleted;
    st.cursor += s.len;
    st.anchor = st.cursor;
    return true;
}

fn insertCodepoint(st: *TextInputState, cp: u21) bool {
    var tmp: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &tmp) catch return false;
    return insertText(st, tmp[0..n]);
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn copySelection(app: *App, st: *TextInputState) void {
    if (!st.hasSelection()) return;
    app.backend.setClipboard(st.selection());
}

fn paste(app: *App, st: *TextInputState) bool {
    const clip = app.backend.getClipboard(app.arena.allocator()) orelse return false;
    // newlines and other control characters would break a single line input
    for (clip) |*b| {
        if (b.* < 32 or b.* == 127) b.* = ' ';
    }
    if (!std.unicode.utf8ValidateSlice(clip)) return false;
    return insertText(st, clip);
}

fn handleInput(app: *App, st: *TextInputState, res: *Result) void {
    const ctrl = app.ctrl;
    const shift = app.shift;

    for (app.events.items) |ev| switch (ev) {
        .text => |cp| {
            if (!ctrl and cp >= 32 and cp != 127 and insertCodepoint(st, cp)) res.changed = true;
        },
        .key => |k| {
            if (!k.down) continue;

            if (ctrl) {
                switch (k.code) {
                    .a => {
                        st.anchor = 0;
                        st.cursor = st.buf.items.len;
                    },
                    .c => copySelection(app, st),
                    .x => {
                        copySelection(app, st);
                        if (deleteSelection(st)) res.changed = true;
                    },
                    .v => if (paste(app, st)) {
                        res.changed = true;
                    },
                    else => continue,
                }
            } else switch (k.code) {
                .backspace => {
                    if (deleteSelection(st)) {
                        res.changed = true;
                    } else if (st.cursor > 0) {
                        const p = prevBoundary(st.buf.items, st.cursor);
                        removeRange(st, p, st.cursor);
                        st.cursor = p;
                        st.anchor = p;
                        res.changed = true;
                    }
                },
                .delete => {
                    if (deleteSelection(st)) {
                        res.changed = true;
                    } else if (st.cursor < st.buf.items.len) {
                        removeRange(st, st.cursor, nextBoundary(st.buf.items, st.cursor));
                        res.changed = true;
                    }
                },
                .left => {
                    if (!shift and st.hasSelection()) {
                        moveTo(st, st.selStart(), false);
                    } else {
                        moveTo(st, prevBoundary(st.buf.items, st.cursor), shift);
                    }
                },
                .right => {
                    if (!shift and st.hasSelection()) {
                        moveTo(st, st.selEnd(), false);
                    } else {
                        moveTo(st, nextBoundary(st.buf.items, st.cursor), shift);
                    }
                },
                .home => moveTo(st, 0, shift),
                .end => moveTo(st, st.buf.items.len, shift),
                .enter, .kp_enter => res.submitted = true,
                .escape => app.focus = 0,
                else => continue,
            }
            st.last_edit = app.last_time; // restart the blink so the caret is visible
        },
        else => {},
    };
}

pub fn textInputImpl(app: *App, id: Id, st: *TextInputState, config: Config) Result {
    var res: Result = .{};
    const r = app.response(id);
    const focused = app.focus == id.hash;
    const rect = app.rectOf(id) orelse Backend.BoundingBox{ .x = 0, .y = 0, .w = 0, .h = 0 };

    // the buffer can be changed from outside (setText, clear)
    st.cursor = @min(st.cursor, st.buf.items.len);
    st.anchor = @min(st.anchor, st.buf.items.len);

    if (focused) {
        app.wants_text = true;
        handleInput(app, st, &res);
        st.cursor = @min(st.cursor, st.buf.items.len);
        st.anchor = @min(st.anchor, st.buf.items.len);
    }

    const local_x = app.mouse.x - rect.x - padding + st.scroll_x;
    if (app.pressed and r.hovered) {
        const idx = indexAt(app, st.buf.items, config, local_x);

        if (app.last_time - st.last_click < double_click_time) {
            st.click_count = if (st.click_count >= 3) 1 else st.click_count + 1;
        } else {
            st.click_count = 1;
        }
        st.last_click = app.last_time;

        switch (st.click_count) {
            1 => {
                st.drag_mode = .char;
                moveTo(st, idx, app.shift);
            },
            2 => {
                const w = wordRange(st.buf.items, idx);
                st.drag_mode = .word;
                st.drag_start = w.start;
                st.drag_end = w.end;
                st.anchor = w.start;
                st.cursor = w.end;
            },
            else => {
                st.drag_mode = .line;
                st.drag_start = 0;
                st.drag_end = st.buf.items.len;
                st.anchor = 0;
                st.cursor = st.buf.items.len;
            },
        }
        st.last_edit = app.last_time;
    } else if (r.held) {
        const idx = indexAt(app, st.buf.items, config, local_x);
        switch (st.drag_mode) {
            .char => st.cursor = idx,
            .word => {
                const w = wordRange(st.buf.items, idx);
                if (idx < st.drag_start) {
                    // dragging left of the original word
                    st.anchor = st.drag_end;
                    st.cursor = w.start;
                } else {
                    st.anchor = st.drag_start;
                    st.cursor = w.end;
                }
            },
            .line => {}, // the whole line stays selected
        }
        st.last_edit = app.last_time;
    }

    // keep the cursor visible inside the box
    const cursor_x = width(app, st.buf.items[0..st.cursor], config);
    const inner_w = @max(0, rect.w - 2 * padding);
    if (rect.w > 0) {
        if (width(app, st.buf.items, config) <= inner_w) {
            st.scroll_x = 0;
        } else {
            if (cursor_x - st.scroll_x > inner_w) st.scroll_x = cursor_x - inner_w;
            if (cursor_x < st.scroll_x) st.scroll_x = cursor_x;
        }
    }

    app.open(id, .{
        .dir = .x,
        .center = true,
        .clip = true,
        .interactive = true,
        .width = .init(config.width),
        .height = .init(.{ .fixed = config.height }),
        .padding = .init(padding),
        .bg = .animate(if (focused) app.palette.surface_overlay else app.palette.surface_raised, .fast),
        .scroll_offset = .{ .x = st.scroll_x, .y = 0 },
    });
    defer app.close();

    const caret_h = @as(f32, @floatFromInt(config.font_size)) * 1.2;

    // selection highlight, opened before the text so it is drawn behind it
    if (focused and st.hasSelection()) {
        const from_x = width(app, st.buf.items[0..st.selStart()], config);
        const to_x = width(app, st.buf.items[0..st.selEnd()], config);
        app.open(child(id, "selection"), .{
            .floating = true,
            .width = .init(.{ .fixed = to_x - from_x }),
            .height = .init(.{ .fixed = caret_h }),
            .delta_x = .init(padding + from_x - st.scroll_x),
            .delta_y = .init((config.height - caret_h) / 2),
            .bg = .init(selection_color),
        });
        app.close();
    }

    if (st.buf.items.len > 0) {
        app.text(child(id, "text"), st.buf.items, .{ .font_size = config.font_size, .font_id = config.font_id });
    } else if (config.placeholder.len > 0) {
        app.text(child(id, "hint"), config.placeholder, .{
            .font_size = config.font_size,
            .font_id = config.font_id,
            .font_color = .init(.{ .role = .text_dim }),
        });
    }

    // blinking caret
    const blink = @mod(app.last_time - st.last_edit, 1.0) < 0.6;
    if (focused and blink) {
        app.open(child(id, "caret"), .{
            .floating = true,
            .width = .init(.{ .fixed = 1.5 }),
            .height = .init(.{ .fixed = caret_h }),
            .delta_x = .init(padding + cursor_x - st.scroll_x),
            .delta_y = .init((config.height - caret_h) / 2),
            .bg = .init(app.palette.text),
        });
        app.close();
    }

    return res;
}
