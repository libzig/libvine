pub const VineError = error{
    InvalidNetworkId,
    InvalidVineAddress,
    InvalidVinePrefix,
    InvalidPeerId,
    InvalidMembershipEpoch,
    InvalidSessionId,
    InvalidControlMessage,
    ParseFailure,
    MessageTooLarge,
    VersionMismatch,
    NetworkMismatch,
    PeerMismatch,
    RouteNotFound,
    RouteConflict,
    RouteTableFull,
    SessionTableFull,
    MembershipTableFull,
    PolicyDenied,
    TransportUnavailable,
    TransportClosed,
    LinuxUnavailable,
    LinuxPermissionDenied,
};

pub const FailureDomain = enum {
    parsing,
    routing,
    policy,
    transport,
    linux,
};

pub fn mapFailure(domain: FailureDomain) VineError {
    return switch (domain) {
        .parsing => VineError.ParseFailure,
        .routing => VineError.RouteNotFound,
        .policy => VineError.PolicyDenied,
        .transport => VineError.TransportUnavailable,
        .linux => VineError.LinuxUnavailable,
    };
}

/// Describes a VineError for human-readable diagnostics.
pub fn describe(err: VineError) []const u8 {
    return switch (err) {
        VineError.InvalidNetworkId => "invalid or empty network ID",
        VineError.InvalidVineAddress => "malformed IPv4 overlay address",
        VineError.InvalidVinePrefix => "malformed overlay prefix (address/len)",
        VineError.InvalidPeerId => "invalid peer ID (must be 32 bytes)",
        VineError.InvalidMembershipEpoch => "invalid membership epoch",
        VineError.InvalidSessionId => "invalid session ID",
        VineError.InvalidControlMessage => "malformed control plane message",
        VineError.ParseFailure => "failed to parse input",
        VineError.MessageTooLarge => "message exceeds maximum payload size",
        VineError.VersionMismatch => "protocol version mismatch",
        VineError.NetworkMismatch => "peer belongs to a different network",
        VineError.PeerMismatch => "peer ID does not match expected",
        VineError.RouteNotFound => "no route to destination address",
        VineError.RouteConflict => "route update rejected (stale epoch/generation)",
        VineError.RouteTableFull => "route table capacity exhausted",
        VineError.SessionTableFull => "session table capacity exhausted",
        VineError.MembershipTableFull => "membership table capacity exhausted",
        VineError.PolicyDenied => "operation rejected by admission policy",
        VineError.TransportUnavailable => "transport layer unavailable",
        VineError.TransportClosed => "transport connection closed",
        VineError.LinuxUnavailable => "required Linux facility unavailable",
        VineError.LinuxPermissionDenied => "insufficient Linux permissions (CAP_NET_ADMIN?)",
    };
}

test "describe returns non-empty string for all errors" {
    const errors = [_]VineError{
        VineError.InvalidNetworkId,
        VineError.InvalidVineAddress,
        VineError.InvalidVinePrefix,
        VineError.RouteNotFound,
        VineError.RouteTableFull,
        VineError.PolicyDenied,
        VineError.LinuxPermissionDenied,
    };
    for (errors) |err| {
        const msg = describe(err);
        try @import("std").testing.expect(msg.len > 0);
    }
}
