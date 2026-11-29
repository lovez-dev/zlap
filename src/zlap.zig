//! Synchronous microbenchmarks with warmup, calibrated batches, and allocation accounting.

const std = @import("std");

// Keep timer reads scoped to the caller's I/O implementation and monotonic clock.
const Timer = struct {
    io: std.Io,
    started: std.Io.Timestamp,

    fn start(io: std.Io) error{TimerUnsupported}!Timer {
        const resolution = std.Io.Clock.awake.resolution(io) catch return error.TimerUnsupported;
        if (resolution.nanoseconds <= 0) return error.TimerUnsupported;
        return .{
            .io = io,
            .started = std.Io.Clock.awake.now(io),
        };
    }

    fn reset(self: *Timer) void {
        self.started = std.Io.Clock.awake.now(self.io);
    }

    fn read(self: *const Timer) error{Overflow}!u64 {
        const elapsed = self.started.durationTo(std.Io.Clock.awake.now(self.io));
        return std.math.cast(u64, elapsed.nanoseconds) orelse error.Overflow;
    }
};
const Allocator = std.mem.Allocator;

/// Maximum number of batch-average samples retained in a Result.
pub const sample_size = 10_000;

/// Controls warmup and measured batches for runConfigured.
/// Batch size, repeats, sample count, and rounds must be positive. The combined
/// sample count cannot exceed sample_size; invalid values return error.InvalidConfig.
pub const Config = struct {
    /// Caller-owned I/O implementation used for the monotonic clock. Keep it valid for the run.
    io: std.Io,
    /// Unmeasured workload calls used to warm caches and runtime state.
    warmup_batches: usize = 5,
    /// Operations requested from the workload in each batch.
    batch_size: usize = 1000,
    /// Number of batch-average samples per round.
    sample_count: usize = 30,
    /// Repeated batches combined into one sample to amortize clock overhead.
    batch_repeats: usize = 10,
    /// Calibration target per sample. Doubles repeats until reached, then fixes
    /// repeats for the round. Actual sample duration may vary. Zero skips calibration.
    min_sample_ns: u64 = 10 * std.time.ns_per_ms,
    /// Rounds in the same process; each warms up and calibrates independently.
    rounds: usize = 5,
    /// Workload allocator; defaults to page_allocator. The caller must keep it
    /// valid for the entire run. The runner never resets or destroys it.
    allocator: ?Allocator = null,
    /// Counts cumulative successful allocation requests and growth, not live bytes.
    /// Shrinking and freeing do not subtract bytes. Tracking adds timed overhead
    /// and does not support concurrent allocator calls.
    count_allocations: bool = false,
};

