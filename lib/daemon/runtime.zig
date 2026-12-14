const std = @import("std");

pub const DaemonPhase = enum {
    stopped,
    starting,
    running,
    stopping,
};

pub const RuntimePaths = struct {
    pidfile_path: []const u8,
    state_path: []const u8,
    log_path: []const u8,
};

pub const Runtime = struct {
    paths: RuntimePaths,
    phase: DaemonPhase = .stopped,
    config_path: ?[]const u8 = null,
    pid: ?std.process.Child.Id = null,
    last_startup_failure: ?StartupStep = null,
    startup_steps_completed: usize = 0,
    last_shutdown_failure: ?ShutdownStep = null,
    shutdown_steps_completed: usize = 0,

    pub fn runForeground(self: *Runtime, config_path: []const u8) !void {
        self.phase = .starting;
        self.config_path = config_path;
        try self.runStartupSequence(null);
        self.phase = .running;
    }

    pub fn startBackground(self: *Runtime, allocator: std.mem.Allocator, exe_path: []const u8, config_path: []const u8) !std.process.Child.Id {
        self.phase = .starting;
        self.config_path = config_path;
        try self.runStartupSequence(null);

        const argv = try buildBackgroundArgv(allocator, exe_path, config_path);
        defer allocator.free(argv);

        const io = std.Io.Threaded.global_single_threaded.io();
        const child = try std.process.spawn(io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });

        self.pid = child.id;
        self.phase = .running;
        return child.id.?;
    }

    pub fn stop(self: *Runtime) ShutdownError!void {
        self.phase = .stopping;
        try self.runShutdownSequence(null);
        self.phase = .stopped;
        self.pid = null;
    }

    pub fn snapshot(self: *const Runtime) Snapshot {
        return .{
            .phase = self.phase,
            .config_path = self.config_path,
            .pid = self.pid,
        };
    }

    pub fn writeStateFile(self: *const Runtime, allocator: std.mem.Allocator) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        try ensureParentDir(self.paths.state_path);
        const file = try std.Io.Dir.createFileAbsolute(io, self.paths.state_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer file.close(io);

        const phase_text = @tagName(self.phase);
        const config_path = self.config_path orelse "";
        const pid = self.pid orelse 0;
        const body = try std.fmt.allocPrint(
            allocator,
            "phase={s}\npid={d}\nconfig_path={s}\n",
            .{ phase_text, pid, config_path },
        );
        defer allocator.free(body);
        try file.writeStreamingAll(io, body);
    }

    pub fn writePidFile(self: *const Runtime, allocator: std.mem.Allocator) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        try ensureParentDir(self.paths.pidfile_path);
        const file = try std.Io.Dir.createFileAbsolute(io, self.paths.pidfile_path, .{ .truncate = true, .permissions = .fromMode(0o600) });
        defer file.close(io);

        const body = try std.fmt.allocPrint(allocator, "{d}\n", .{self.pid orelse 0});
        defer allocator.free(body);
        try file.writeStreamingAll(io, body);
    }

    pub fn removePidFile(self: *const Runtime) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.deleteFileAbsolute(io, self.paths.pidfile_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    pub fn runStartupSequence(self: *Runtime, fail_at: ?StartupStep) StartupError!void {
        self.last_startup_failure = null;
        self.startup_steps_completed = 0;

        inline for (std.meta.tags(StartupStep)) |step| {
            if (fail_at == step) {
                self.last_startup_failure = step;
                return StartupError.StartupFailed;
            }
            self.startup_steps_completed += 1;
        }
    }

    pub fn runShutdownSequence(self: *Runtime, fail_at: ?ShutdownStep) ShutdownError!void {
        self.last_shutdown_failure = null;
        self.shutdown_steps_completed = 0;

        inline for (std.meta.tags(ShutdownStep)) |step| {
            if (fail_at == step) {
                self.last_shutdown_failure = step;
                return ShutdownError.ShutdownFailed;
            }
            self.shutdown_steps_completed += 1;
        }
    }
};

pub const Snapshot = struct {
    phase: DaemonPhase,
    config_path: ?[]const u8,
    pid: ?std.process.Child.Id,
};

pub const StartupStep = enum {
    load_config,
    initialize_runtime_state,
    publish_startup_state,
};

pub const StartupError = error{
    StartupFailed,
};

pub const ShutdownStep = enum {
    drain_tun,
    close_sessions,
    persist_final_state,
};

