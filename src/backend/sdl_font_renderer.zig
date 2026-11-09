const std = @import("std");
const sdl3 = @import("sdl3");
const ttf = sdl3.ttf;
const Backend = @import("../backend.zig");

const TextKey = struct { text: []const u8, font_size: u32, font_id: u64 };

const TextKeyContext = struct {
    pub fn hash(_: @This(), key: TextKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(key.text);
        h.update(std.mem.asBytes(&key.font_size));
        h.update(std.mem.asBytes(&key.font_id));
        return h.final();
    }
    pub fn eql(_: @This(), a: TextKey, b: TextKey) bool {
        return a.font_size == b.font_size and a.font_id == b.font_id and std.mem.eql(u8, a.text, b.text);
    }
};

const FontKey = struct { font_id: u64, font_size: u32 };

const CachedTexture = struct { texture: sdl3.render.Texture, w: f32, h: f32, last_used_frame: u64 };
const CachedMeasurement = struct { dims: Backend.Vec2, last_used_frame: u64 };

const TextureCache = std.HashMap(TextKey, CachedTexture, TextKeyContext, std.hash_map.default_max_load_percentage);
const MeasurementCache = std.HashMap(TextKey, CachedMeasurement, TextKeyContext, std.hash_map.default_max_load_percentage);