/// Batch-average ns/op statistics, not individual-operation tail latency.
/// Samples are stored inline, so no separate cleanup is needed. The sample buffer
/// occupies sample_size * @sizeOf(f64) bytes and is copied with the result value.
/// Statistics methods and `print` assume results come from `runConfigured` or
/// `runRepeated` and are not mutated. Preserve these invariants: `operations` is
/// positive, `sample_count` is in `1..=sample_size`, and
/// `_samples[0..sample_count]` contains sorted valid samples. Violations may produce
/// invalid results or unchecked behavior in optimized builds.
pub const Result = struct {
    /// Sum of all timed batch durations in nanoseconds.
    total_ns: u64,
    /// Number of operations included in timed samples.
    operations: u64,
    /// Requested bytes during measured work; warmup and calibration are excluded.
    allocation_bytes: u64,
    /// Distinguishes disabled accounting from a measured zero allocation count.
    allocations_measured: bool = false,
    /// Smallest retained sample.
    min_ns: f64,
    /// Largest retained sample.
    max_ns: f64,
    /// Number of valid sorted entries in _samples.
    sample_count: usize,
    _samples: [sample_size]f64,

    /// Writes timings and allocation statistics to stderr.
    pub fn print(self: *const Result, name: []const u8) void {
        std.debug.print("{s}\n", .{name});
        std.debug.print(
            "  {d:.3}ns/op sample mean; {d:.3}ns/op overall across {d} operations\n",
            .{ self.mean(), self.overallMean(), self.operations },
        );
        if (!self.allocations_measured) {
            std.debug.print("  requested bytes/op: not measured (enable count_allocations)\n", .{});
        } else {
            std.debug.print(
                "  {d:.2} requested bytes/op\n",
                .{@as(f64, @floatFromInt(self.allocation_bytes)) /
                    @as(f64, @floatFromInt(self.operations))},
            );
        }
        std.debug.print(
            "  batch-average samples: {d}; median: {d:.3}ns/op; p95: {d:.3}ns/op; range: {d:.3}-{d:.3}ns/op; stddev: {d:.3}ns\n\n",
            .{
                self.sample_count,
                self.median(),
                self.percentile(95),
                self.min_ns,
                self.max_ns,
                self.stdDev(),
            },
        );
    }

    /// Sorted per-operation sample values, in nanoseconds. The slice refers to
    /// this Result and remains valid only while it stays at the same address.
    pub fn samples(self: *const Result) []const f64 {
        return self._samples[0..self.sample_count];
    }

    /// Unweighted arithmetic mean of retained ns/op samples, matching stdDev.
    pub fn mean(self: *const Result) f64 {
        return meanSamples(self.samples());
    }

    /// Operation-weighted mean across all measured work, including all rounds.
    pub fn overallMean(self: *const Result) f64 {
        return @as(f64, @floatFromInt(self.total_ns)) / @as(f64, @floatFromInt(self.operations));
    }

    /// Median of the retained per-operation samples.
    pub fn median(self: *const Result) f64 {
        const values = self.samples();
        const middle = values.len / 2;
        if (values.len % 2 == 1) {
            return values[middle];
        }
        return (values[middle - 1] + values[middle]) / 2;
    }

    /// Nearest-rank percentile of retained samples; p must be between 0 and 100.
    /// An out-of-range p is rejected at compile time. Samples must be nonempty;
    /// violating that assumption triggers an assert in safety builds and is
    /// undefined behavior in fast builds, where the check is omitted.
    pub fn percentile(self: *const Result, comptime p: u8) f64 {
        return percentileValue(self.samples(), p);
    }

    /// Coefficient of variation (sample standard deviation / mean).
    pub fn coefficientOfVariation(self: *const Result) f64 {
        const average = self.mean();
        return if (average == 0) 0 else self.stdDev() / average;
    }

    /// Sample standard deviation across retained per-operation samples.
    pub fn stdDev(self: *const Result) f64 {
        const s = self.samples();
        if (s.len < 2) {
            return 0;
        }
        const m = meanSamples(s);
        var total: f64 = 0;
        for (s) |value| {
            const delta = value - m;
            total += delta * delta;
        }
        return std.math.sqrt(total / @as(f64, @floatFromInt(s.len - 1)));
    }

    fn meanSamples(values: []const f64) f64 {
        var total: f64 = 0;
        for (values) |value| {
            total += value;
        }
        return total / @as(f64, @floatFromInt(values.len));
    }

    fn percentileValue(values: []const f64, comptime p: u8) f64 {
        if (p > 100) {
            @compileError("percentile must be between 0 and 100");
        }

        std.debug.assert(values.len > 0);
        if (p == 0) {
            return values[0];
        }
        const index = (@as(u128, values.len) * p + 99) / 100 - 1;
        return values[@intCast(index)];
    }
};

/// Performs exactly the requested operation count and finishes all work before returning.
/// The workload releases its resources on success and error; no background work may outlive it.
/// With allocation tracking, free allocations through the supplied allocator before returning,
/// do not retain that allocator, and do not use it concurrently. Without tracking,
/// concurrent allocator calls require a thread-safe parent allocator. Workloads
/// are responsible for synchronizing access to their own shared state. The error set is anyerror
/// because workloads are caller-provided; the runner propagates their errors unchanged.
pub const Workload = *const fn (Allocator, usize) anyerror!void;

/// Runs warmups and calibrated batches synchronously for config.rounds.
/// The duration target is not a timeout; there is no runner-driven cancellation.
/// Workload errors propagate; the workload is responsible for cleanup on error.
/// InvalidConfig rejects invalid counts, CalibrationOverflow rejects excessive
/// calibration growth, AllocationCountOverflow rejects measured byte overflow,
/// and Overflow rejects timing or operation totals that do not fit u64.
/// Returns TimerUnsupported if a monotonic clock is unavailable.
pub fn runConfigured(config: Config, workload: Workload) !Result {
    return runRepeated(config, workload, config.rounds);
}

