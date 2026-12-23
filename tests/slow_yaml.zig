//! The slow tests of YAML. They have a file of their own because `zig build` runs files in parallel and the tests of one file in sequence.

const zerde = @import("zerde");
const support = @import("support.zig");

test "YAML tables of 80,000 keys find a repeated key and take under a second" {
    try support.expectLargeTable(zerde.yaml, ": ");
}
