const std = @import("std");
const libmesh = @import("libmesh");
const types = @import("../core/types.zig");
const adapter_types = @import("libmesh_adapter.zig");

const CandidatePeer = adapter_types.CandidatePeer;
const ReachabilityPlan = adapter_types.ReachabilityPlan;
const SessionHandle = adapter_types.SessionHandle;

const NodeId = libmesh.Foundation.NodeId;
const KeyPair = libmesh.Foundation.KeyPair;
const MeshError = libmesh.common.errors.MeshError;
const InMemoryStore = libmesh.discovery.store.InMemoryStore;
const PeerRecord = libmesh.peer.peer_record.PeerRecord;
const PublishedEndpoint = libmesh.peer.endpoint.PublishedEndpoint;
const RelayHint = libmesh.peer.relay_hint.RelayHint;

/// Live adapter that calls real libmesh discovery and routing APIs.
pub const LiveMeshAdapter = struct {
    allocator: std.mem.Allocator,
    store: *InMemoryStore,
    local_key_pair: KeyPair,
    next_session_id: u64 = 1,

    pub fn init(
        allocator: std.mem.Allocator,
        store: *InMemoryStore,
        local_key_pair: KeyPair,
    ) LiveMeshAdapter {
        return .{
            .allocator = allocator,
            .store = store,
            .local_key_pair = local_key_pair,
        };
    }

    /// Publish our own peer record to the store.
    pub fn publishSelf(self: *LiveMeshAdapter, record: PeerRecord, now_ms: u64) !void {
        try libmesh.api.publishSelf(
            self.store,
            self.local_key_pair.public_key,
            record,
            now_ms,
        );
    }

    /// Lookup a peer by NodeId and return it as a CandidatePeer.
    pub fn resolvePeerByNodeId(self: *LiveMeshAdapter, node_id: NodeId) ?CandidatePeer {
        const record = libmesh.api.lookupPeer(
            self.store,
            self.local_key_pair.public_key,
            node_id,
        ) catch return null;
        _ = record;

        return .{
            .peer_id = types.PeerId.init(node_id.toBytes()),
            .node_id = node_id,
        };
    }

    /// Lookup a peer by PeerId (which is derived from NodeId bytes).
    pub fn resolvePeerByIdentity(self: *LiveMeshAdapter, peer_id: types.PeerId) ?CandidatePeer {
        const node_id = NodeId{ .bytes = peer_id.bytes };
        return self.resolvePeerByNodeId(node_id);
    }

    /// Resolve reachability for a peer using libmesh routing.
    pub fn resolveReachability(self: *LiveMeshAdapter, peer_id: types.PeerId) ?ReachabilityPlan {
        const node_id = NodeId{ .bytes = peer_id.bytes };
        const record = libmesh.api.lookupPeer(
            self.store,
            self.local_key_pair.public_key,
            node_id,
        ) catch return null;

        const candidate = CandidatePeer{
            .peer_id = peer_id,
            .node_id = node_id,
        };

        // Build route candidates from the peer record
        const has_direct_endpoints = record.endpoints.len > 0;
        const has_relay_hints = record.relay_hints.len > 0;

        if (has_direct_endpoints) {
            return .{ .direct = candidate };
        } else if (has_relay_hints) {
            return .{ .relay = candidate };
        }
        return null;
    }

    /// Open a session to a peer.
    pub fn openSession(self: *LiveMeshAdapter, peer_id: types.PeerId) ?SessionHandle {
        const plan = self.resolveReachability(peer_id) orelse return null;
        const session_id = self.next_session_id;
        self.next_session_id += 1;
        return .{
            .peer_id = peer_id,
            .session_id = .{ .value = session_id },
            .plan = plan,
        };
    }
};

