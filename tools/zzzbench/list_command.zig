//! `zzzbench devices`, `models` and `engines`: one inventory each, as a table
//! or as JSON, printed and done.
//!
//! Each returns the status the process ends with. What went wrong is on
//! stderr by then.

const std = @import("std");

const catalog = @import("discovery/catalog.zig");
const cli = @import("cli.zig");
const compare_command = @import("compare_command.zig");
const device_picker = @import("device_picker.zig");
const discovery_setup = @import("discovery/setup.zig");
const engine_manifest = @import("engine_manifest.zig");
const engine_registry = @import("engine_registry.zig");
const model_catalog = @import("model_catalog.zig");
const open_devices = @import("open_devices.zig");
const ssh_checks = @import("discovery/ssh_checks.zig");
const ssh_config = @import("discovery/ssh_config.zig");
const ssh_discovery = @import("discovery/ssh.zig");

pub fn devices(init: std.process.Init, list: cli.DeviceList) cli.ExitStatus {
    writeDevices(init.gpa, init.arena.allocator(), init.io, init.environ_map, list) catch |err| {
        open_devices.reportError(err, "");
        return .setup;
    };
    return .success;
}

pub fn models(init: std.process.Init, list: cli.ModelList) !cli.ExitStatus {
    const workspace_path = try std.process.currentPathAlloc(init.io, init.gpa);
    defer init.gpa.free(workspace_path);
    writeModels(init.gpa, init.arena.allocator(), init.io, workspace_path, init.environ_map, list.json) catch |err| {
        var reason_buf: [128]u8 = undefined;
        std.debug.print("zzzbench: model discovery failed: {s}\n", .{model_catalog.describeError(&reason_buf, err)});
        return .setup;
    };
    return .success;
}

pub fn engines(init: std.process.Init, list: cli.EngineList) cli.ExitStatus {
    var diagnostic: engine_manifest.Diagnostic = .{};
    writeEngines(init.gpa, init.arena.allocator(), init.io, init.environ_map, list, &diagnostic) catch |err| {
        compare_command.reportEngineRegistryError(err, diagnostic);
        return .setup;
    };
    return .success;
}

fn writeDevices(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    list: cli.DeviceList,
) !void {
    const ssh_hosts = try ssh_discovery.configuredHosts(gpa, arena, io, environ.get("HOME"), environ.get("XDG_CONFIG_HOME"));
    const config_hosts = try ssh_config.hosts(gpa, arena, io, environ.get("HOME"), environ.get("XDG_CONFIG_HOME"), ssh_hosts);
    var search_status = device_picker.SearchStatus.begin(discovery_setup.searchScope(list.platform, ssh_hosts.len + config_hosts.len > 0));
    defer search_status.clear();
    const inventory = try catalog.scan(gpa, arena, io, discovery_setup.catalogFilter(list.platform), ssh_hosts, config_hosts);
    const candidates = inventory.candidates;
    // A listing has no group to open: the SSH config hosts ssh reaches by
    // itself are asked now, a few at a time; those behind a ProxyCommand stay
    // unchecked, as they do until a launch.
    var checks = try ssh_checks.Checks.init(gpa, arena, io, candidates);
    defer checks.finish(candidates);
    checks.runNow(candidates, try catalog.configRows(arena, candidates));
    search_status.clear();
    var stdout_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
    if (list.json) {
        try catalog.writeJson(&stdout.interface, candidates);
    } else {
        try catalog.writeTable(&stdout.interface, candidates);
    }
    try stdout.interface.flush();
    if (inventory.unlisted.notice()) |notice| std.debug.print("zzzbench: {s}\n", .{notice});
}

fn writeModels(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    workspace_path: []const u8,
    environ: *const std.process.Environ.Map,
    json: bool,
) !void {
    const found = try model_catalog.scan(gpa, arena, io, .{
        .workspace_path = workspace_path,
        .home = environ.get("HOME"),
        .config_home = environ.get("XDG_CONFIG_HOME"),
    });
    var stdout_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
    if (json) try model_catalog.writeJson(&stdout.interface, found) else try model_catalog.writeTable(&stdout.interface, found);
    try stdout.interface.flush();
}

fn writeEngines(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    list: cli.EngineList,
    diagnostic: *engine_manifest.Diagnostic,
) !void {
    const manifests = try engine_registry.load(gpa, arena, io, .{
        .home = environ.get("HOME"),
        .config_home = environ.get("XDG_CONFIG_HOME"),
        .engine_dirs = list.engine_dirs.slice(),
    }, diagnostic);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    if (list.json) {
        try engine_registry.writeJson(&stdout.interface, manifests);
    } else {
        try engine_registry.writeTable(&stdout.interface, manifests);
    }
    try stdout.interface.flush();
}
