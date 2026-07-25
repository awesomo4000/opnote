//! opnote core — pure helpers for timestamp formatting, JSON encoding, and
//! ops.log entry rendering. Kept free of I/O so they can be unit tested.

const std = @import("std");

pub const List = std.ArrayListUnmanaged(u8);

/// Format a Unix epoch (seconds, UTC) as `YYYY-MM-DDTHH:MM:SSZ`.
pub fn formatIsoTimestamp(buf: *[20]u8, epoch_secs: i64) []const u8 {
    const es: u64 = @intCast(epoch_secs);
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = es };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const ds = epoch.getDaySeconds();

    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u32, month_day.day_index) + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch unreachable; // buffer is always large enough
}

/// Append `s` to `list` as a JSON string literal (including surrounding
/// quotes), escaping per RFC 8259. Non-ASCII bytes are emitted verbatim as
/// valid UTF-8.
pub fn appendJsonString(list: *List, gpa: std.mem.Allocator, s: []const u8) !void {
    try list.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try list.appendSlice(gpa, "\\\""),
            '\\' => try list.appendSlice(gpa, "\\\\"),
            '\n' => try list.appendSlice(gpa, "\\n"),
            '\r' => try list.appendSlice(gpa, "\\r"),
            '\t' => try list.appendSlice(gpa, "\\t"),
            0x08 => try list.appendSlice(gpa, "\\b"),
            0x0c => try list.appendSlice(gpa, "\\f"),
            else => {
                if (c < 0x20) {
                    var ebuf: [6]u8 = undefined;
                    const e = std.fmt.bufPrint(&ebuf, "\\u{x:0>4}", .{c}) catch unreachable;
                    try list.appendSlice(gpa, e);
                } else {
                    try list.append(gpa, c);
                }
            },
        }
    }
    try list.append(gpa, '"');
}

/// Build a single JSONL note entry (no trailing newline). Key order:
/// timestamp, type, note, operator, [tag].
pub fn buildNoteEntry(
    list: *List,
    gpa: std.mem.Allocator,
    timestamp: []const u8,
    note: []const u8,
    operator: []const u8,
    tag: ?[]const u8,
) !void {
    try list.appendSlice(gpa, "{\"timestamp\": ");
    try appendJsonString(list, gpa, timestamp);
    try list.appendSlice(gpa, ", \"type\": \"note\", \"note\": ");
    try appendJsonString(list, gpa, note);
    try list.appendSlice(gpa, ", \"operator\": ");
    try appendJsonString(list, gpa, operator);
    if (tag) |t| {
        try list.appendSlice(gpa, ", \"tag\": ");
        try appendJsonString(list, gpa, t);
    }
    try list.append(gpa, '}');
}

// --- merge --------------------------------------------------------------

/// A sortable unit of a log file: one conforming JSONL entry plus any
/// non-conforming lines that immediately follow it (they may be context for
/// that entry, so they travel with it). Lines before the first entry in a
/// file form a block with an empty key, which sorts ahead of everything.
pub const Block = struct {
    key: []const u8,
    seq: usize,
    bytes: []const u8,
};

pub const MergeResult = struct {
    output: []const u8,
    entries: usize,
    duplicates: usize,
    attached: usize,
};

/// If `line` parses as a JSON object with a string `timestamp` field, return
/// the timestamp. `arena` must be an arena allocator; parse results leak into it.
pub fn entryTimestamp(arena: std.mem.Allocator, line: []const u8) ?[]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch return null;
    switch (value) {
        .object => {},
        else => return null,
    }
    const v = value.object.get("timestamp") orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

/// Split one file's content into blocks, appending to `blocks`. Original line
/// bytes are preserved verbatim (blocks are slices of `content`). `seq` is a
/// running sequence number across all input files so the sort is stable.
pub fn collectBlocks(
    arena: std.mem.Allocator,
    blocks: *std.ArrayListUnmanaged(Block),
    content: []const u8,
    seq: *usize,
    attached: *usize,
) !void {
    var pos: usize = 0;
    var start: ?usize = null;
    var end: usize = 0;
    var key: []const u8 = "";
    while (pos < content.len) {
        const nl = std.mem.findScalarPos(u8, content, pos, '\n') orelse content.len;
        const line = content[pos..nl];
        const next = if (nl == content.len) content.len else nl + 1;
        if (entryTimestamp(arena, line)) |ts| {
            if (start) |s| {
                try blocks.append(arena, .{ .key = key, .seq = seq.*, .bytes = content[s..end] });
                seq.* += 1;
            }
            start = pos;
            end = nl;
            key = ts;
        } else if (line.len == 0 and next == content.len) {
            // The emptiness after a final newline, not a data line.
            break;
        } else {
            attached.* += 1;
            if (start == null) {
                start = pos;
                key = "";
            }
            end = nl;
        }
        pos = next;
    }
    if (start) |s| {
        try blocks.append(arena, .{ .key = key, .seq = seq.*, .bytes = content[s..end] });
        seq.* += 1;
    }
}