fn runSingleConfigured(comptime timer_type: type, config: Config, workload: Workload) !Result {
    if (config.batch_size == 0 or config.sample_count == 0 or
        config.sample_count > sample_size or config.batch_repeats == 0 or config.rounds == 0 or
        config.batch_size > std.math.maxInt(usize) / config.batch_repeats or
        config.batch_size * config.batch_repeats > std.math.maxInt(u64))
    {
        return error.InvalidConfig;
    }

    const parent_allocator = config.allocator orelse std.heap.page_allocator;
    var counter = CountingAllocator{ .parent = parent_allocator };
    const allocator = if (config.count_allocations)
        counter.allocator()
    else
        parent_allocator;

    for (0..config.warmup_batches) |_| {
        try workload(allocator, config.batch_size);
    }
    counter.reset();

    var timer = try timer_type.start(config.io);
    var repeats = config.batch_repeats;
    if (config.min_sample_ns != 0) {
        while (true) {
            timer.reset();
            for (0..repeats) |_| {
                try workload(allocator, config.batch_size);
            }
            const elapsed = try timer.read();

            // Calibration is additional unmeasured work, just like warmup.
            counter.reset();
            if (elapsed >= config.min_sample_ns) {
                break;
            }

            repeats = try growRepeats(repeats, config.batch_size);
        }
    }

    const operations: u64 = @intCast(config.batch_size * repeats);
    var result: Result = .{
        .total_ns = 0,
        .operations = 0,
        .allocation_bytes = 0,
        .min_ns = std.math.floatMax(f64),
        .max_ns = 0,
        .sample_count = config.sample_count,
        ._samples = @splat(0.0),
    };

    for (0..config.sample_count) |sample_index| {
        timer.reset();
        for (0..repeats) |_| {
            try workload(allocator, config.batch_size);
        }
        const batch_ns = try timer.read();
        if (counter.overflowed) {
            return error.AllocationCountOverflow;
        }

        const per_op = @as(f64, @floatFromInt(batch_ns)) / @as(f64, @floatFromInt(operations));
        result._samples[sample_index] = per_op;
        result.operations = try std.math.add(u64, result.operations, operations);
        result.total_ns = try std.math.add(u64, result.total_ns, batch_ns);
        result.min_ns = @min(result.min_ns, per_op);
        result.max_ns = @max(result.max_ns, per_op);
    }

    result.allocation_bytes = if (config.count_allocations) counter.bytes else 0;
    result.allocations_measured = config.count_allocations;
    std.sort.heap(
        f64,
        result._samples[0..result.sample_count],
        {},
        sampleLessThan,
    );
    return result;
}

fn growRepeats(repeats: usize, batch_size: usize) !usize {
    const next = std.math.mul(usize, repeats, 2) catch return error.CalibrationOverflow;
    const operations = std.math.mul(usize, next, batch_size) catch return error.CalibrationOverflow;
    if (operations > std.math.maxInt(u64)) {
        return error.CalibrationOverflow;
    }
    return next;
}

/// Runs rounds in the same process and combines their sorted samples.
/// Uses the explicit rounds argument instead of config.rounds; workload state and
/// allocators are not reset between rounds. Resource, cancellation, and error
/// contracts are the same as runConfigured.
pub fn runRepeated(config: Config, workload: Workload, rounds: usize) !Result {
    return runRepeatedWithTimer(
        Timer,
        config,
        workload,
        rounds,
    );
}

