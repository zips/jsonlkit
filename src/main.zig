//! jsonlkit: check, describe, dedupe, split and sample JSONL datasets.

const std = @import("std");
const commands = @import("commands.zig");

pub const version = "0.1.0";

const usage =
    \\Usage: jsonlkit COMMAND FILE [options]
    \\
    \\Commands for JSONL files (one JSON record per line), such as fine-tuning sets, eval sets and logs.
    \\FILE can be - to read standard input.
    \\
    \\  check FILE      list every line that is not a valid record, with its line and column
    \\      --require KEYS     comma-separated keys every record must have
    \\      --any              allow records that are not objects (arrays, strings, numbers)
    \\  stats FILE      records, size, a token estimate, and which keys appear with which types
    \\      --json             print the numbers as JSON
    \\  dedupe FILE     remove repeated records, keeping the first; spacing inside the JSON is ignored
    \\      --key KEY          treat records with the same value of KEY as repeats
    \\      -o FILE            write here instead of to standard output
    \\  split FILE      write FILE.train.jsonl, FILE.test.jsonl and, with --val, FILE.val.jsonl
    \\      --test SHARE       share for testing, 0.1 by default
    \\      --val SHARE        share for validation, 0 by default
    \\      --key KEY          keep records with the same value of KEY together, such as one conversation
    \\      --seed N           a different seed gives a different split
    \\      -o PREFIX          name the files PREFIX.train.jsonl and so on
    \\  sample FILE -n N   N records picked at random, kept in file order
    \\  shuffle FILE       every record in random order
    \\      --seed N           the same seed gives the same result (default 0)
    \\      -o FILE            write here instead of to standard output
    \\
    \\Exit status: 0 when all is well, 1 when check finds problems, 2 when the command is wrong.
    \\
;

const Options = struct {
    command: []const u8 = "",
    file: ?[]const u8 = null,
    output: ?[]const u8 = null,
    require: []const []const u8 = &.{},
    any_value: bool = false,
    json: bool = false,
    key: ?[]const u8 = null,
    test_share: f64 = 0.1,
    validation_share: f64 = 0,
    seed: u64 = 0,
    count: ?usize = null,
};

const UsageError = error{Usage};

var usage_message: []const u8 = "";
var usage_buffer: [512]u8 = undefined;

fn fail(comptime format: []const u8, args: anytype) UsageError {
    usage_message = std.fmt.bufPrint(&usage_buffer, format, args) catch format;
    return error.Usage;
}

fn value(args: []const []const u8, i: *usize) UsageError![]const u8 {
    if (i.* + 1 >= args.len) return fail("{s} needs a value", .{args[i.*]});
    i.* += 1;
    return args[i.*];
}

fn share(text: []const u8, name: []const u8) UsageError!f64 {
    const number = std.fmt.parseFloat(f64, text) catch return fail("{s} must be a number from 0 to 1, like 0.1", .{name});
    if (!(number >= 0 and number < 1)) return fail("{s} must be from 0 to below 1, like 0.1", .{name});
    return number;
}

fn parseArgs(gpa: std.mem.Allocator, args: []const []const u8) !Options {
    var options = Options{};
    if (args.len == 0) return fail("give a command (see jsonlkit --help)", .{});
    options.command = args[0];
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            options.output = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--require")) {
            var keys = std.ArrayList([]const u8).init(gpa);
            var parts = std.mem.splitScalar(u8, try value(args, &i), ',');
            while (parts.next()) |part| {
                const key = std.mem.trim(u8, part, " ");
                if (key.len > 0) try keys.append(key);
            }
            options.require = try keys.toOwnedSlice();
        } else if (std.mem.eql(u8, arg, "--any")) {
            options.any_value = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            options.json = true;
        } else if (std.mem.eql(u8, arg, "--key")) {
            options.key = try value(args, &i);
        } else if (std.mem.eql(u8, arg, "--test")) {
            options.test_share = try share(try value(args, &i), "--test");
        } else if (std.mem.eql(u8, arg, "--val")) {
            options.validation_share = try share(try value(args, &i), "--val");
        } else if (std.mem.eql(u8, arg, "--seed")) {
            const text = try value(args, &i);
            options.seed = std.fmt.parseInt(u64, text, 10) catch return fail("--seed must be a whole number", .{});
        } else if (std.mem.eql(u8, arg, "-n")) {
            const text = try value(args, &i);
            options.count = std.fmt.parseInt(usize, text, 10) catch return fail("-n must be a whole number", .{});
        } else if (arg.len > 1 and arg[0] == '-') {
            return fail("unknown option {s} (see jsonlkit --help)", .{arg});
        } else if (options.file == null) {
            options.file = arg;
        } else {
            return fail("give one file; {s} is one too many", .{arg});
        }
    }
    if (options.test_share + options.validation_share >= 1) return fail("--test and --val together must leave something for training", .{});
    return options;
}

