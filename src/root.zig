//! opnote core — pure helpers for timestamp formatting, JSON encoding, and
//! ops.log entry rendering. Kept free of I/O so they can be unit tested.

const std = @import("std");

pub const List = std.ArrayListUnmanaged(u8);

/// Format a Unix epoch (seconds, UTC) as `YYYY-MM-DDTHH:MM:SSZ` — the exact
/// shape produced by Python's `datetime.now(timezone.utc).strftime`.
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
/// valid UTF-8 — this stays interoperable with Python's json.loads.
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

/// Build a single JSONL note entry (no trailing newline). Key order matches
/// the Python writer: timestamp, type, note, operator, [tag].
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