fn runRepeatedWithTimer(
    comptime timer_type: type,
    config: Config,
    workload: Workload,
    rounds: usize,
) !Result {
    if (rounds == 0 or config.sample_count == 0 or config.sample_count > sample_size or
        rounds > sample_size / config.sample_count)
    {
        return error.InvalidConfig;
    }

    var combined: Result = .{
        .total_ns = 0,
        .operations = 0,
        .allocation_bytes = 0,
        .min_ns = std.math.floatMax(f64),
        .max_ns = 0,
        .sample_count = 0,
        ._samples = @splat(0),
    };

    for (0..rounds) |_| {
        var adjusted = config;
        adjusted.rounds = 1;
        const result = try runSingleConfigured(timer_type, adjusted, workload);

        combined.total_ns = try std.math.add(u64, combined.total_ns, result.total_ns);
        combined.operations = try std.math.add(u64, combined.operations, result.operations);
        combined.allocation_bytes = std.math.add(
            u64,
            combined.allocation_bytes,
            result.allocation_bytes,
        ) catch return error.AllocationCountOverflow;
        combined.allocations_measured = result.allocations_measured;

        for (result.samples()) |sample| {
            combined._samples[combined.sample_count] = sample;
            combined.sample_count += 1;
        }

        combined.min_ns = @min(combined.min_ns, result.min_ns);
        combined.max_ns = @max(combined.max_ns, result.max_ns);
    }

    std.sort.heap(
        f64,
        combined._samples[0..combined.sample_count],
        {},
        sampleLessThan,
    );
    return combined;
}

const CountingAllocator = struct {
    parent: Allocator,
    bytes: u64 = 0,
    overflowed: bool = false,

    fn reset(self: *@This()) void {
        self.bytes = 0;
        self.overflowed = false;
    }

    fn record(self: *@This(), bytes: usize) void {
        self.bytes = std.math.add(u64, self.bytes, bytes) catch {
            // Accounting must not turn a successful allocation into a failure.
            // Keep the flag until reset, and report it outside the timed work.
            self.overflowed = true;
            return;
        };
    }

    /// Returns an allocator backed by this counter. The value stores a pointer to
    /// self, so self must stay alive and must not be copied or moved while the
    /// allocator is in use.
    fn allocator(self: *@This()) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const ptr = self.parent.rawAlloc(len, alignment, ret) orelse return null;
        self.record(len);
        return ptr;
    }

    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ret: usize,
    ) bool {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (!self.parent.rawResize(memory, alignment, len, ret)) {
            return false;
        }
        self.record(len -| memory.len);
        return true;
    }

    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ret: usize,
    ) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const ptr = self.parent.rawRemap(memory, alignment, len, ret) orelse return null;
        self.record(len -| memory.len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret);
    }
};

fn sampleLessThan(context: void, lhs: f64, rhs: f64) bool {
    _ = context;
    return lhs < rhs;
}

test "configured benchmark performs warmups and batches" {
    const workload = struct {
        fn run(allocator: Allocator, operations: usize) !void {
            const buffer = try allocator.alloc(u8, operations);
            defer allocator.free(buffer);
            std.mem.doNotOptimizeAway(buffer);
        }
    }.run;

    const result = try runConfigured(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .count_allocations = true,
        .warmup_batches = 2,
        .batch_size = 5,
        .sample_count = 3,
        .batch_repeats = 2,
        .rounds = 3,
        .min_sample_ns = 0,
    }, workload);

    try std.testing.expectEqual(@as(usize, 9), result.sample_count);
    try std.testing.expectEqual(@as(u64, 90), result.operations);
    try std.testing.expectEqual(result.operations, result.allocation_bytes);
}

test "batch statistics and cumulative allocation accounting" {
    var result: Result = .{
        .total_ns = 8,
        .operations = 2,
        .allocation_bytes = 0,
        .min_ns = 3,
        .max_ns = 5,
        .sample_count = 2,
        ._samples = @splat(0.0),
    };
    result._samples[0] = 3.0;
    result._samples[1] = 5.0;

    try std.testing.expectEqual(@as(f64, 4), result.mean());
    try std.testing.expectEqual(@as(f64, 4), result.median());
    try std.testing.expectEqual(@as(f64, 5), result.percentile(95));
    try std.testing.expectEqual(@sqrt(@as(f64, 2)), result.stdDev());

    var counter: CountingAllocator = .{ .parent = std.testing.allocator };
    const allocator = counter.allocator();

    const buffer = try allocator.alloc(u8, 4096);
    allocator.free(buffer);

    try std.testing.expectEqual(@as(usize, 4096), counter.bytes);
}