pub const ShutdownError = error{
    ShutdownFailed,
};

pub fn init(paths: RuntimePaths) Runtime {
    return .{ .paths = paths };
}

pub fn buildBackgroundArgv(allocator: std.mem.Allocator, exe_path: []const u8, config_path: []const u8) ![]const []const u8 {
    const argv = try allocator.alloc([]const u8, 5);
    argv[0] = exe_path;
    argv[1] = "daemon";
    argv[2] = "run";
    argv[3] = "-c";
    argv[4] = config_path;
    return argv;
}

pub fn readStateFile(allocator: std.mem.Allocator, state_path: []const u8) !Snapshot {
    const io = std.Io.Threaded.global_single_threaded.io();
    const data = try std.Io.Dir.cwd().readFileAlloc(io, state_path, allocator, .limited(4096));
    defer allocator.free(data);

    var snapshot = Snapshot{
        .phase = .stopped,
        .config_path = null,
        .pid = null,
    };
    errdefer deinitSnapshot(allocator, &snapshot);
    var saw_phase = false;
    var saw_pid = false;
    var saw_config_path = false;

    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parts = std.mem.splitScalar(u8, line, '=');
        const key = parts.next() orelse continue;
        const value = parts.next() orelse continue;
        if (parts.next() != null) return error.InvalidStateFile;

        if (std.mem.eql(u8, key, "phase")) {
            if (saw_phase) return error.InvalidStateFile;
            saw_phase = true;
            snapshot.phase = parsePhase(value) orelse return error.InvalidStateFile;
        } else if (std.mem.eql(u8, key, "pid")) {
            if (saw_pid) return error.InvalidStateFile;
            saw_pid = true;
            const parsed = std.fmt.parseInt(std.process.Child.Id, value, 10) catch return error.InvalidStateFile;
            snapshot.pid = if (parsed == 0) null else parsed;
        } else if (std.mem.eql(u8, key, "config_path")) {
            if (saw_config_path) return error.InvalidStateFile;
            saw_config_path = true;
            snapshot.config_path = if (value.len == 0) null else try allocator.dupe(u8, value);
        } else {
            return error.InvalidStateFile;
        }
    }

    if (!saw_phase) return error.InvalidStateFile;

    return snapshot;
}

pub fn deinitSnapshot(allocator: std.mem.Allocator, snapshot: *Snapshot) void {
    if (snapshot.config_path) |path| allocator.free(path);
    snapshot.* = undefined;
}

pub fn readPidFile(allocator: std.mem.Allocator, pidfile_path: []const u8) !std.process.Child.Id {
    const io = std.Io.Threaded.global_single_threaded.io();
    const data = try std.Io.Dir.cwd().readFileAlloc(io, pidfile_path, allocator, .limited(64));
    defer allocator.free(data);

    return std.fmt.parseInt(std.process.Child.Id, std.mem.trim(u8, data, " \t\r\n"), 10);
}

pub fn requestShutdown(pid: std.process.Child.Id) !void {
    try std.posix.kill(pid, std.posix.SIG.TERM);
}

pub fn shutdownSignal() std.posix.SIG {
    return std.posix.SIG.TERM;
}

pub fn requestReload(pid: std.process.Child.Id) !void {
    try std.posix.kill(pid, std.posix.SIG.HUP);
}

pub fn reloadSignal() std.posix.SIG {
    return std.posix.SIG.HUP;
}

pub fn requestDiagnostics(pid: std.process.Child.Id) !void {
    try std.posix.kill(pid, std.posix.SIG.USR1);
}

pub fn diagnosticsSignal() std.posix.SIG {
    return std.posix.SIG.USR1;
}

fn parsePhase(value: []const u8) ?DaemonPhase {
    inline for (std.meta.tags(DaemonPhase)) |phase| {
        if (std.mem.eql(u8, value, @tagName(phase))) return phase;
    }
    return null;
}

fn ensureParentDir(path: []const u8) !void {
    const dirname = std.Io.Dir.path.dirname(path) orelse return;
    if (dirname.len == 0) return;

    const io = std.Io.Threaded.global_single_threaded.io();
    if (std.Io.Dir.path.isAbsolute(path)) {
        var root = try std.Io.Dir.openDirAbsolute(io, "/", .{});
        defer root.close(io);
        try root.createDirPath(io, dirname[1..]);
    } else {
        try std.Io.Dir.cwd().createDirPath(io, dirname);
    }
}

