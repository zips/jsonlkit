//! The jsonlkit commands. Each takes the whole input and writes to a writer, so they are
//! easy to test and the command line only deals with files and options.

const std = @import("std");
const lines = @import("lines.zig");

const Allocator = std.mem.Allocator;

// check ----------------------------------------------------------------------------------

pub const CheckOptions = struct {
    /// Keys every record must have.
    require: []const []const u8 = &.{},
    /// Allow records that are arrays, strings or numbers instead of objects.
    any_value: bool = false,
    /// Stop listing problems after this many; they are still counted.
    max_listed: usize = 50,
};

pub const CheckResult = struct { records: usize = 0, problems: usize = 0 };

pub fn check(gpa: Allocator, name: []const u8, data: []const u8, options: CheckOptions, out: anytype) !CheckResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var result = CheckResult{};
    var it = lines.Lines.init(data);
    while (it.next()) |line| {
        _ = arena.reset(.retain_capacity);
        result.records += 1;
        var problem: ?lines.Problem = null;
        var missing: ?[]const u8 = null;
        switch (lines.parse(arena.allocator(), line)) {
            .problem => |p| problem = p,
            .value => |value| {
                if (value != .object) {
                    if (!options.any_value) problem = .{ .column = 1, .message = "a record should be a JSON object" };
                } else for (options.require) |key| {
                    if (!value.object.contains(key)) {
                        missing = key;
                        break;
                    }
                }
            },
        }
        if (problem == null and missing == null) continue;
        result.problems += 1;
        if (result.problems > options.max_listed) continue;
        if (problem) |p| {
            try out.print("{s}:{d}:{d}: {s}\n", .{ name, it.number, p.column, p.message });
        } else {
            try out.print("{s}:{d}:1: missing the key \"{s}\"\n", .{ name, it.number, missing.? });
        }
    }
    if (result.problems > options.max_listed) {
        try out.print("... and {d} more\n", .{result.problems - options.max_listed});
    }
    return result;
}

// stats ----------------------------------------------------------------------------------

const type_names = [_][]const u8{ "null", "bool", "number", "string", "array", "object" };

const KeyStats = struct {
    count: usize = 0,
    types: [type_names.len]usize = .{0} ** type_names.len,
};

fn typeIndex(value: std.json.Value) usize {
    const name = lines.typeName(value);
    for (type_names, 0..) |t, i| if (std.mem.eql(u8, t, name)) return i;
    unreachable;
}

pub const Stats = struct {
    records: usize = 0,
    invalid: usize = 0,
    empty: usize = 0,
    bytes: usize = 0,
    longest: usize = 0,
    longest_line: usize = 0,
    keys: std.StringArrayHashMapUnmanaged(KeyStats) = .{},
    objects: usize = 0,

    pub fn deinit(self: *Stats, gpa: Allocator) void {
        for (self.keys.keys()) |k| gpa.free(k);
        self.keys.deinit(gpa);
    }

    /// About four characters per token: a rough guide for English text, not a tokenizer.
    pub fn tokens(self: Stats) usize {
        return (self.bytes + 3) / 4;
    }
};

pub fn collectStats(gpa: Allocator, data: []const u8) !Stats {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var stats = Stats{};
    errdefer stats.deinit(gpa);
    var it = lines.Lines.init(data);
    while (it.next()) |line| {
        _ = arena.reset(.retain_capacity);
        stats.records += 1;
        stats.bytes += line.len;
        if (line.len > stats.longest) {
            stats.longest = line.len;
            stats.longest_line = it.number;
        }
        switch (lines.parse(arena.allocator(), line)) {
            .problem => |p| {
                if (std.mem.eql(u8, p.message, "empty line")) stats.empty += 1 else stats.invalid += 1;
            },
            .value => |value| {
                if (value != .object) continue;
                stats.objects += 1;
                var fields = value.object.iterator();
                while (fields.next()) |field| {
                    const entry = try stats.keys.getOrPut(gpa, field.key_ptr.*);
                    if (!entry.found_existing) {
                        entry.key_ptr.* = try gpa.dupe(u8, field.key_ptr.*);
                        entry.value_ptr.* = .{};
                    }
                    entry.value_ptr.count += 1;
                    entry.value_ptr.types[typeIndex(field.value_ptr.*)] += 1;
                }
            },
        }
    }
    const Sort = struct {
        keys: []const KeyStats,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return ctx.keys[a].count > ctx.keys[b].count;
        }
    };
    stats.keys.sort(Sort{ .keys = stats.keys.values() });
    return stats;
}