test "sub-nanosecond samples and zero percentile are preserved" {
    const result: Result = .{
        .total_ns = 1,
        .operations = 2,
        .allocation_bytes = 0,
        .min_ns = 0.5,
        .max_ns = 0.5,
        .sample_count = 2,
        ._samples = @splat(0.5),
    };

    try std.testing.expectEqual(@as(f64, 0.5), result.samples()[0]);
    try std.testing.expectEqual(@as(f64, 0.5), result.percentile(0));
    try std.testing.expectEqual(@as(f64, 0.5), result.median());
}

test "percentile boundaries follow nearest-rank selection" {
    var result: Result = .{
        .total_ns = 100,
        .operations = 4,
        .allocation_bytes = 0,
        .min_ns = 10,
        .max_ns = 40,
        .sample_count = 4,
        ._samples = @splat(0),
    };
    result._samples[0] = 10;
    result._samples[1] = 20;
    result._samples[2] = 30;
    result._samples[3] = 40;

    try std.testing.expectEqual(@as(f64, 10), result.percentile(0));
    try std.testing.expectEqual(@as(f64, 10), result.percentile(1));
    try std.testing.expectEqual(@as(f64, 10), result.percentile(25));
    try std.testing.expectEqual(@as(f64, 20), result.percentile(26));
    try std.testing.expectEqual(@as(f64, 20), result.percentile(50));
    try std.testing.expectEqual(@as(f64, 30), result.percentile(75));
    try std.testing.expectEqual(@as(f64, 40), result.percentile(100));
}

test "mean uses retained fractional samples" {
    const result: Result = .{
        .total_ns = 1,
        .operations = 2,
        .allocation_bytes = 0,
        .min_ns = 0.5,
        .max_ns = 0.5,
        .sample_count = 2,
        ._samples = @splat(0.5),
    };

    try std.testing.expectEqual(@as(f64, 0.5), result.mean());
}

test "invalid configurations fail before calling workload" {
    const callback = struct {
        fn workload(_: Allocator, _: usize) !void {
            return error.UnexpectedWorkloadCall;
        }
    }.workload;

    const configs = [_]Config{
        .{ .io = std.testing.io, .batch_size = 0 },
        .{ .io = std.testing.io, .batch_repeats = 0 },
        .{ .io = std.testing.io, .sample_count = 0 },
        .{ .io = std.testing.io, .rounds = 0 },
        .{ .io = std.testing.io, .sample_count = sample_size + 1 },
        .{ .io = std.testing.io, .sample_count = sample_size, .rounds = 2 },
        .{ .io = std.testing.io, .batch_size = std.math.maxInt(usize), .batch_repeats = 2 },
    };

    for (configs) |config| {
        try std.testing.expectError(error.InvalidConfig, runConfigured(config, callback));
    }

    try std.testing.expectError(error.CalibrationOverflow, growRepeats(std.math.maxInt(usize), 1));
    try std.testing.expectError(error.CalibrationOverflow, growRepeats(1, std.math.maxInt(usize)));
}

test "overall mean weights operations instead of samples" {
    var result: Result = .{
        .total_ns = 100,
        .operations = 30,
        .allocation_bytes = 0,
        .min_ns = 2,
        .max_ns = 4,
        .sample_count = 2,
        ._samples = @splat(0),
    };
    result._samples[0] = 2;
    result._samples[1] = 4;

    try std.testing.expectEqual(@as(f64, 3), result.mean());
    try std.testing.expectEqual(@as(f64, 100.0 / 30.0), result.overallMean());
}

