pub const error_mod = @import("error.zig");
pub const VineError = error_mod.VineError;
pub const describe = error_mod.describe;

test {
    _ = VineError;
    _ = error_mod;
}