fn readInput(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.mem.eql(u8, path, "-")) return std.io.getStdIn().readToEndAlloc(gpa, std.math.maxInt(usize));
    return std.fs.cwd().readFileAlloc(gpa, path, std.math.maxInt(usize)) catch |err| switch (err) {
        error.FileNotFound => fail("no such file: {s}", .{path}),
        error.IsDir => fail("{s} is a folder, not a file", .{path}),
        else => err,
    };
}

/// Where a command writes: a file named with -o, or standard output.
const Output = struct {
    file: std.fs.File,
    owned: bool,
    buffer: std.io.BufferedWriter(64 * 1024, std.fs.File.Writer),

    fn open(path: ?[]const u8) !Output {
        const file = if (path) |p| try std.fs.cwd().createFile(p, .{}) else std.io.getStdOut();
        return .{ .file = file, .owned = path != null, .buffer = .{ .unbuffered_writer = file.writer() } };
    }

    fn writer(self: *Output) std.io.BufferedWriter(64 * 1024, std.fs.File.Writer).Writer {
        return self.buffer.writer();
    }

    fn close(self: *Output) !void {
        try self.buffer.flush();
        if (self.owned) self.file.close();
    }
};

fn baseName(path: []const u8) []const u8 {
    for ([_][]const u8{ ".jsonl", ".ndjson", ".json" }) |ext| {
        if (std.mem.endsWith(u8, path, ext)) return path[0 .. path.len - ext.len];
    }
    return path;
}