test "synthetic timer verifies calibration and allocation accounting" {
    var allocation_log: CountingAllocator = .{ .parent = std.testing.allocator };

    const SyntheticTimer = struct {
        reset_count: u64 = 0,

        fn start(_: std.Io) error{TimerUnsupported}!@This() {
            return .{};
        }

        fn reset(self: *@This()) void {
            self.reset_count += 1;
        }

        fn read(self: *const @This()) error{Overflow}!u64 {
            return self.reset_count * 100;
        }
    };

    const workload = struct {
        fn run(allocator: Allocator, operations: usize) !void {
            const counter: *CountingAllocator = @ptrCast(@alignCast(allocator.ptr));
            const cumulative_counter: *CountingAllocator = @ptrCast(@alignCast(counter.parent.ptr));
            const bytes_per_call = operations * 16;
            const call_index = cumulative_counter.bytes / @as(u64, @intCast(bytes_per_call));
            if (call_index == 0 or call_index == 2) {
                // Simulate overflow during warmup and calibration without global state.
                counter.bytes = std.math.maxInt(u64);
            }

            const buffer = try allocator.alloc(u8, bytes_per_call);
            allocator.free(buffer);
        }
    }.run;

    const result = try runRepeatedWithTimer(
        SyntheticTimer,
        .{
            .io = std.testing.io,
            .allocator = allocation_log.allocator(),
            .count_allocations = true,
            .warmup_batches = 2,
            .batch_size = 3,
            .batch_repeats = 1,
            .sample_count = 3,
            .rounds = 1,
            .min_sample_ns = 200,
        },
        workload,
        1,
    );

    try std.testing.expectEqual(@as(u64, 18), result.operations);
    try std.testing.expectEqual(@as(u64, 1200), result.total_ns);
    try std.testing.expectEqual(@as(u64, 18 * 16), result.allocation_bytes);
    try std.testing.expectEqual(@as(f64, 50), result.samples()[0]);
    try std.testing.expectEqual(@as(f64, 400) / 6, result.samples()[1]);
    try std.testing.expectEqual(@as(f64, 500) / 6, result.samples()[2]);
}

test "unsupported monotonic clock propagates without calling workload" {
    const Clock = struct {
        fn resolution(
            userdata: ?*anyopaque,
            clock: std.Io.Clock,
        ) std.Io.Clock.ResolutionError!std.Io.Duration {
            std.debug.assert(clock == .awake);
            if (userdata == null) return error.ClockUnavailable;
            return .zero;
        }
    };
    var vtable = std.Io.failing.vtable.*;
    vtable.clockResolution = Clock.resolution;
    var marker: u8 = 0;

    const workload = struct {
        fn run(_: Allocator, _: usize) !void {
            return error.UnexpectedWorkloadCall;
        }
    }.run;

    for ([_]?*anyopaque{ null, &marker }) |userdata| {
        try std.testing.expectError(error.TimerUnsupported, runConfigured(.{
            .io = .{ .userdata = userdata, .vtable = &vtable },
            .warmup_batches = 0,
            .batch_size = 1,
            .batch_repeats = 1,
            .sample_count = 1,
            .rounds = 1,
            .min_sample_ns = 0,
        }, workload));
    }
}

test "monotonic timer measures elapsed time resets and rejects overflow" {
    const Clock = struct {
        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .awake);
            const nanoseconds: *i96 = @ptrCast(@alignCast(userdata.?));
            return .fromNanoseconds(nanoseconds.*);
        }

        fn resolution(
            _: ?*anyopaque,
            clock: std.Io.Clock,
        ) std.Io.Clock.ResolutionError!std.Io.Duration {
            std.debug.assert(clock == .awake);
            return .fromNanoseconds(1);
        }
    };
    var vtable = std.Io.failing.vtable.*;
    vtable.now = Clock.now;
    vtable.clockResolution = Clock.resolution;
    var nanoseconds: i96 = 100;
    var timer = try Timer.start(.{ .userdata = &nanoseconds, .vtable = &vtable });

    nanoseconds = 175;
    try std.testing.expectEqual(@as(u64, 75), try timer.read());

    timer.reset();
    try std.testing.expectEqual(@as(u64, 0), try timer.read());
    nanoseconds = 200;
    try std.testing.expectEqual(@as(u64, 25), try timer.read());

    nanoseconds = @as(i96, std.math.maxInt(u64)) + 175;
    try std.testing.expectEqual(std.math.maxInt(u64), try timer.read());
    nanoseconds += 1;
    try std.testing.expectError(error.Overflow, timer.read());
}