test "LiveMeshAdapter publishes and resolves peers via real libmesh store" {
    const allocator = std.testing.allocator;

    var store = InMemoryStore.init(allocator);
    defer store.deinit();

    const kp_local = try KeyPair.fromSeed([_]u8{0xe1} ** 32);
    const kp_remote = try KeyPair.fromSeed([_]u8{0xe2} ** 32);

    var adapter = LiveMeshAdapter.init(allocator, &store, kp_local);

    // Publish remote peer
    const ep = PublishedEndpoint{ .host = "10.0.0.5", .port = 4433 };
    const remote_node = NodeId.fromPublicKey(kp_remote.public_key);

    var record = PeerRecord{
        .node_id = remote_node,
        .published_at_ms = 100,
        .expires_at_ms = 5000,
        .endpoints = &.{ep},
        .relay_hints = &.{},
    };
    try record.sign(allocator, kp_remote);

    // Publish using the remote key (the store requires the signer to match)
    try store.publish(record, kp_remote.public_key, 200);

    // Resolve via adapter
    const remote_peer_id = types.PeerId.init(remote_node.toBytes());
    const candidate = adapter.resolvePeerByIdentity(remote_peer_id);
    try std.testing.expect(candidate != null);
    try std.testing.expect(candidate.?.peer_id.eql(remote_peer_id));

    // Reachability should be direct (has endpoints)
    const plan = adapter.resolveReachability(remote_peer_id);
    try std.testing.expect(plan != null);
    try std.testing.expectEqual(ReachabilityPlan.Mode.direct, plan.?.mode());
}

test "LiveMeshAdapter returns null for unknown peers" {
    const allocator = std.testing.allocator;

    var store = InMemoryStore.init(allocator);
    defer store.deinit();

    const kp = try KeyPair.fromSeed([_]u8{0xe3} ** 32);
    var adapter = LiveMeshAdapter.init(allocator, &store, kp);

    const unknown_id = types.PeerId.init([_]u8{0xff} ** types.peer_id_len);
    try std.testing.expect(adapter.resolvePeerByIdentity(unknown_id) == null);
    try std.testing.expect(adapter.resolveReachability(unknown_id) == null);
    try std.testing.expect(adapter.openSession(unknown_id) == null);
}

test "LiveMeshAdapter opens sessions with incrementing IDs" {
    const allocator = std.testing.allocator;

    var store = InMemoryStore.init(allocator);
    defer store.deinit();

    const kp_local = try KeyPair.fromSeed([_]u8{0xe4} ** 32);
    const kp_remote = try KeyPair.fromSeed([_]u8{0xe5} ** 32);

    var adapter = LiveMeshAdapter.init(allocator, &store, kp_local);

    const remote_node = NodeId.fromPublicKey(kp_remote.public_key);
    const ep = PublishedEndpoint{ .host = "10.0.0.6", .port = 4433 };
    var record = PeerRecord{
        .node_id = remote_node,
        .published_at_ms = 100,
        .expires_at_ms = 5000,
        .endpoints = &.{ep},
        .relay_hints = &.{},
    };
    try record.sign(allocator, kp_remote);
    try store.publish(record, kp_remote.public_key, 200);

    const remote_peer_id = types.PeerId.init(remote_node.toBytes());
    const s1 = adapter.openSession(remote_peer_id).?;
    const s2 = adapter.openSession(remote_peer_id).?;
    try std.testing.expectEqual(@as(u64, 1), s1.session_id.value);
    try std.testing.expectEqual(@as(u64, 2), s2.session_id.value);
}

test "LiveMeshAdapter resolves relay plan when no direct endpoints" {
    const allocator = std.testing.allocator;

    var store = InMemoryStore.init(allocator);
    defer store.deinit();

    const kp_local = try KeyPair.fromSeed([_]u8{0xe6} ** 32);
    const kp_remote = try KeyPair.fromSeed([_]u8{0xe7} ** 32);

    var adapter = LiveMeshAdapter.init(allocator, &store, kp_local);

    const remote_node = NodeId.fromPublicKey(kp_remote.public_key);
    const hint = RelayHint{ .relay_id = "relay-x", .relay_address = "relay.example.com:4433" };
    var record = PeerRecord{
        .node_id = remote_node,
        .published_at_ms = 100,
        .expires_at_ms = 5000,
        .endpoints = &.{},
        .relay_hints = &.{hint},
    };
    try record.sign(allocator, kp_remote);
    try store.publish(record, kp_remote.public_key, 200);

    const remote_peer_id = types.PeerId.init(remote_node.toBytes());
    const plan = adapter.resolveReachability(remote_peer_id);
    try std.testing.expect(plan != null);
    try std.testing.expectEqual(ReachabilityPlan.Mode.relay, plan.?.mode());
}