pub fn writeStats(stats: Stats, as_json: bool, out: anytype) !void {
    if (as_json) {
        try out.print("{{\"records\":{d},\"invalid\":{d},\"empty\":{d},\"bytes\":{d},\"tokens\":{d},\"longest_line\":{d},\"longest_bytes\":{d},\"keys\":{{", .{
            stats.records, stats.invalid, stats.empty, stats.bytes, stats.tokens(), stats.longest_line, stats.longest,
        });
        for (stats.keys.keys(), stats.keys.values(), 0..) |key, ks, i| {
            if (i > 0) try out.writeAll(",");
            try std.json.stringify(key, .{}, out);
            try out.print(":{{\"count\":{d},\"types\":{{", .{ks.count});
            var first = true;
            for (type_names, ks.types) |t, n| {
                if (n == 0) continue;
                if (!first) try out.writeAll(",");
                first = false;
                try out.print("\"{s}\":{d}", .{ t, n });
            }
            try out.writeAll("}}");
        }
        try out.writeAll("}}\n");
        return;
    }
    try out.print("records      {d}\n", .{stats.records});
    if (stats.invalid > 0) try out.print("invalid      {d}  (see jsonlkit check)\n", .{stats.invalid});
    if (stats.empty > 0) try out.print("empty lines  {d}\n", .{stats.empty});
    try out.print("size         {d} bytes, about {d} tokens\n", .{ stats.bytes, stats.tokens() });
    if (stats.records > 0) {
        try out.print("line length  {d} bytes on average, longest {d} (line {d})\n", .{ stats.bytes / stats.records, stats.longest, stats.longest_line });
    }
    if (stats.keys.count() == 0) return;
    try out.writeAll("\nkey                    in records   types\n");
    for (stats.keys.keys(), stats.keys.values()) |key, ks| {
        const percent = @as(f64, @floatFromInt(ks.count)) * 100.0 / @as(f64, @floatFromInt(stats.objects));
        try out.print("{s:<22} {d:>7} {d:>5.1}%  ", .{ key, ks.count, percent });
        var first = true;
        for (type_names, ks.types) |t, n| {
            if (n == 0) continue;
            if (!first) try out.writeAll(", ");
            first = false;
            if (n == ks.count) try out.writeAll(t) else try out.print("{s} {d}", .{ t, n });
        }
        try out.writeAll("\n");
    }
}

// dedupe ---------------------------------------------------------------------------------

pub const DedupeResult = struct { kept: usize = 0, removed: usize = 0 };

/// What two records are compared by: the whole record, or one key's value, written out as
/// compact JSON so spacing does not matter. Lines that are not JSON compare as written.
/// Returns null when the record has no such key (it is then always kept).
fn identity(arena: Allocator, line: []const u8, key: ?[]const u8) !?[]const u8 {
    const parsed = lines.parse(arena, line);
    const value = switch (parsed) {
        .problem => return if (key == null) line else null,
        .value => |v| v,
    };
    const target = if (key) |k| blk: {
        if (value != .object) return null;
        break :blk value.object.get(k) orelse return null;
    } else value;
    var buffer = std.ArrayList(u8).init(arena);
    try std.json.stringify(target, .{}, buffer.writer());
    return buffer.items;
}

pub fn dedupe(gpa: Allocator, data: []const u8, key: ?[]const u8, out: anytype) !DedupeResult {
    var seen_arena = std.heap.ArenaAllocator.init(gpa);
    defer seen_arena.deinit();
    var line_arena = std.heap.ArenaAllocator.init(gpa);
    defer line_arena.deinit();
    var seen = std.StringHashMap(void).init(gpa);
    defer seen.deinit();
    var result = DedupeResult{};
    var it = lines.Lines.init(data);
    while (it.next()) |line| {
        _ = line_arena.reset(.retain_capacity);
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        if (try identity(line_arena.allocator(), line, key)) |id| {
            const entry = try seen.getOrPut(id);
            if (entry.found_existing) {
                result.removed += 1;
                continue;
            }
            entry.key_ptr.* = try seen_arena.allocator().dupe(u8, id);
        }
        result.kept += 1;
        try out.writeAll(line);
        try out.writeAll("\n");
    }
    return result;
}

// split ----------------------------------------------------------------------------------

pub const SplitOptions = struct {
    test_share: f64 = 0.1,
    validation_share: f64 = 0,
    seed: u64 = 0,
    /// Keep records with the same value of this key in the same part, so that, say, every
    /// message of one conversation or every chunk of one document lands together.
    key: ?[]const u8 = null,
};

pub const SplitResult = struct { train: usize = 0, test_count: usize = 0, validation: usize = 0 };