test "daemon runtime module captures paths and initial phase" {
    const runtime = init(.{
        .pidfile_path = "/run/libvine/vine.pid",
        .state_path = "/run/libvine/state.json",
        .log_path = "/var/log/libvine/vine.log",
    });

    try std.testing.expectEqual(DaemonPhase.stopped, runtime.phase);
    try std.testing.expectEqualStrings("/run/libvine/vine.pid", runtime.paths.pidfile_path);
}

test "daemon runtime enters running phase in foreground mode" {
    var runtime = init(.{
        .pidfile_path = "/run/libvine/vine.pid",
        .state_path = "/run/libvine/state.json",
        .log_path = "/var/log/libvine/vine.log",
    });

    try runtime.runForeground("/etc/libvine/vine.toml");

    try std.testing.expectEqual(DaemonPhase.running, runtime.phase);
    try std.testing.expectEqualStrings("/etc/libvine/vine.toml", runtime.config_path.?);
    try std.testing.expectEqual(@as(usize, 3), runtime.startup_steps_completed);
}

test "daemon runtime builds background argv from current executable and config" {
    const argv = try buildBackgroundArgv(std.testing.allocator, "/tmp/vine", "/etc/libvine/vine.toml");
    defer std.testing.allocator.free(argv);

    try std.testing.expectEqual(@as(usize, 5), argv.len);
    try std.testing.expectEqualStrings("/tmp/vine", argv[0]);
    try std.testing.expectEqualStrings("daemon", argv[1]);
    try std.testing.expectEqualStrings("run", argv[2]);
    try std.testing.expectEqualStrings("/etc/libvine/vine.toml", argv[4]);
}

test "daemon runtime stops from running state" {
    var runtime = init(.{
        .pidfile_path = "/run/libvine/vine.pid",
        .state_path = "/run/libvine/state.json",
        .log_path = "/var/log/libvine/vine.log",
    });

    try runtime.runForeground("/etc/libvine/vine.toml");
    try runtime.stop();

    try std.testing.expectEqual(DaemonPhase.stopped, runtime.phase);
    try std.testing.expectEqual(@as(usize, 3), runtime.shutdown_steps_completed);
}

test "daemon runtime writes and reads state snapshots" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);
    const state_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/state/runtime.state", .{tmp_path});
    defer std.testing.allocator.free(state_path);

    var runtime = init(.{
        .pidfile_path = "/run/libvine/vine.pid",
        .state_path = state_path,
        .log_path = "/var/log/libvine/vine.log",
    });
    try runtime.runForeground("/etc/libvine/vine.toml");
    runtime.pid = 4242;
    try runtime.writeStateFile(std.testing.allocator);

    var snapshot = try readStateFile(std.testing.allocator, state_path);
    defer deinitSnapshot(std.testing.allocator, &snapshot);

    try std.testing.expectEqual(DaemonPhase.running, snapshot.phase);
    try std.testing.expectEqual(@as(?std.process.Child.Id, 4242), snapshot.pid);
    try std.testing.expectEqualStrings("/etc/libvine/vine.toml", snapshot.config_path.?);
}

test "daemon runtime writes reads and removes pidfiles" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);
    const pidfile_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/run/vine.pid", .{tmp_path});
    defer std.testing.allocator.free(pidfile_path);

    var runtime = init(.{
        .pidfile_path = pidfile_path,
        .state_path = "/run/libvine/state.json",
        .log_path = "/var/log/libvine/vine.log",
    });
    runtime.pid = 31337;
    try runtime.writePidFile(std.testing.allocator);

    const pid = try readPidFile(std.testing.allocator, pidfile_path);
    try std.testing.expectEqual(@as(std.process.Child.Id, 31337), pid);

    try runtime.removePidFile();
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(std.testing.io, pidfile_path, .{}));
}

test "daemon runtime uses sigterm for clean shutdown requests" {
    try std.testing.expectEqual(std.posix.SIG.TERM, shutdownSignal());
}

test "daemon runtime defines reload and diagnostics signals" {
    try std.testing.expectEqual(std.posix.SIG.HUP, reloadSignal());
    try std.testing.expectEqual(std.posix.SIG.USR1, diagnosticsSignal());
}

