//! Demonstrates benchmarking batched allocations with warmup and calibration.

const std = @import("std");
const zlap = @import("zlap");
const builtin = @import("builtin");

fn workload(allocator: std.mem.Allocator, operations: usize) !void {
    for (0..operations) |_| {
        const buf = try allocator.alloc(u8, 4096);
        @memset(buf, 0xAB);
        std.mem.doNotOptimizeAway(buf);
        allocator.free(buf);
    }
}

pub fn main() !void {
    if (builtin.mode == .Debug) {
        std.debug.print(
            "Debug build: use zig build bench -Doptimize=ReleaseFast for performance measurements.\n\n",
            .{},
        );
    }

    const result = try zlap.runConfigured(.{
        .warmup_batches = 5,
        .batch_size = 100,
        .sample_count = 30,
        .rounds = 3,
        .batch_repeats = 10,
    }, workload);
    result.print("alloc + memset + free 4KB");
}
