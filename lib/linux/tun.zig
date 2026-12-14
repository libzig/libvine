const std = @import("std");
const linux = std.os.linux;
const VineError = @import("../common/error.zig").VineError;
const types = @import("../core/types.zig");

pub const TunConfig = struct {
    ifname: [16]u8 = @splat(0),
    local_address: types.VineAddress,
    prefix_len: u8,
    mtu: u16 = 1400,
};

pub const IFF_TUN: u16 = 0x0001;
pub const IFF_NO_PI: u16 = 0x1000;
const TUNSETIFF: u32 = 0x400454ca;
const SIOCSIFADDR: u32 = 0x8916;
const SIOCSIFNETMASK: u32 = 0x891c;
const SIOCSIFMTU: u32 = 0x8922;
const SIOCSIFFLAGS: u32 = 0x8914;
const SIOCGIFFLAGS: u32 = 0x8913;
const IFF_UP: u16 = 0x0001;
const IFF_RUNNING: u16 = 0x0040;

const IfreqData = extern union {
    flags: u16,
    addr: linux.sockaddr,
    addr_in: linux.sockaddr.in,
    mtu: i32,
    padding: [24]u8,
};

const KernelIfreq = extern struct {
    name: [16]u8,
    data: IfreqData,
};

pub const TunDevice = struct {
    fd: i32 = -1,
    ifname: [16]u8 = @splat(0),
    config: ?TunConfig = null,
    live: bool = false,
    rx_buffer: []const u8 = &.{},
    tx_buffer: []const u8 = &.{},

    /// Open a real TUN device via /dev/net/tun.
    /// Requires CAP_NET_ADMIN.
    pub fn open() VineError!TunDevice {
        const open_rc = linux.open("/dev/net/tun", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        const fd: i32 = switch (linux.errno(open_rc)) {
            .SUCCESS => @intCast(open_rc),
            .NOENT => return VineError.LinuxUnavailable,
            .ACCES, .PERM => return VineError.LinuxPermissionDenied,
            else => return VineError.LinuxUnavailable,
        };

        var ifr: KernelIfreq = std.mem.zeroes(KernelIfreq);
        ifr.data = .{ .flags = IFF_TUN | IFF_NO_PI };

        const rc = linux.ioctl(fd, TUNSETIFF, @intFromPtr(&ifr));
        if (@as(isize, @bitCast(rc)) < 0) {
            _ = linux.close(fd);
            return VineError.LinuxUnavailable;
        }

        return .{ .fd = fd, .ifname = ifr.name, .live = true };
    }

    /// Open a stub TUN device for testing (no syscalls).
    pub fn openStub() TunDevice {
        return .{ .fd = 1, .live = false };
    }

    pub fn configure(self: *TunDevice, request: IfReq) void {
        self.ifname = request.name;
    }

    pub fn close(self: *TunDevice) void {
        if (self.live and self.fd >= 0) {
            _ = linux.close(self.fd);
        }
        self.fd = -1;
        self.live = false;
        self.rx_buffer = &.{};
        self.tx_buffer = &.{};
    }

    pub fn applyConfig(self: *TunDevice, config: TunConfig) void {
        self.ifname = config.ifname;
        self.config = config;

        if (!self.live or self.fd < 0) return;

        self.applyAddress(config) catch {};
        self.applyMtu(config.mtu) catch {};
        self.bringUp() catch {};
    }

    fn openInetSocket() ?i32 {
        const rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        return @intCast(rc);
    }

    fn applyAddress(self: *TunDevice, config: TunConfig) !void {
        const sock = openInetSocket() orelse return;
        defer _ = linux.close(sock);

        const addr_bytes = config.local_address.octets;

        // Set address
        var ifr_addr: KernelIfreq = std.mem.zeroes(KernelIfreq);
        ifr_addr.name = self.ifname;
        var sa: linux.sockaddr.in = std.mem.zeroes(linux.sockaddr.in);
        sa.family = linux.AF.INET;
        sa.addr = @bitCast(addr_bytes);
        ifr_addr.data = .{ .addr_in = sa };
        _ = linux.ioctl(sock, SIOCSIFADDR, @intFromPtr(&ifr_addr));

        // Set netmask
        var ifr_mask: KernelIfreq = std.mem.zeroes(KernelIfreq);
        ifr_mask.name = self.ifname;
        var mask_sa: linux.sockaddr.in = std.mem.zeroes(linux.sockaddr.in);
        mask_sa.family = linux.AF.INET;
        const mask: u32 = if (config.prefix_len >= 32) 0xFFFFFFFF else ~(@as(u32, 0)) << @intCast(32 - config.prefix_len);
        mask_sa.addr = @bitCast(std.mem.nativeToBig(u32, mask));
        ifr_mask.data = .{ .addr_in = mask_sa };
        _ = linux.ioctl(sock, SIOCSIFNETMASK, @intFromPtr(&ifr_mask));
    }

    fn applyMtu(self: *TunDevice, mtu: u16) !void {
        const sock = openInetSocket() orelse return;
        defer _ = linux.close(sock);

        var ifr: KernelIfreq = std.mem.zeroes(KernelIfreq);
        ifr.name = self.ifname;
        ifr.data = .{ .mtu = @intCast(mtu) };
        _ = linux.ioctl(sock, SIOCSIFMTU, @intFromPtr(&ifr));
    }

    fn bringUp(self: *TunDevice) !void {
        const sock = openInetSocket() orelse return;
        defer _ = linux.close(sock);

        var ifr: KernelIfreq = std.mem.zeroes(KernelIfreq);
        ifr.name = self.ifname;
        _ = linux.ioctl(sock, SIOCGIFFLAGS, @intFromPtr(&ifr));
        ifr.data = .{ .flags = ifr.data.flags | IFF_UP | IFF_RUNNING };
        _ = linux.ioctl(sock, SIOCSIFFLAGS, @intFromPtr(&ifr));
    }

    /// In-memory test helpers (used by forwarder and tun_runtime tests)
    pub fn loadReadBuffer(self: *TunDevice, buffer: []const u8) void {
        self.rx_buffer = buffer;
    }

    pub fn readPacket(self: *TunDevice) ?[]const u8 {
        if (self.rx_buffer.len == 0) return null;
        defer self.rx_buffer = &.{};
        return self.rx_buffer;
    }

    pub fn writePacket(self: *TunDevice, packet: []const u8) void {
        self.tx_buffer = packet;
    }

    /// Read a packet from the real TUN fd (blocking).
    pub fn readInto(self: *TunDevice, buf: []u8) VineError!usize {
        if (self.fd < 0) return VineError.TransportClosed;
        const rc = linux.read(self.fd, buf.ptr, buf.len);
        if (linux.errno(rc) != .SUCCESS) {
            return VineError.TransportUnavailable;
        }
        return rc;
    }

    /// Write a packet to the real TUN fd.
    pub fn writeFrom(self: *TunDevice, packet: []const u8) VineError!usize {
        if (self.fd < 0) return VineError.TransportClosed;
        const rc = linux.write(self.fd, packet.ptr, packet.len);
        if (linux.errno(rc) != .SUCCESS) {
            return VineError.TransportUnavailable;
        }
        return rc;
    }
};

pub const IfReq = struct {
    name: [16]u8 = @splat(0),
    flags: u16 = 0,
};

pub fn mapOpenError(errno: u16) VineError {
    return switch (errno) {
        2 => VineError.LinuxUnavailable,
        13 => VineError.LinuxPermissionDenied,
        else => VineError.LinuxUnavailable,
    };
}

test "tun open error mapping and configuration work" {
    const testing = @import("std").testing;

    try testing.expectEqual(VineError.LinuxUnavailable, mapOpenError(2));
    try testing.expectEqual(VineError.LinuxPermissionDenied, mapOpenError(13));

    var device = TunDevice.openStub();
    var ifreq = IfReq{};
    ifreq.name[0] = 'v';
    ifreq.name[1] = 'n';
    ifreq.flags = IFF_TUN | IFF_NO_PI;
    device.configure(ifreq);
    try testing.expectEqual(@as(u8, 'v'), device.ifname[0]);

    const config = TunConfig{
        .ifname = ifreq.name,
        .local_address = types.VineAddress.init(.{ 10, 1, 0, 1 }),
        .prefix_len = 24,
        .mtu = 1400,
    };
    device.applyConfig(config);
    try testing.expectEqual(@as(u16, 1400), device.config.?.mtu);
}

test "tun stub lifecycle" {
    const testing = @import("std").testing;

    var device = TunDevice.openStub();
    try testing.expectEqual(@as(i32, 1), device.fd);
    try testing.expect(!device.live);

    device.close();
    try testing.expectEqual(@as(i32, -1), device.fd);

    device = TunDevice.openStub();
    try testing.expectEqual(@as(i32, 1), device.fd);
    device.close();
}

test "tun open returns permission error without CAP_NET_ADMIN" {
    // In CI/test environments without CAP_NET_ADMIN, open() should return
    // a permission or unavailable error rather than panicking.
    const result = TunDevice.open();
    if (result) |*device| {
        var dev = device.*;
        dev.close();
    } else |err| {
        const testing = @import("std").testing;
        try testing.expect(err == VineError.LinuxUnavailable or
            err == VineError.LinuxPermissionDenied);
    }
}
