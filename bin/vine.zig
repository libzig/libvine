const std = @import("std");
const libvine = @import("libvine");
const version = "0.0.1";
pub const default_config_dir = "/etc/libvine";
pub const default_config_path = "/etc/libvine/vine.toml";
pub const default_state_dir = "/var/lib/libvine";
pub const default_identity_path = "/var/lib/libvine/identity";
pub const default_pidfile_path = "/run/libvine/vine.pid";
pub const default_runtime_state_path = "/run/libvine/state.json";
pub const default_log_path = "/var/log/libvine/vine.log";

const Command = enum {
    identity,
    config,
    daemon,
    doctor,
    up,
    down,
    status,
    peers,
    routes,
    sessions,
    counters,
    snapshot,
    ping,
    diagnostics,
};

pub fn main(init: std.process.Init.Minimal) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var arg_list: std.ArrayList([]const u8) = .empty;
    defer arg_list.deinit(allocator);
    var iter = std.process.Args.Iterator.init(init.args);
    while (iter.next()) |arg| {
        try arg_list.append(allocator, arg);
    }
    const args = arg_list.items;

    if (args.len <= 1 or isHelp(args[1])) {
        try printHelp();
        return;
    }

    if (isVersion(args[1])) {
        try printVersion();
        return;
    }

    const command = parseCommand(args[1]) orelse {
        std.debug.print("vine: unknown command '{s}'\n", .{args[1]});
        std.debug.print("Run 'vine help' for usage information\n", .{});
        std.process.exit(1);
    };
    dispatch(command, args[2..]) catch |err| {
        if (asVineError(err)) |vine_err| {
            const desc = libvine.common.error_mod.describe(vine_err);
            std.debug.print("vine: {s}\n", .{desc});
            std.process.exit(1);
        }
        return err;
    };
}

fn asVineError(err: anyerror) ?libvine.common.error_mod.VineError {
    inline for (@typeInfo(libvine.common.error_mod.VineError).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return @field(libvine.common.error_mod.VineError, name);
    }
    return null;
}

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "help") or
        std.mem.eql(u8, arg, "-h") or
        std.mem.eql(u8, arg, "--help");
}

fn isVersion(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "version") or
        std.mem.eql(u8, arg, "-v") or
        std.mem.eql(u8, arg, "--version");
}

fn printVersion() !void {
    std.debug.print("vine version {s}\n", .{version});
}

fn parseCommand(arg: []const u8) ?Command {
    if (std.mem.eql(u8, arg, "identity")) return .identity;
    if (std.mem.eql(u8, arg, "config")) return .config;
    if (std.mem.eql(u8, arg, "daemon")) return .daemon;
    if (std.mem.eql(u8, arg, "doctor")) return .doctor;
    if (std.mem.eql(u8, arg, "up")) return .up;
    if (std.mem.eql(u8, arg, "down")) return .down;
    if (std.mem.eql(u8, arg, "status")) return .status;
    if (std.mem.eql(u8, arg, "peers")) return .peers;
    if (std.mem.eql(u8, arg, "routes")) return .routes;
    if (std.mem.eql(u8, arg, "sessions")) return .sessions;
    if (std.mem.eql(u8, arg, "counters")) return .counters;
    if (std.mem.eql(u8, arg, "snapshot")) return .snapshot;
    if (std.mem.eql(u8, arg, "ping")) return .ping;
    if (std.mem.eql(u8, arg, "diagnostics")) return .diagnostics;
    return null;
}

fn dispatch(command: Command, args: []const []const u8) !void {
    switch (command) {
        .identity => try libvine.cli.identity.run(args, default_identity_path),
        .config => try libvine.cli.config.run(args, default_config_path),
        .daemon => try libvine.cli.daemon.run(args, default_config_path, .{
            .pidfile_path = default_pidfile_path,
            .state_path = default_runtime_state_path,
            .log_path = default_log_path,
        }),
        .doctor => try libvine.cli.doctor.run(args, default_config_path),
        .up => try libvine.cli.runtime.runUp(args, default_config_path),
        .down => try libvine.cli.runtime.runDown(args, default_pidfile_path),
        .status => try libvine.cli.runtime.runStatus(args, default_config_path, default_runtime_state_path),
        .peers => try libvine.cli.runtime.runPeers(args, default_config_path),
        .routes => try libvine.cli.runtime.runRoutes(args, default_config_path),
        .sessions => try libvine.cli.runtime.runSessions(args, default_config_path),
        .counters => try libvine.cli.runtime.runCounters(args, default_config_path),
        .snapshot => try libvine.cli.runtime.runSnapshot(args, default_config_path, default_runtime_state_path),
        .ping => try libvine.cli.runtime.runPing(args, default_config_path),
        .diagnostics => try libvine.cli.runtime.runDiagnostics(args, default_config_path, default_runtime_state_path),
    }
}

test "help and version flags parse correctly" {
    try std.testing.expect(isHelp("help"));
    try std.testing.expect(isHelp("-h"));
    try std.testing.expect(isHelp("--help"));
    try std.testing.expect(!isHelp("identity"));

    try std.testing.expect(isVersion("version"));
    try std.testing.expect(isVersion("-v"));
    try std.testing.expect(isVersion("--version"));
    try std.testing.expect(!isVersion("status"));
}

test "top level commands parse correctly" {
    try std.testing.expectEqual(Command.identity, parseCommand("identity").?);
    try std.testing.expectEqual(Command.config, parseCommand("config").?);
    try std.testing.expectEqual(Command.daemon, parseCommand("daemon").?);
    try std.testing.expectEqual(Command.doctor, parseCommand("doctor").?);
    try std.testing.expectEqual(Command.up, parseCommand("up").?);
    try std.testing.expectEqual(Command.down, parseCommand("down").?);
    try std.testing.expectEqual(Command.status, parseCommand("status").?);
    try std.testing.expectEqual(Command.peers, parseCommand("peers").?);
    try std.testing.expectEqual(Command.routes, parseCommand("routes").?);
    try std.testing.expectEqual(Command.sessions, parseCommand("sessions").?);
    try std.testing.expectEqual(Command.counters, parseCommand("counters").?);
    try std.testing.expectEqual(Command.snapshot, parseCommand("snapshot").?);
    try std.testing.expectEqual(Command.ping, parseCommand("ping").?);
    try std.testing.expectEqual(Command.diagnostics, parseCommand("diagnostics").?);
}

fn printHelp() !void {
    std.debug.print(
        \\vine - libvine VPN CLI
        \\
        \\USAGE:
        \\    vine <command> [options]
        \\
        \\COMMANDS:
        \\    help
        \\    version
        \\    identity
        \\    config
        \\    daemon
        \\    doctor
        \\    up
        \\    down
        \\    status
        \\    peers
        \\    routes
        \\    sessions
        \\    counters
        \\    snapshot
        \\    ping
        \\    diagnostics
        \\
        \\DEFAULT CONFIG:
        \\    {s}
        \\
        \\DEFAULT IDENTITY:
        \\    {s}
        \\
        \\DEFAULT DAEMON FILES:
        \\    pidfile: {s}
        \\    state:   {s}
        \\    log:     {s}
        \\
    , .{
        default_config_path,
        default_identity_path,
        default_pidfile_path,
        default_runtime_state_path,
        default_log_path,
    });
}