/// Which part a record goes to depends only on its content (or key) and the seed, so adding
/// records later never moves the ones already split.
pub fn split(gpa: Allocator, data: []const u8, options: SplitOptions, train: anytype, test_out: anytype, validation: anytype) !SplitResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var result = SplitResult{};
    var it = lines.Lines.init(data);
    const test_cut = options.test_share;
    const validation_cut = options.test_share + options.validation_share;
    while (it.next()) |line| {
        _ = arena.reset(.retain_capacity);
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        const id = (try identity(arena.allocator(), line, options.key)) orelse line;
        const position = @as(f64, @floatFromInt(std.hash.Wyhash.hash(options.seed, id) >> 11)) / @as(f64, 1 << 53);
        if (position < test_cut) {
            result.test_count += 1;
            try test_out.writeAll(line);
            try test_out.writeAll("\n");
        } else if (position < validation_cut) {
            result.validation += 1;
            try validation.writeAll(line);
            try validation.writeAll("\n");
        } else {
            result.train += 1;
            try train.writeAll(line);
            try train.writeAll("\n");
        }
    }
    return result;
}

// sample and shuffle ---------------------------------------------------------------------

fn records(gpa: Allocator, data: []const u8) !std.ArrayList([]const u8) {
    var list = std.ArrayList([]const u8).init(gpa);
    errdefer list.deinit();
    var it = lines.Lines.init(data);
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t").len > 0) try list.append(line);
    }
    return list;
}

/// n records picked at random, written in the order they appear in the file.
pub fn sample(gpa: Allocator, data: []const u8, n: usize, seed: u64, out: anytype) !usize {
    var all = try records(gpa, data);
    defer all.deinit();
    if (n >= all.items.len) {
        for (all.items) |line| {
            try out.writeAll(line);
            try out.writeAll("\n");
        }
        return all.items.len;
    }
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var chosen = try gpa.alloc(usize, n);
    defer gpa.free(chosen);
    for (0..n) |i| chosen[i] = i;
    for (n..all.items.len) |i| {
        const j = random.uintLessThan(usize, i + 1);
        if (j < n) chosen[j] = i;
    }
    std.mem.sort(usize, chosen, {}, std.sort.asc(usize));
    for (chosen) |i| {
        try out.writeAll(all.items[i]);
        try out.writeAll("\n");
    }
    return n;
}

pub fn shuffle(gpa: Allocator, data: []const u8, seed: u64, out: anytype) !usize {
    var all = try records(gpa, data);
    defer all.deinit();
    var prng = std.Random.DefaultPrng.init(seed);
    prng.random().shuffle([]const u8, all.items);
    for (all.items) |line| {
        try out.writeAll(line);
        try out.writeAll("\n");
    }
    return all.items.len;
}

// tests ----------------------------------------------------------------------------------

const testing = std.testing;

test "check lists each problem with its line and column" {
    var out = std.ArrayList(u8).init(testing.allocator);
    defer out.deinit();
    const data = "{\"a\":1}\n[1,2]\n{\"a\":2,}\n\n{\"b\":3}\n";
    const result = try check(testing.allocator, "d.jsonl", data, .{ .require = &.{"a"} }, out.writer());
    try testing.expectEqual(CheckResult{ .records = 5, .problems = 4 }, result);
    try testing.expectEqualStrings(
        \\d.jsonl:2:1: a record should be a JSON object
        \\d.jsonl:3:8: not valid JSON here
        \\d.jsonl:4:1: empty line
        \\d.jsonl:5:1: missing the key "a"
        \\
    , out.items);

    out.clearRetainingCapacity();
    const loose = try check(testing.allocator, "d", "[1]\n\"x\"\n", .{ .any_value = true }, out.writer());
    try testing.expectEqual(@as(usize, 0), loose.problems);
}

test "check stops listing but keeps counting" {
    var out = std.ArrayList(u8).init(testing.allocator);
    defer out.deinit();
    const result = try check(testing.allocator, "f", "x\nx\nx\nx\n", .{ .max_listed = 2 }, out.writer());
    try testing.expectEqual(@as(usize, 4), result.problems);
    try testing.expect(std.mem.endsWith(u8, out.items, "... and 2 more\n"));
}

test "stats counts keys and their types" {
    const data = "{\"q\":\"a\",\"n\":1}\n{\"q\":\"b\",\"n\":null}\n{\"q\":\"c\"}\nbroken\n\n";
    var stats = try collectStats(testing.allocator, data);
    defer stats.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 5), stats.records);
    try testing.expectEqual(@as(usize, 1), stats.invalid);
    try testing.expectEqual(@as(usize, 1), stats.empty);
    try testing.expectEqual(@as(usize, 3), stats.keys.get("q").?.count);
    try testing.expectEqual(@as(usize, 2), stats.keys.get("n").?.count);
    try testing.expectEqualStrings("q", stats.keys.keys()[0]);

    var out = std.ArrayList(u8).init(testing.allocator);
    defer out.deinit();
    try writeStats(stats, true, out.writer());
    try testing.expectEqualStrings(
        "{\"records\":5,\"invalid\":1,\"empty\":1,\"bytes\":48,\"tokens\":12,\"longest_line\":2,\"longest_bytes\":18," ++
            "\"keys\":{\"q\":{\"count\":3,\"types\":{\"string\":3}},\"n\":{\"count\":2,\"types\":{\"null\":1,\"number\":1}}}}\n",
        out.items,
    );
    out.clearRetainingCapacity();
    try writeStats(stats, false, out.writer());
    try testing.expect(std.mem.indexOf(u8, out.items, "n                            2  66.7%  null 1, number 1") != null);
}

