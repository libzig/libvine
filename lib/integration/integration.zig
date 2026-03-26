pub const identity_adapter = @import("identity_adapter.zig");
pub const libmesh_adapter = @import("libmesh_adapter.zig");
pub const live_mesh_adapter = @import("live_mesh_adapter.zig");
pub const dice_adapter = @import("dice_adapter.zig");
pub const session_metadata = @import("session_metadata.zig");

test {
    _ = identity_adapter;
    _ = libmesh_adapter;
    _ = live_mesh_adapter;
    _ = dice_adapter;
    _ = session_metadata;
}