pub const FontRenderer = struct {
    pub const size_scale: f32 = 96.0 / 72.0;

    alloc: std.mem.Allocator,
    textures: TextureCache,
    measurements: MeasurementCache,
    /// path of the font file (owned by the caller, must outlive the renderer)
    id_to_path: std.AutoHashMap(u64, [:0]const u8),
    fonts: std.AutoHashMap(FontKey, ttf.Font),
    fallback_font_id: ?u64 = null,
    current_frame: u64 = 0,
    keys_to_remove: std.ArrayList(TextKey) = .empty,

    pub fn init(alloc: std.mem.Allocator) FontRenderer {
        return .{
            .alloc = alloc,
            .textures = .init(alloc),
            .measurements = .init(alloc),
            .id_to_path = .init(alloc),
            .fonts = .init(alloc),
        };
    }

    pub fn deinit(self: *FontRenderer) void {
        var it = self.textures.iterator();
        while (it.next()) |e| {
            e.value_ptr.texture.deinit();
            self.alloc.free(e.key_ptr.text);
        }
        var mit = self.measurements.iterator();
        while (mit.next()) |e| self.alloc.free(e.key_ptr.text);

        var fit = self.fonts.valueIterator();
        while (fit.next()) |f| f.deinit();

        self.fonts.deinit();
        self.id_to_path.deinit();
        self.textures.deinit();
        self.measurements.deinit();
        self.keys_to_remove.deinit(self.alloc);
    }

    /// Registers a font file (ttf/otf) under `font_id`.
    /// The first registered font is used as fallback for unknown ids.
    pub fn addFontFile(self: *FontRenderer, font_file: [*:0]const u8, font_id: Backend.FontId) void {
        const r = self.id_to_path.getOrPut(font_id) catch @panic("OOM");
        if (r.found_existing) {
            std.log.err("FontId {} already exists ({s})", .{ font_id, r.value_ptr.* });
            return;
        }
        r.value_ptr.* = std.mem.span(font_file);
        if (self.fallback_font_id == null) self.fallback_font_id = font_id;
    }

    fn getFont(self: *FontRenderer, font_size: u32, font_id: u64) !ttf.Font {
        const id = if (self.id_to_path.contains(font_id)) font_id else (self.fallback_font_id orelse return error.NoFontLoaded);
        const key = FontKey{ .font_id = id, .font_size = font_size };
        if (self.fonts.get(key)) |f| return f;

        const path = self.id_to_path.get(id).?;
        const px: f32 = @as(f32, @floatFromInt(font_size)) * size_scale;
        const font = try ttf.Font.init(path, px);
        errdefer font.deinit();
        try self.fonts.put(key, font);
        return font;
    }

    pub fn drawText(
        self: *FontRenderer,
        renderer: sdl3.render.Renderer,
        text: []const u8,
        font_size: u32,
        font_id: u64,
        color: Backend.Rgba,
        x: f32,
        y: f32,
    ) !void {
        if (text.len == 0 or font_size == 0) return;

        const key = TextKey{ .text = text, .font_size = font_size, .font_id = font_id };
        if (self.textures.getPtr(key)) |c| {
            c.last_used_frame = self.current_frame;
            blit(c.*, color, x, y);
            return;
        }

        const entry = try self.rasterize(renderer, text, font_size, font_id) orelse return;
        errdefer entry.texture.deinit();
        const owned = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(owned);
        try self.textures.put(
            .{ .text = owned, .font_size = font_size, .font_id = font_id },
            entry,
        );
        blit(entry, color, x, y);
    }

    pub fn measureText(self: *FontRenderer, text: []const u8, font_size: u32, font_id: u64) Backend.Vec2 {
        if (text.len == 0 or font_size == 0) return .{};

        const key = TextKey{ .text = text, .font_size = font_size, .font_id = font_id };
        if (self.measurements.getPtr(key)) |c| {
            c.last_used_frame = self.current_frame;
            return c.dims;
        }

        const font = self.getFont(font_size, font_id) catch return .{};
        // wrap width 0 = only break on '\n', same as a plain Pango layout
        const size = font.getStringSizeWrapped(text, 0) catch return .{};
        const dims = Backend.Vec2{ .x = @floatFromInt(size[0]), .y = @floatFromInt(size[1]) };

        const owned = self.alloc.dupe(u8, text) catch return dims;
        self.measurements.put(
            .{ .text = owned, .font_size = font_size, .font_id = font_id },
            .{ .dims = dims, .last_used_frame = self.current_frame },
        ) catch self.alloc.free(owned);
        return dims;
    }

    fn rasterize(
        self: *FontRenderer,
        renderer: sdl3.render.Renderer,
        text: []const u8,
        font_size: u32,
        font_id: u64,
    ) !?CachedTexture {
        const font = try self.getFont(font_size, font_id);

        const surface = try font.renderTextBlendedWrapped(
            text,
            .{ .r = 255, .g = 255, .b = 255, .a = 255 },
            0, // wrap width 0 = only break on '\n'
        );
        defer surface.deinit();

        const w = surface.getWidth();
        const h = surface.getHeight();
        if (w == 0 or h == 0) return null;

        const max_dim = 16384;
        if (w > max_dim or h > max_dim) {
            std.log.warn("text too large to rasterize: {}x{} (len={}, font_size={}, font_id={})", .{
                w, h, text.len, font_size, font_id,
            });
            return null;
        }

        const texture = try renderer.createTextureFromSurface(surface);
        errdefer texture.deinit();
        try texture.setScaleMode(.linear);
        try texture.setBlendMode(.blend);

        return .{
            .texture = texture,
            .w = @floatFromInt(w),
            .h = @floatFromInt(h),
            .last_used_frame = self.current_frame,
        };
    }

    fn blit(c: CachedTexture, color: Backend.Rgba, x: f32, y: f32) void {
        c.texture.setColorMod(color.r, color.g, color.b) catch {};
        c.texture.setAlphaMod(color.a) catch {};
        // renderer is bound to the texture, so the call goes through it
        const render = c.texture.getRenderer() catch unreachable;
        render.renderTexture(c.texture, null, .{ .x = x, .y = y, .w = c.w, .h = c.h }) catch {};
    }

    pub fn garbageCollect(self: *FontRenderer) void {
        self.current_frame +%= 1;
        if (self.current_frame % 600 != 0) return; // every ~10 s at 60 fps

        const ttl: u64 = 60 * 5;

        var tit = self.textures.iterator();
        while (tit.next()) |e| {
            if (self.current_frame - e.value_ptr.last_used_frame > ttl)
                self.keys_to_remove.append(self.alloc, e.key_ptr.*) catch return;
        }
        for (self.keys_to_remove.items) |k| {
            if (self.textures.fetchRemove(k)) |kv| {
                kv.value.texture.deinit();
                self.alloc.free(kv.key.text);
            }
        }
        self.keys_to_remove.clearRetainingCapacity();

        var mit = self.measurements.iterator();
        while (mit.next()) |e| {
            if (self.current_frame - e.value_ptr.last_used_frame > ttl)
                self.keys_to_remove.append(self.alloc, e.key_ptr.*) catch return;
        }
        for (self.keys_to_remove.items) |k| {
            if (self.measurements.fetchRemove(k)) |kv| self.alloc.free(kv.key.text);
        }
        self.keys_to_remove.clearRetainingCapacity();
    }
};