test "workload errors propagate and release resources during warmup" {
    const workload = struct {
        fn run(allocator: Allocator, _: usize) !void {
            const buffer = try allocator.alloc(u8, 16);
            defer allocator.free(buffer);

            return error.WorkloadFailed;
        }
    }.run;

    try std.testing.expectError(error.WorkloadFailed, runConfigured(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .warmup_batches = 1,
        .batch_size = 1,
        .batch_repeats = 1,
        .sample_count = 1,
        .rounds = 1,
        .min_sample_ns = 0,
    }, workload));
}

test "allocation accounting handles growth shrink remap and failure" {
    var storage: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var counter: CountingAllocator = .{ .parent = fixed.allocator() };
    const allocator = counter.allocator();

    var buffer = try allocator.alloc(u8, 32);
    try std.testing.expect(allocator.resize(buffer, 64));
    buffer = buffer.ptr[0..64];

    try std.testing.expect(allocator.resize(buffer, 16));
    buffer = buffer.ptr[0..16];

    buffer = allocator.remap(buffer, 48) orelse return error.UnexpectedRemapFailure;
    try std.testing.expectEqual(@as(usize, 96), counter.bytes);

    try std.testing.expect(!allocator.resize(buffer, 1024));
    try std.testing.expect(allocator.remap(buffer, 1024) == null);
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 1024));

    allocator.free(buffer);

    try std.testing.expectEqual(@as(usize, 96), counter.bytes);
}

test "accounting overflow preserves successful allocation resize and remap" {
    var storage: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var counter: CountingAllocator = .{ .parent = fixed.allocator() };
    const allocator = counter.allocator();

    counter.bytes = std.math.maxInt(u64) - 16;
    var buffer = try allocator.alloc(u8, 16);

    try std.testing.expectEqual(std.math.maxInt(u64), counter.bytes);
    try std.testing.expect(!counter.overflowed);

    try std.testing.expect(allocator.resize(buffer, 32));
    buffer = buffer.ptr[0..32];

    try std.testing.expect(counter.overflowed);
    @memset(buffer, 0xAB);

    counter.reset();
    counter.bytes = std.math.maxInt(u64);
    buffer = allocator.remap(buffer, 48) orelse return error.UnexpectedRemapFailure;

    try std.testing.expect(counter.overflowed);
    @memset(buffer, 0xCD);
    allocator.free(buffer);

    counter.reset();
    counter.bytes = std.math.maxInt(u64);
    buffer = try allocator.alloc(u8, 1);

    try std.testing.expect(counter.overflowed);
    allocator.free(buffer);

    counter.reset();
    // Cumulative bytes can exceed 32-bit usize without allocating 4 GiB.
    counter.bytes = std.math.maxInt(u32);
    buffer = try allocator.alloc(u8, 1);
    allocator.free(buffer);

    try std.testing.expectEqual(@as(u64, 1) << 32, counter.bytes);
    try std.testing.expect(!counter.overflowed);
}

test "runner reports measured allocation overflow" {
    const workload = struct {
        fn run(allocator: Allocator, _: usize) !void {
            const counter: *CountingAllocator = @ptrCast(@alignCast(allocator.ptr));
            counter.bytes = std.math.maxInt(u64);
            const buffer = try allocator.alloc(u8, 16);
            defer allocator.free(buffer);
        }
    }.run;

    try std.testing.expectError(error.AllocationCountOverflow, runConfigured(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .count_allocations = true,
        .warmup_batches = 0,
        .batch_size = 1,
        .batch_repeats = 1,
        .sample_count = 1,
        .rounds = 1,
        .min_sample_ns = 0,
    }, workload));
}

test "runner detects allocation count overflow across rounds" {
    const workload = struct {
        fn run(allocator: Allocator, _: usize) !void {
            const counter: *CountingAllocator = @ptrCast(@alignCast(allocator.ptr));
            counter.bytes = std.math.maxInt(u64) - 16;
            const buffer = try allocator.alloc(u8, 8);
            defer allocator.free(buffer);
        }
    }.run;

    try std.testing.expectError(error.AllocationCountOverflow, runConfigured(.{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .count_allocations = true,
        .warmup_batches = 0,
        .batch_size = 1,
        .batch_repeats = 1,
        .sample_count = 1,
        .rounds = 2,
        .min_sample_ns = 0,
    }, workload));
}
