const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const webrtc = b.dependency("webrtc", .{ .target = target, .optimize = optimize });
    const media = b.dependency("media", .{ .target = target, .optimize = optimize });
    const media_formats = b.dependency("media_formats", .{ .target = target, .optimize = optimize });
    const protocols = b.dependency("media_protocols", .{ .target = target, .optimize = optimize });

    const common_mod = b.addModule("common", .{
        .root_source_file = b.path("common/common.zig"),
        .optimize = optimize,
        .target = target,
        .imports = &.{
            .{ .name = "media", .module = media.module("media") },
            .{ .name = "webrtc", .module = webrtc.module("webrtc") },
            .{ .name = "ivf", .module = media_formats.module("ivf") },
        },
    });

    const apps = &.{
        .{
            .name = "play_from_disk",
            .root_source_file = b.path("play-from-disk/main.zig"),
        },
        .{
            .name = "play_from_disk_renegotiation",
            .root_source_file = b.path("play-from-disk-renegotiation/main.zig"),
        },
        .{
            .name = "reflect",
            .root_source_file = b.path("reflect/main.zig"),
        },
        .{
            .name = "broadcast",
            .root_source_file = b.path("broadcast/main.zig"),
        },
        .{
            .name = "data_channels",
            .root_source_file = b.path("data-channels/main.zig"),
        },
        .{
            .name = "data_channels_flow_control",
            .root_source_file = b.path("data-channels-flow-control/main.zig"),
        },
        .{
            .name = "data_channels_flow_control_multi",
            .root_source_file = b.path("data-channels-flow-control-multi/main.zig"),
        },
        .{
            .name = "ice_restart",
            .root_source_file = b.path("ice-restart/main.zig"),
        },
    };

    const build_step = b.step("all", "Build all apps");

    inline for (apps) |app| {
        const exe = b.addExecutable(.{
            .name = app.name,
            .root_module = b.createModule(.{
                .root_source_file = app.root_source_file,
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "common", .module = common_mod },
                    .{ .name = "media", .module = media.module("media") },
                    .{ .name = "rtp", .module = protocols.module("rtp") },
                    .{ .name = "webrtc", .module = webrtc.module("webrtc") },
                    .{ .name = "ivf", .module = media_formats.module("ivf") },
                    .{ .name = "ice", .module = protocols.module("ice") },
                },
            }),
        });

        const run_step = b.step("run-" ++ app.name, "Run the app");

        const run_cmd = b.addRunArtifact(exe);
        run_step.dependOn(&run_cmd.step);

        run_cmd.step.dependOn(b.getInstallStep());
        run_cmd.addPassthruArgs();

        const install_step = b.step("install-" ++ app.name, "Install the app");
        install_step.dependOn(&b.addInstallArtifact(exe, .{}).step);

        build_step.dependOn(&exe.step);
    }
}
