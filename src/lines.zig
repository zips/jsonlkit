//! Splitting a buffer into JSONL lines, and checking one line.

const std = @import("std");

/// Yields each line without its "\n" or "\r\n". A last line without a newline counts;
/// a file that ends in "\n" has no extra empty line at the end.
pub const Lines = struct {
    data: []const u8,
    pos: usize = 0,
    number: usize = 0,

    pub fn init(data: []const u8) Lines {
        // A UTF-8 byte order mark at the start is not part of the first record.
        const start: usize = if (std.mem.startsWith(u8, data, "\xEF\xBB\xBF")) 3 else 0;
        return .{ .data = data, .pos = start };
    }

    pub fn next(self: *Lines) ?[]const u8 {
        if (self.pos >= self.data.len) return null;
        const rest = self.data[self.pos..];
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        var line = rest[0..end];
        self.pos += end + 1;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        self.number += 1;
        return line;
    }
};

pub const Problem = struct {
    column: usize,
    message: []const u8,
};

/// Parses one line as JSON. Returns the value, or what is wrong and where.
/// The value lives in `arena` until it is reset.
pub fn parse(arena: std.mem.Allocator, line: []const u8) union(enum) { value: std.json.Value, problem: Problem } {
    if (std.mem.trim(u8, line, " \t").len == 0) return .{ .problem = .{ .column = 1, .message = "empty line" } };
    var scanner = std.json.Scanner.initCompleteInput(arena, line);
    var diagnostics = std.json.Diagnostics{};
    scanner.enableDiagnostics(&diagnostics);
    const value = std.json.parseFromTokenSourceLeaky(std.json.Value, arena, &scanner, .{
        .duplicate_field_behavior = .@"error",
        .max_value_len = line.len,
    }) catch |err| {
        const message = switch (err) {
            error.DuplicateField => "the same key appears twice in one object",
            error.UnexpectedEndOfInput => "the line ends before the JSON does (cut off, or a value split over two lines?)",
            error.SyntaxError => "not valid JSON here",
            error.InvalidNumber, error.Overflow => "a number JSON cannot hold",
            error.OutOfMemory => "out of memory",
            else => "not valid JSON",
        };
        return .{ .problem = .{ .column = @intCast(@max(diagnostics.getColumn(), 1)), .message = message } };
    };
    return .{ .value = value };
}

pub fn typeName(value: std.json.Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "bool",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

test "lines: newline styles, byte order mark, no newline at the end" {
    var it = Lines.init("\xEF\xBB\xBF{\"a\":1}\r\n\n{\"b\":2}");
    try std.testing.expectEqualStrings("{\"a\":1}", it.next().?);
    try std.testing.expectEqualStrings("", it.next().?);
    try std.testing.expectEqualStrings("{\"b\":2}", it.next().?);
    try std.testing.expectEqual(@as(usize, 3), it.number);
    try std.testing.expect(it.next() == null);

    var ends = Lines.init("x\ny\n");
    try std.testing.expectEqualStrings("x", ends.next().?);
    try std.testing.expectEqualStrings("y", ends.next().?);
    try std.testing.expect(ends.next() == null);

    var empty = Lines.init("");
    try std.testing.expect(empty.next() == null);
}

test "parse: good lines and what is wrong with bad ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    switch (parse(a, "{\"text\": \"hi\", \"n\": [1, 2.5]}")) {
        .value => |v| try std.testing.expectEqualStrings("object", typeName(v)),
        .problem => return error.TestUnexpectedResult,
    }
    const cases = [_]struct { line: []const u8, column: usize, message: []const u8 }{
        .{ .line = "   ", .column = 1, .message = "empty line" },
        .{ .line = "{\"a\": 1,}", .column = 9, .message = "not valid JSON here" },
        .{ .line = "{\"a\": \"cut", .column = 11, .message = "the line ends before" },
        .{ .line = "{\"a\": 1, \"a\": 2}", .column = 0, .message = "the same key appears twice" },
    };
    for (cases) |case| {
        switch (parse(a, case.line)) {
            .value => return error.TestUnexpectedResult,
            .problem => |p| {
                try std.testing.expect(std.mem.startsWith(u8, p.message, case.message));
                if (case.column != 0) try std.testing.expectEqual(case.column, p.column);
            },
        }
    }
}