fn blockLessThan(_: void, a: Block, b: Block) bool {
    return switch (std.mem.order(u8, a.key, b.key)) {
        .lt => true,
        .gt => false,
        .eq => a.seq < b.seq,
    };
}

/// Merge the contents of several log files: stable sort by timestamp (ISO-8601
/// UTC strings sort correctly as bytes), dropping byte-identical duplicate
/// blocks. Returns the merged JSONL (with trailing newline) plus counts.
pub fn mergeContents(arena: std.mem.Allocator, contents: []const []const u8) !MergeResult {
    var blocks: std.ArrayListUnmanaged(Block) = .empty;
    var seq: usize = 0;
    var attached: usize = 0;
    for (contents) |c| try collectBlocks(arena, &blocks, c, &seq, &attached);

    std.mem.sort(Block, blocks.items, {}, blockLessThan);

    var out: List = .empty;
    var kept: usize = 0;
    var dups: usize = 0;
    for (blocks.items, 0..) |b, i| {
        // A duplicate can only sort within the run of equal keys; scan it.
        var dup = false;
        var j = i;
        while (j > 0) {
            j -= 1;
            const p = blocks.items[j];
            if (!std.mem.eql(u8, p.key, b.key)) break;
            if (std.mem.eql(u8, p.bytes, b.bytes)) {
                dup = true;
                break;
            }
        }
        if (dup) {
            dups += 1;
            continue;
        }
        kept += 1;
        try out.appendSlice(arena, b.bytes);
        try out.append(arena, '\n');
    }
    return .{ .output = out.items, .entries = kept, .duplicates = dups, .attached = attached };
}

test "formatIsoTimestamp formats a known epoch" {
    var buf: [20]u8 = undefined;
    // 1782638426 == 2026-06-28T09:20:26Z
    const ts = formatIsoTimestamp(&buf, 1782638426);
    try std.testing.expectEqualStrings("2026-06-28T09:20:26Z", ts);
}

test "appendJsonString escapes specials" {
    const gpa = std.testing.allocator;
    var list: List = .empty;
    defer list.deinit(gpa);
    try appendJsonString(&list, gpa, "a\"b\\c\n\tz");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\tz\"", list.items);
}

test "buildNoteEntry without tag" {
    const gpa = std.testing.allocator;
    var list: List = .empty;
    defer list.deinit(gpa);
    try buildNoteEntry(&list, gpa, "2026-06-28T09:20:26Z", "hello world test note", "aarhodes", null);
    try std.testing.expectEqualStrings(
        "{\"timestamp\": \"2026-06-28T09:20:26Z\", \"type\": \"note\", \"note\": \"hello world test note\", \"operator\": \"aarhodes\"}",
        list.items,
    );
}

test "buildNoteEntry with tag" {
    const gpa = std.testing.allocator;
    var list: List = .empty;
    defer list.deinit(gpa);
    try buildNoteEntry(&list, gpa, "2026-06-28T09:20:26Z", "foo bar baz", "aarhodes", "deploy");
    try std.testing.expectEqualStrings(
        "{\"timestamp\": \"2026-06-28T09:20:26Z\", \"type\": \"note\", \"note\": \"foo bar baz\", \"operator\": \"aarhodes\", \"tag\": \"deploy\"}",
        list.items,
    );
}

test "entryTimestamp accepts entries and rejects junk" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ts = entryTimestamp(arena, "{\"timestamp\": \"2026-06-28T09:20:26Z\", \"type\": \"note\"}");
    try std.testing.expectEqualStrings("2026-06-28T09:20:26Z", ts.?);

    try std.testing.expect(entryTimestamp(arena, "not json at all") == null);
    try std.testing.expect(entryTimestamp(arena, "[1, 2, 3]") == null);
    try std.testing.expect(entryTimestamp(arena, "{\"type\": \"note\"}") == null);
    try std.testing.expect(entryTimestamp(arena, "{\"timestamp\": 42}") == null);
}

