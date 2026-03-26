const std = @import("std");
const libdice = @import("libdice");
const types = @import("../core/types.zig");
const mesh_adapter = @import("libmesh_adapter.zig");

/// Result of an ICE connectivity check for a peer connection.
pub const IceResult = struct {
    peer_id: types.PeerId,
    stream_id: u32,
    succeeded: bool,
    candidate_pair: ?CandidatePairInfo = null,
};

pub const CandidatePairInfo = struct {
    local_host: []const u8,
    local_port: u16,
    remote_host: []const u8,
    remote_port: u16,
};

/// Adapter bridging libdice ICE agent lifecycle into libvine's session layer.
///
/// Each peer connection attempt creates an ICE agent with one stream/component.
/// The adapter gathers local host candidates, applies remote candidates from
/// signaling, and reports connectivity check results.
pub const DiceAdapter = struct {
    allocator: std.mem.Allocator,
    agents: std.AutoHashMap(u64, AgentState),
    next_id: u64 = 1,

    const AgentState = struct {
        agent: libdice.Agent,
        peer_id: types.PeerId,
        stream_id: u32,
    };

    pub fn init(allocator: std.mem.Allocator) DiceAdapter {
        return .{
            .allocator = allocator,
            .agents = std.AutoHashMap(u64, AgentState).init(allocator),
        };
    }

    pub fn deinit(self: *DiceAdapter) void {
        var it = self.agents.valueIterator();
        while (it.next()) |state| {
            state.agent.deinit();
        }
        self.agents.deinit();
    }

    /// Create a new ICE agent for a peer connection attempt.
    /// Returns an agent ID for tracking.
    pub fn createAgent(self: *DiceAdapter, peer_id: types.PeerId) !u64 {
        const id = self.next_id;
        self.next_id += 1;

        var agent = libdice.Agent.init(self.allocator);
        errdefer agent.deinit();

        const stream_id = try agent.add_stream(1);

        try self.agents.put(id, .{
            .agent = agent,
            .peer_id = peer_id,
            .stream_id = stream_id,
        });

        return id;
    }

    /// Gather local host candidates for an agent.
    pub fn gatherCandidates(self: *DiceAdapter, agent_id: u64, local_addr: []const u8, local_port: u16) !libdice.AgentGatherSummary {
        const state = self.agents.getPtr(agent_id) orelse return error.NotFound;
        const stream = state.agent.get_stream(state.stream_id) orelse return error.NotFound;

        return stream.gather_host_candidates(local_addr, local_port);
    }

    /// Remove an agent after connection succeeds or fails.
    pub fn removeAgent(self: *DiceAdapter, agent_id: u64) void {
        if (self.agents.fetchRemove(agent_id)) |kv| {
            var state = kv.value;
            state.agent.deinit();
        }
    }

    /// Get the peer ID for a tracked agent.
    pub fn getPeerId(self: *const DiceAdapter, agent_id: u64) ?types.PeerId {
        const state = self.agents.get(agent_id) orelse return null;
        return state.peer_id;
    }

    /// Get the number of active ICE agents.
    pub fn activeAgentCount(self: *const DiceAdapter) usize {
        return self.agents.count();
    }
};

test "DiceAdapter creates and removes ICE agents" {
    const allocator = std.testing.allocator;
    var adapter = DiceAdapter.init(allocator);
    defer adapter.deinit();

    const peer_a = types.PeerId.init([_]u8{0xd1} ** types.peer_id_len);
    const peer_b = types.PeerId.init([_]u8{0xd2} ** types.peer_id_len);

    const id_a = try adapter.createAgent(peer_a);
    const id_b = try adapter.createAgent(peer_b);

    try std.testing.expectEqual(@as(usize, 2), adapter.activeAgentCount());
    try std.testing.expect(adapter.getPeerId(id_a).?.eql(peer_a));
    try std.testing.expect(adapter.getPeerId(id_b).?.eql(peer_b));

    adapter.removeAgent(id_a);
    try std.testing.expectEqual(@as(usize, 1), adapter.activeAgentCount());
    try std.testing.expect(adapter.getPeerId(id_a) == null);

    adapter.removeAgent(id_b);
    try std.testing.expectEqual(@as(usize, 0), adapter.activeAgentCount());
}

test "DiceAdapter agent IDs increment" {
    const allocator = std.testing.allocator;
    var adapter = DiceAdapter.init(allocator);
    defer adapter.deinit();

    const peer = types.PeerId.init([_]u8{0xd3} ** types.peer_id_len);
    const id1 = try adapter.createAgent(peer);
    const id2 = try adapter.createAgent(peer);
    try std.testing.expect(id2 > id1);
}

test "DiceAdapter removeAgent is idempotent" {
    const allocator = std.testing.allocator;
    var adapter = DiceAdapter.init(allocator);
    defer adapter.deinit();

    const peer = types.PeerId.init([_]u8{0xd4} ** types.peer_id_len);
    const id = try adapter.createAgent(peer);
    adapter.removeAgent(id);
    adapter.removeAgent(id); // second remove is a no-op
    try std.testing.expectEqual(@as(usize, 0), adapter.activeAgentCount());
}
