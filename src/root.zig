const std = @import("std");

pub const App = @import("app.zig").App;
pub const Backend = @import("backend.zig");
pub const SdlBackend = @import("backend/sdl.zig");
pub const sdl3 = @import("sdl3");

pub const Style = @import("layout/style.zig");
pub const TextInputState = @import("widget/text_input.zig").TextInputState;
pub const none = std.math.maxInt(u32);

pub fn hash(s: []const u8, i: u32) u32 {
    return @truncate(std.hash.Wyhash.hash(i, s));
}

pub const Id = struct {
    hash: u32,
    pub fn id(s: []const u8) Id {
        return .{ .hash = hash(s, 0) };
    }
    pub fn idId(s: []const u8, i: u32) Id {
        return .{ .hash = hash(s, i) };
    }
};