fn run(gpa: std.mem.Allocator, args: []const []const u8) !u8 {
    const stderr = std.io.getStdErr().writer();
    if (args.len > 0 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "help"))) {
        try std.io.getStdOut().writeAll(usage);
        return 0;
    }
    if (args.len > 0 and (std.mem.eql(u8, args[0], "--version") or std.mem.eql(u8, args[0], "version"))) {
        try std.io.getStdOut().writer().print("jsonlkit {s}\n", .{version});
        return 0;
    }
    const options = try parseArgs(gpa, args);
    const known = [_][]const u8{ "check", "stats", "dedupe", "split", "sample", "shuffle" };
    for (known) |name| {
        if (std.mem.eql(u8, options.command, name)) break;
    } else return fail("unknown command {s} (see jsonlkit --help)", .{options.command});
    const path = options.file orelse return fail("give the file for {s}, or - for standard input", .{options.command});
    const data = try readInput(gpa, path);
    defer gpa.free(data);
    const name = if (std.mem.eql(u8, path, "-")) "stdin" else path;
    const command = options.command;

    if (std.mem.eql(u8, command, "check")) {
        var out = try Output.open(null);
        const result = try commands.check(gpa, name, data, .{ .require = options.require, .any_value = options.any_value }, out.writer());
        if (result.problems == 0) {
            try out.writer().print("{s}: {d} records, no problems\n", .{ name, result.records });
        } else {
            try out.writer().print("{s}: {d} records, {d} with problems\n", .{ name, result.records, result.problems });
        }
        try out.close();
        return if (result.problems == 0) 0 else 1;
    }
    if (std.mem.eql(u8, command, "stats")) {
        var stats = try commands.collectStats(gpa, data);
        defer stats.deinit(gpa);
        var out = try Output.open(null);
        try commands.writeStats(stats, options.json, out.writer());
        try out.close();
        return 0;
    }
    if (std.mem.eql(u8, command, "dedupe")) {
        var out = try Output.open(options.output);
        const result = try commands.dedupe(gpa, data, options.key, out.writer());
        try out.close();
        try stderr.print("kept {d}, removed {d} repeated\n", .{ result.kept, result.removed });
        return 0;
    }
    if (std.mem.eql(u8, command, "split")) {
        if (options.output == null and std.mem.eql(u8, path, "-")) return fail("give -o PREFIX when reading standard input", .{});
        const prefix = options.output orelse baseName(path);
        const train_name = try std.fmt.allocPrint(gpa, "{s}.train.jsonl", .{prefix});
        defer gpa.free(train_name);
        const test_name = try std.fmt.allocPrint(gpa, "{s}.test.jsonl", .{prefix});
        defer gpa.free(test_name);
        const val_name = try std.fmt.allocPrint(gpa, "{s}.val.jsonl", .{prefix});
        defer gpa.free(val_name);
        var train = try Output.open(train_name);
        var test_out = try Output.open(test_name);
        const with_validation = options.validation_share > 0;
        var validation = if (with_validation) try Output.open(val_name) else null;
        const sink = std.io.null_writer;
        const result = if (validation) |*v|
            try commands.split(gpa, data, .{ .test_share = options.test_share, .validation_share = options.validation_share, .seed = options.seed, .key = options.key }, train.writer(), test_out.writer(), v.writer())
        else
            try commands.split(gpa, data, .{ .test_share = options.test_share, .seed = options.seed, .key = options.key }, train.writer(), test_out.writer(), sink);
        try train.close();
        try test_out.close();
        if (validation) |*v| try v.close();
        try stderr.print("{s}: {d}\n{s}: {d}\n", .{ train_name, result.train, test_name, result.test_count });
        if (with_validation) try stderr.print("{s}: {d}\n", .{ val_name, result.validation });
        return 0;
    }
    if (std.mem.eql(u8, command, "sample")) {
        const n = options.count orelse return fail("sample needs -n, the number of records", .{});
        var out = try Output.open(options.output);
        _ = try commands.sample(gpa, data, n, options.seed, out.writer());
        try out.close();
        return 0;
    }
    // shuffle
    var out = try Output.open(options.output);
    _ = try commands.shuffle(gpa, data, options.seed, out.writer());
    try out.close();
    return 0;
}

pub fn main() u8 {
    const gpa = std.heap.smp_allocator;
    const args = std.process.argsAlloc(gpa) catch return 2;
    defer std.process.argsFree(gpa, args);
    const stderr = std.io.getStdErr().writer();
    return run(gpa, args[1..]) catch |err| switch (err) {
        error.Usage => {
            stderr.print("jsonlkit: {s}\n", .{usage_message}) catch {};
            return 2;
        },
        error.BrokenPipe => 0,
        else => {
            stderr.print("jsonlkit: {s}\n", .{@errorName(err)}) catch {};
            return 1;
        },
    };
}

test {
    _ = commands;
    _ = @import("lines.zig");
}

test "options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const o = try parseArgs(arena.allocator(), &.{ "split", "data.jsonl", "--test", "0.2", "--val", "0.1", "--key", "id", "--seed", "9" });
    try std.testing.expectEqualStrings("data.jsonl", o.file.?);
    try std.testing.expectEqual(@as(f64, 0.2), o.test_share);
    try std.testing.expectEqual(@as(u64, 9), o.seed);
    const r = try parseArgs(arena.allocator(), &.{ "check", "f", "--require", "messages, id" });
    try std.testing.expectEqual(@as(usize, 2), r.require.len);
    try std.testing.expectEqualStrings("id", r.require[1]);
    try std.testing.expectError(error.Usage, parseArgs(arena.allocator(), &.{ "split", "f", "--test", "0.6", "--val", "0.5" }));
    try std.testing.expectError(error.Usage, parseArgs(arena.allocator(), &.{ "check", "a", "b" }));
    try std.testing.expectError(error.Usage, parseArgs(arena.allocator(), &.{ "check", "--nope" }));
    try std.testing.expectEqualStrings("data", baseName("data.jsonl"));
}
