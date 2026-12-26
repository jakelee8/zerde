//! `wire_kinds_support.zig` for the containers of members: a struct, a struct by position and a union.

const std = @import("std");
const zerde = @import("zerde");
const support = @import("wire_kinds_support.zig");
const checkHolder = support.checkHolder;

test "every kind in a struct" {
    try checkHolder(.struct_);
}

test "every kind in a struct by position" {
    try checkHolder(.by_position);
}

test "every kind in a tagged union" {
    try checkHolder(.tagged);
}

test "every kind in an untagged union" {
    try checkHolder(.untagged);
}
