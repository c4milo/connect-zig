//! The system's secure entropy, through the program's I/O: the random source of the program's
//! `stdx.crypto` context, which each TLS session draws its secrets from.
const std = @import("std");

pub const SecureRandom = struct {
    io: std.Io,

    fn fill(pointer: *anyopaque, bytes: []u8) void {
        const self: *SecureRandom = @ptrCast(@alignCast(pointer));
        self.io.randomSecure(bytes) catch |failure| std.debug.panic("no entropy: {t}", .{failure});
    }

    pub fn random(self: *SecureRandom) std.Random {
        return .{ .ptr = self, .fillFn = fill };
    }
};