test "dedupe ignores spacing, and can compare one key" {
    var out = std.ArrayList(u8).init(testing.allocator);
    defer out.deinit();
    const data = "{\"a\": 1, \"b\": 2}\n{\"a\":1,\"b\":2}\n{\"a\":1,\"b\":3}\nnot json\nnot json\n\n{\"b\":9}\n";
    try testing.expectEqual(DedupeResult{ .kept = 4, .removed = 2 }, try dedupe(testing.allocator, data, null, out.writer()));
    try testing.expectEqualStrings("{\"a\": 1, \"b\": 2}\n{\"a\":1,\"b\":3}\nnot json\n{\"b\":9}\n", out.items);

    out.clearRetainingCapacity();
    try testing.expectEqual(DedupeResult{ .kept = 4, .removed = 2 }, try dedupe(testing.allocator, data, "a", out.writer()));
    try testing.expectEqualStrings("{\"a\": 1, \"b\": 2}\nnot json\nnot json\n{\"b\":9}\n", out.items);
}

test "split is stable, keeps groups together and roughly follows the shares" {
    var text = std.ArrayList(u8).init(testing.allocator);
    defer text.deinit();
    for (0..10000) |i| try text.writer().print("{{\"id\":{d},\"conversation\":{d}}}\n", .{ i, i / 5 });

    var train = std.ArrayList(u8).init(testing.allocator);
    defer train.deinit();
    var test_part = std.ArrayList(u8).init(testing.allocator);
    defer test_part.deinit();
    var validation = std.ArrayList(u8).init(testing.allocator);
    defer validation.deinit();
    const result = try split(testing.allocator, text.items, .{ .test_share = 0.1, .validation_share = 0.1, .seed = 7 }, train.writer(), test_part.writer(), validation.writer());
    try testing.expectEqual(@as(usize, 10000), result.train + result.test_count + result.validation);
    try testing.expect(result.test_count > 900 and result.test_count < 1100);
    try testing.expect(result.validation > 900 and result.validation < 1100);

    // Adding records does not move the old ones.
    var more = std.ArrayList(u8).init(testing.allocator);
    defer more.deinit();
    try more.appendSlice(text.items);
    try more.appendSlice("{\"id\":\"new\"}\n");
    var test_again = std.ArrayList(u8).init(testing.allocator);
    defer test_again.deinit();
    const sink = std.io.null_writer;
    _ = try split(testing.allocator, more.items, .{ .test_share = 0.1, .validation_share = 0.1, .seed = 7 }, sink, test_again.writer(), sink);
    try testing.expect(std.mem.startsWith(u8, test_again.items, test_part.items));

    // With a key, all five records of a conversation land in the same part.
    test_part.clearRetainingCapacity();
    _ = try split(testing.allocator, text.items, .{ .test_share = 0.2, .key = "conversation" }, sink, test_part.writer(), sink);
    var it = lines.Lines.init(test_part.items);
    var count: usize = 0;
    while (it.next()) |_| count += 1;
    try testing.expectEqual(@as(usize, 0), count % 5);
}

test "sample keeps file order and shuffle keeps every record" {
    const data = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n";
    var out = std.ArrayList(u8).init(testing.allocator);
    defer out.deinit();
    try testing.expectEqual(@as(usize, 3), try sample(testing.allocator, data, 3, 42, out.writer()));
    var it = lines.Lines.init(out.items);
    var last: i64 = 0;
    while (it.next()) |line| {
        const n = try std.fmt.parseInt(i64, line, 10);
        try testing.expect(n > last);
        last = n;
    }
    var again = std.ArrayList(u8).init(testing.allocator);
    defer again.deinit();
    _ = try sample(testing.allocator, data, 3, 42, again.writer());
    try testing.expectEqualStrings(out.items, again.items);

    out.clearRetainingCapacity();
    try testing.expectEqual(@as(usize, 10), try sample(testing.allocator, data, 50, 1, out.writer()));
    try testing.expectEqualStrings(data, out.items);

    out.clearRetainingCapacity();
    try testing.expectEqual(@as(usize, 10), try shuffle(testing.allocator, data, 3, out.writer()));
    try testing.expect(!std.mem.eql(u8, data, out.items));
    var total: i64 = 0;
    it = lines.Lines.init(out.items);
    while (it.next()) |line| total += try std.fmt.parseInt(i64, line, 10);
    try testing.expectEqual(@as(i64, 55), total);
}
