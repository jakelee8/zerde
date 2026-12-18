//! Compiled for wasm32-freestanding by `zig build test`: `json.verifyCanonical` takes no allocator, so a host with no heap
//! (a Durable Object that only verifies what a Worker canonicalized) can call it. This file defines no allocator and none is linked.

const zerde = @import("zerde");

export fn isCanonical(ptr: [*]const u8, len: usize) bool {
    return zerde.json.isCanonical(ptr[0..len]);
}

export fn verify(ptr: [*]const u8, len: usize) u32 {
    zerde.json.verifyCanonical(ptr[0..len]) catch |err| return @intFromError(err);
    return 0;
}
