#!/bin/sh
# Runs COMMAND when no other command of this script runs in any checkout of the repository, since the compiles of two would not fit the memory of the
# host. Usage: tests/alone.sh COMMAND..., such as `tests/alone.sh zig build test`.
#
# A `zig build` gets `--maxrss`: half of the memory that is free when it starts, and at least 1.6 GB, which holds the largest compile of
# `build.zig`. So a quiet host compiles many parts at once and a busy one few.
set -e
exec 9>>"$(git rev-parse --path-format=absolute --git-common-dir)/alone.lock"
flock 9
if [ "$1 $2" = "zig build" ]; then
    rss=$(awk '/^MemAvailable:/ { half = $2 * 512; printf "%.0f", (half > 1600000000) ? half : 1600000000 }' /proc/meminfo)
    shift 2
    set -- zig build --maxrss "$rss" "$@"
fi
exec nice "$@"