test "daemon runtime reports bounded startup failures by step" {
    var runtime = init(.{
        .pidfile_path = "/run/libvine/vine.pid",
        .state_path = "/run/libvine/state.json",
        .log_path = "/var/log/libvine/vine.log",
    });

    try std.testing.expectError(
        StartupError.StartupFailed,
        runtime.runStartupSequence(.initialize_runtime_state),
    );
    try std.testing.expectEqual(StartupStep.initialize_runtime_state, runtime.last_startup_failure.?);
    try std.testing.expectEqual(@as(usize, 1), runtime.startup_steps_completed);
}

test "daemon runtime reports bounded shutdown failures by step" {
    var runtime = init(.{
        .pidfile_path = "/run/libvine/vine.pid",
        .state_path = "/run/libvine/state.json",
        .log_path = "/var/log/libvine/vine.log",
    });

    try std.testing.expectError(
        ShutdownError.ShutdownFailed,
        runtime.runShutdownSequence(.close_sessions),
    );
    try std.testing.expectEqual(ShutdownStep.close_sessions, runtime.last_shutdown_failure.?);
    try std.testing.expectEqual(@as(usize, 1), runtime.shutdown_steps_completed);
}

test "daemon state file rejects duplicates unknown keys and missing phase" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "dup.txt",
        .data = "phase=running\nphase=stopped\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "unknown.txt",
        .data = "phase=running\nbogus=yes\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "missing.txt",
        .data = "pid=9\nconfig_path=/etc/libvine/vine.toml\n",
    });

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const dup_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/dup.txt", .{root});
    defer std.testing.allocator.free(dup_path);
    const unknown_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/unknown.txt", .{root});
    defer std.testing.allocator.free(unknown_path);
    const missing_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/missing.txt", .{root});
    defer std.testing.allocator.free(missing_path);

    try std.testing.expectError(error.InvalidStateFile, readStateFile(std.testing.allocator, dup_path));
    try std.testing.expectError(error.InvalidStateFile, readStateFile(std.testing.allocator, unknown_path));
    try std.testing.expectError(error.InvalidStateFile, readStateFile(std.testing.allocator, missing_path));
}

test "daemon runtime full foreground start stop restart cycle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const pidfile = try std.fmt.allocPrint(std.testing.allocator, "{s}/vine.pid", .{root});
    defer std.testing.allocator.free(pidfile);
    const state = try std.fmt.allocPrint(std.testing.allocator, "{s}/vine.state", .{root});
    defer std.testing.allocator.free(state);
    const log_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/vine.log", .{root});
    defer std.testing.allocator.free(log_path);
    const config = try std.fmt.allocPrint(std.testing.allocator, "{s}/vine.toml", .{root});
    defer std.testing.allocator.free(config);

    var rt = Runtime{
        .paths = .{
            .pidfile_path = pidfile,
            .state_path = state,
            .log_path = log_path,
        },
    };

    // Start
    try std.testing.expectEqual(DaemonPhase.stopped, rt.phase);
    try rt.runForeground(config);
    try std.testing.expectEqual(DaemonPhase.running, rt.phase);
    try std.testing.expectEqualStrings(config, rt.config_path.?);

    // Snapshot while running
    const snap = rt.snapshot();
    try std.testing.expectEqual(DaemonPhase.running, snap.phase);

    // Stop
    try rt.stop();
    try std.testing.expectEqual(DaemonPhase.stopped, rt.phase);
    try std.testing.expectEqual(@as(?std.process.Child.Id, null), rt.pid);

    // Restart
    try rt.runForeground(config);
    try std.testing.expectEqual(DaemonPhase.running, rt.phase);
    try rt.stop();
    try std.testing.expectEqual(DaemonPhase.stopped, rt.phase);
}

test "daemon runtime state persists across write and read" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const state_path = try std.fmt.allocPrint(allocator, "{s}/state.txt", .{root});
    defer allocator.free(state_path);
    const config = try std.fmt.allocPrint(allocator, "{s}/vine.toml", .{root});
    defer allocator.free(config);

    var rt = Runtime{
        .paths = .{
            .pidfile_path = try std.fmt.allocPrint(allocator, "{s}/pid", .{root}),
            .state_path = state_path,
            .log_path = try std.fmt.allocPrint(allocator, "{s}/log", .{root}),
        },
    };
    defer allocator.free(rt.paths.pidfile_path);
    defer allocator.free(rt.paths.log_path);

    try rt.runForeground(config);
    try rt.writeStateFile(allocator);

    var snap = try readStateFile(allocator, state_path);
    defer deinitSnapshot(allocator, &snap);
    try std.testing.expectEqual(DaemonPhase.running, snap.phase);

    try rt.stop();
}
