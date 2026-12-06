const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const sdl3 = b.dependency("sdl3", .{
        .target = target,
        .optimize = .fast,

        // Lib options.
        .ext_clay = false,
        .ext_dear_imgui = false,
        .ext_image = true,
        .ext_mixer = true,
        .ext_net = true,
        .ext_shadercross = false,
        .ext_shadercross_dxc = false,
        .ext_ttf = true,
        .sdl_system_include_path = std.Build.LazyPath{
            .cwd_relative = "/home/zach/dev/emsdk/upstream/emscripten/cache/sysroot/include",
        },
        .c_sdl_preferred_linkage = .static,

        .image_enable_bmp = true,
        .image_enable_gif = false,
        .image_enable_jpg = true,
        .image_enable_lbm = false,
        .image_enable_pcx = false,
        .image_enable_png = true,
        .image_enable_pnm = false,
        .image_enable_qoi = false,
        .image_enable_svg = true,
        .image_enable_tga = false,
        .image_enable_xcf = false,
        .image_enable_xpm = false,
        .image_enable_xv = false,

        .mixer_shared = false,
        .net_shared = false,
    });

    const lib = b.addModule("zui", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    lib.addImport("sdl3", sdl3.module("sdl3"));

    const test_module = b.createModule(.{
        .root_source_file = b.path("test/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_module.addImport("zui", lib);

    const test_exe = b.addExecutable(.{
        .name = "test_app",
        .root_module = test_module,
    });
    b.installArtifact(test_exe);

    const run = b.addRunArtifact(test_exe);
    const run_step = b.step("run", "Run test app");
    run_step.dependOn(&run.step);
}