fn entry(comptime ts: []const u8, comptime text: []const u8) []const u8 {
    return "{\"timestamp\": \"" ++ ts ++ "\", \"type\": \"note\", \"note\": \"" ++ text ++ "\", \"operator\": \"op\"}";
}

test "mergeContents interleaves two files by timestamp" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = comptime (entry("2026-06-28T09:00:00Z", "a1") ++ "\n" ++ entry("2026-06-28T11:00:00Z", "a2") ++ "\n");
    const b = comptime (entry("2026-06-28T10:00:00Z", "b1") ++ "\n" ++ entry("2026-06-28T12:00:00Z", "b2") ++ "\n");
    const result = try mergeContents(arena, &.{ a, b });

    const want = comptime (entry("2026-06-28T09:00:00Z", "a1") ++ "\n" ++
        entry("2026-06-28T10:00:00Z", "b1") ++ "\n" ++
        entry("2026-06-28T11:00:00Z", "a2") ++ "\n" ++
        entry("2026-06-28T12:00:00Z", "b2") ++ "\n");
    try std.testing.expectEqualStrings(want, result.output);
    try std.testing.expectEqual(@as(usize, 4), result.entries);
    try std.testing.expectEqual(@as(usize, 0), result.duplicates);
}

test "mergeContents is stable for equal timestamps" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = comptime (entry("2026-06-28T09:00:00Z", "first") ++ "\n");
    const b = comptime (entry("2026-06-28T09:00:00Z", "second") ++ "\n");
    const result = try mergeContents(arena, &.{ a, b });
    try std.testing.expectEqualStrings(
        comptime (entry("2026-06-28T09:00:00Z", "first") ++ "\n" ++ entry("2026-06-28T09:00:00Z", "second") ++ "\n"),
        result.output,
    );
}

test "mergeContents keeps non-conforming lines attached to the entry above" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = comptime (entry("2026-06-28T09:00:00Z", "a1") ++ "\ncontinuation of a1\n" ++ entry("2026-06-28T11:00:00Z", "a2") ++ "\n");
    const b = comptime (entry("2026-06-28T10:00:00Z", "b1") ++ "\n");
    const result = try mergeContents(arena, &.{ a, b });

    const want = comptime (entry("2026-06-28T09:00:00Z", "a1") ++ "\ncontinuation of a1\n" ++
        entry("2026-06-28T10:00:00Z", "b1") ++ "\n" ++
        entry("2026-06-28T11:00:00Z", "a2") ++ "\n");
    try std.testing.expectEqualStrings(want, result.output);
    try std.testing.expectEqual(@as(usize, 1), result.attached);
}

test "mergeContents puts leading junk first and keeps it in order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = comptime ("# header comment\n" ++ entry("2026-06-28T10:00:00Z", "a1") ++ "\n");
    const b = comptime (entry("2026-06-28T09:00:00Z", "b1") ++ "\n");
    const result = try mergeContents(arena, &.{ a, b });

    const want = comptime ("# header comment\n" ++
        entry("2026-06-28T09:00:00Z", "b1") ++ "\n" ++
        entry("2026-06-28T10:00:00Z", "a1") ++ "\n");
    try std.testing.expectEqualStrings(want, result.output);
}

test "mergeContents drops byte-identical duplicate blocks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const shared = comptime (entry("2026-06-28T09:00:00Z", "shared") ++ "\n");
    const a = comptime (shared ++ entry("2026-06-28T10:00:00Z", "a-only") ++ "\n");
    const b = comptime (shared ++ entry("2026-06-28T11:00:00Z", "b-only") ++ "\n");
    const result = try mergeContents(arena, &.{ a, b });

    const want = comptime (shared ++
        entry("2026-06-28T10:00:00Z", "a-only") ++ "\n" ++
        entry("2026-06-28T11:00:00Z", "b-only") ++ "\n");
    try std.testing.expectEqualStrings(want, result.output);
    try std.testing.expectEqual(@as(usize, 3), result.entries);
    try std.testing.expectEqual(@as(usize, 1), result.duplicates);
}
