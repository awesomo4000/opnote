//! opnote — log an operator note to ops.log.
//!
//! A small standalone notes log. By default it operates on `ops.log` in the
//! current directory. Run `opnote init` once to create it, then append notes.
//! `-f/--file` selects a different file and `-C/--directory` a different
//! working directory.

const std = @import("std");
const Io = std.Io;
const opnote = @import("opnote");

const DEFAULT_FILE = "ops.log";

const HELP =
    \\Usage: opnote [OPTIONS] [MESSAGE]...
    \\       opnote init [OPTIONS]
    \\       opnote merge [OPTIONS] FILE...
    \\
    \\  Log an operator note to ops.log in the current directory.
    \\
    \\  Run 'opnote init' once to create ops.log, then append notes.
    \\
    \\  'opnote merge' combines several log files into one, sorted by
    \\  timestamp, writing to stdout (or -o FILE, backing up FILE first).
    \\
    \\  Examples:
    \\    opnote init
    \\    opnote started the nightly backup
    \\    opnote -t bug login page returns 500
    \\    opnote -t todo follow up on ticket 142
    \\    opnote --view
    \\    opnote --view -n 50
    \\    opnote -C ../project -t deploy note from another directory
    \\    opnote merge a/ops.log b/ops.log -o ops.log
    \\    find . -name ops.log | xargs opnote merge
    \\
    \\Options:
    \\  -t, --tag TEXT       Category tag (e.g. deploy, bug, todo)
    \\  -v, --view           View recent notes
    \\  -n, --count INTEGER  Number of entries to show (with --view)
    \\  -f, --file PATH      ops.log file to use (default: ./ops.log)
    \\  -C, --directory DIR  Operate in DIR instead of the current directory
    \\  -o, --output PATH    Write merged log to PATH (with merge; default: stdout)
    \\  --help               Show this message and exit.
    \\
;

const Args = struct {
    tag: ?[]const u8 = null,
    view: bool = false,
    count: i64 = 20,
    file: ?[]const u8 = null,
    directory: ?[]const u8 = null,
    output: ?[]const u8 = null,
    help: bool = false,
    message: std.ArrayListUnmanaged([]const u8) = .empty,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);

    var args: Args = .{};
    parseArgs(arena, argv, &args) catch |err| switch (err) {
        error.BadUsage => std.process.exit(2),
        else => return err,
    };

    if (args.help) {
        try stdout(io, HELP);
        return;
    }

    // `init` is a subcommand when it is the first positional argument, so both
    // `opnote init -C dir` and `opnote -C dir init` work.
    if (args.message.items.len >= 1 and std.mem.eql(u8, args.message.items[0], "init")) {
        const path = try resolveTarget(io, arena, args);
        try initLog(io, arena, path, init.environ_map);
        return;
    }

    if (args.message.items.len >= 1 and std.mem.eql(u8, args.message.items[0], "merge")) {
        try mergeCmd(io, arena, args);
        return;
    }

    if (args.output != null) {
        try stderr(io, "Error: -o/--output is only valid with 'merge'\n");
        std.process.exit(2);
    }

    if (args.view) {
        const path = try resolveTarget(io, arena, args);
        try viewLog(io, arena, path, args);
        return;
    }

    if (args.message.items.len == 0) {
        try stdout(io,
            \\Usage: opnote <message>
            \\       opnote --view
            \\       opnote init
            \\
        );
        return;
    }

    const path = try resolveTarget(io, arena, args);
    try writeNote(io, arena, path, args, init.environ_map);
}

// --- commands -----------------------------------------------------------

/// Create `path` with an initial "ops.log started" note. Refuses to clobber an
/// existing file, and never creates the containing directory (that has already
/// been validated to exist by `resolveTarget`).
fn initLog(io: Io, arena: std.mem.Allocator, path: []const u8, env: *std.process.Environ.Map) !void {
    const file = Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => {
            try stdout(io, try std.fmt.allocPrint(arena, "  ops.log already exists at {s} (not overwriting)\n", .{path}));
            return;
        },
        else => return err,
    };
    defer file.close(io);

    var ts_buf: [20]u8 = undefined;
    const ts = opnote.formatIsoTimestamp(&ts_buf, Io.Clock.real.now(io).toSeconds());
    var line: opnote.List = .empty;
    try opnote.buildNoteEntry(&line, arena, ts, "ops.log started", currentUser(env), null);
    try line.append(arena, '\n');
    try file.writeStreamingAll(io, line.items);

    try stdout(io, try std.fmt.allocPrint(arena, "  Initialized ops.log at {s}\n", .{path}));
}

/// Append a note to an existing `path`. Errors (with guidance) if it is absent.
fn writeNote(io: Io, arena: std.mem.Allocator, path: []const u8, args: Args, env: *std.process.Environ.Map) !void {
    const text = try std.mem.join(arena, " ", args.message.items);

    const file = Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only }) catch |err| switch (err) {
        error.FileNotFound => return noLogError(io, arena, path, args),
        else => return err,
    };
    defer file.close(io);

    var ts_buf: [20]u8 = undefined;
    const ts = opnote.formatIsoTimestamp(&ts_buf, Io.Clock.real.now(io).toSeconds());
    var line: opnote.List = .empty;
    try opnote.buildNoteEntry(&line, arena, ts, text, currentUser(env), args.tag);
    try line.append(arena, '\n');

    const end = try file.length(io);
    try file.writePositionalAll(io, line.items, end);

    // Confirmation: "  [YYYY-MM-DD HH:MM:SS UTC]{ [tag]} text"
    const short_ts = try std.fmt.allocPrint(arena, "{s} {s}", .{ ts[0..10], ts[11..19] });
    const out = if (args.tag) |t|
        try std.fmt.allocPrint(arena, "  [{s} UTC] [{s}] {s}\n", .{ short_ts, t, text })
    else
        try std.fmt.allocPrint(arena, "  [{s} UTC] {s}\n", .{ short_ts, text });
    try stdout(io, out);
}

const MAX_LOG_BYTES = 64 * 1024 * 1024;

/// Merge the log files given as positional arguments: all inputs are read
/// fully first, entries are stably sorted by timestamp, and the result goes
/// to stdout — or to `-o FILE`, backing up an existing FILE before it is
/// replaced atomically. Non-entry lines travel with the entry above them.
fn mergeCmd(io: Io, arena: std.mem.Allocator, args: Args) !void {
    if (args.file != null) {
        try stderr(io, "Error: 'merge' takes log files as arguments; -f is not supported\n");
        std.process.exit(2);
    }
    const inputs = args.message.items[1..];
    if (inputs.len == 0) {
        try stderr(io, "Usage: opnote merge FILE [FILE...]\n");
        std.process.exit(2);
    }

    const contents = try arena.alloc([]const u8, inputs.len);
    for (inputs, 0..) |in, idx| {
        const path = try underDir(arena, args.directory, in);
        contents[idx] = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_LOG_BYTES)) catch |err| switch (err) {
            error.FileNotFound => {
                try stderr(io, try std.fmt.allocPrint(arena, "Error: cannot read '{s}': no such file\n", .{path}));
                std.process.exit(1);
            },
            else => return err,
        };
    }

    const result = try opnote.mergeContents(arena, contents);

    var stats: opnote.List = .empty;
    try appendFmt(&stats, arena, "{d} {s} from {d} {s}", .{
        result.entries, plural(result.entries, "entry", "entries"), inputs.len, plural(inputs.len, "file", "files"),
    });
    if (result.duplicates > 0) {
        try appendFmt(&stats, arena, ", {d} {s} removed", .{ result.duplicates, plural(result.duplicates, "duplicate", "duplicates") });
    }
    if (result.attached > 0) {
        try appendFmt(&stats, arena, ", {d} non-entry {s} kept in place", .{ result.attached, plural(result.attached, "line", "lines") });
    }

    const out_arg = args.output orelse {
        try stdout(io, result.output);
        try stderr(io, try std.fmt.allocPrint(arena, "opnote merge: {s}\n", .{stats.items}));
        return;
    };

    const out_path = try underDir(arena, args.directory, out_arg);
    if (std.fs.path.dirnamePosix(out_path)) |dir| {
        if (dir.len > 0 and !pathExists(io, dir)) {
            try stderr(io, try std.fmt.allocPrint(arena,
                \\Error: directory '{s}' does not exist
                \\
            , .{dir}));
            std.process.exit(1);
        }
    }

    // Never lose the previous output file: copy it aside before replacing.
    // The inputs are already in memory, so `-o` may name one of them.
    var backup: ?[]const u8 = null;
    if (pathExists(io, out_path)) {
        var ts_buf: [20]u8 = undefined;
        const ts = opnote.formatIsoTimestamp(&ts_buf, Io.Clock.real.now(io).toSeconds());
        const bak = try std.fmt.allocPrint(arena, "{s}.bak-{s}{s}{s}-{s}{s}{s}", .{
            out_path, ts[0..4], ts[5..7], ts[8..10], ts[11..13], ts[14..16], ts[17..19],
        });
        const old = try Io.Dir.cwd().readFileAlloc(io, out_path, arena, .limited(MAX_LOG_BYTES));
        const bfile = Io.Dir.cwd().createFile(io, bak, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                try stderr(io, try std.fmt.allocPrint(arena, "Error: backup '{s}' already exists; not overwriting\n", .{bak}));
                std.process.exit(1);
            },
            else => return err,
        };
        defer bfile.close(io);
        try bfile.writeStreamingAll(io, old);
        backup = bak;
    }

    var af = try Io.Dir.cwd().createFileAtomic(io, out_path, .{ .replace = true });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, result.output);
    try af.replace(io);

    try stdout(io, try std.fmt.allocPrint(arena, "  Merged {s} into {s}\n", .{ stats.items, out_path }));
    if (backup) |bak| {
        try stdout(io, try std.fmt.allocPrint(arena, "  (previous {s} backed up to {s})\n", .{ out_path, bak }));
    }
}

fn viewLog(io: Io, arena: std.mem.Allocator, path: []const u8, args: Args) !void {
    const count = args.count;
    const filter_tag = args.tag;
    const data = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(MAX_LOG_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return noLogError(io, arena, path, args),
        else => return err,
    };
    if (data.len == 0) return stdout(io, "  (no ops.log entries yet)\n");

    // Parse each non-blank line as JSON; silently skip invalid lines.
    var entries: std.ArrayListUnmanaged(std.json.Value) = .empty;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch continue;
        switch (value) {
            .object => {},
            else => continue,
        }
        if (filter_tag) |ft| {
            const tag = getStr(value, "tag") orelse continue;
            if (!std.mem.eql(u8, tag, ft)) continue;
        }
        try entries.append(arena, value);
    }

    const total = entries.items.len;
    const n: usize = if (count <= 0) 0 else @min(@as(usize, @intCast(count)), total);
    const recent = entries.items[total - n ..];

    var out: opnote.List = .empty;
    if (filter_tag) |ft| {
        try appendFmt(&out, arena, "  === ops.log [{s}] ({d} of {d}) ===\n\n", .{ ft, recent.len, total });
    } else {
        try appendFmt(&out, arena, "  === ops.log (last {d} of {d}) ===\n\n", .{ n, total });
    }

    for (recent) |entry| {
        const ts = getStr(entry, "timestamp") orelse "";
        const date_part = if (ts.len >= 10) ts[0..10] else ts;
        const time_part = if (ts.len >= 19) ts[11..19] else "";
        const etype = getStr(entry, "type") orelse "?";
        const note_text = getStr(entry, "note") orelse "";
        const tool_name = getStr(entry, "tool") orelse "";

        if (std.mem.eql(u8, etype, "note")) {
            if (getStr(entry, "tag")) |tag| {
                try appendFmt(&out, arena, "  {s} {s} UTC  [{s}] {s}\n", .{ date_part, time_part, tag, note_text });
            } else {
                try appendFmt(&out, arena, "  {s} {s} UTC  {s}\n", .{ date_part, time_part, note_text });
            }
        } else if (std.mem.eql(u8, etype, "tool_start")) {
            try appendFmt(&out, arena, "  {s} {s} UTC  RUN  {s}\n", .{ date_part, time_part, tool_name });
        } else if (std.mem.eql(u8, etype, "tool_end")) {
            try appendFmt(&out, arena, "  {s} {s} UTC  END  {s} (exit={s})\n", .{ date_part, time_part, tool_name, exitCode(arena, entry) });
        } else {
            const tail = if (note_text.len > 0) note_text else tool_name;
            try appendFmt(&out, arena, "  {s} {s} UTC  {s}: {s}\n", .{ date_part, time_part, etype, tail });
        }
    }
    try out.appendSlice(arena, "\n");
    try stdout(io, out.items);
}

// --- argument parsing ---------------------------------------------------

/// Parse argv[opt_start..] with click-like semantics: options may be
/// interspersed with the positional message, `--` forces the rest positional,
/// and value options accept either a separate or an attached value.
fn parseArgs(arena: std.mem.Allocator, argv: []const []const u8, out: *Args) !void {
    var i: usize = 1; // skip program name
    var positional_only = false;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        const is_opt = !positional_only and a.len >= 2 and a[0] == '-';
        if (!is_opt) {
            try out.message.append(arena, a);
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            positional_only = true;
        } else if (std.mem.eql(u8, a, "--help")) {
            out.help = true;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--view")) {
            out.view = true;
        } else if (std.mem.eql(u8, a, "-t") or std.mem.eql(u8, a, "--tag")) {
            out.tag = try takeValue(argv, &i, a);
        } else if (std.mem.startsWith(u8, a, "--tag=")) {
            out.tag = a["--tag=".len..];
        } else if (a.len > 2 and std.mem.startsWith(u8, a, "-t")) {
            out.tag = a[2..];
        } else if (std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "--count")) {
            out.count = try parseCount(try takeValue(argv, &i, a));
        } else if (std.mem.startsWith(u8, a, "--count=")) {
            out.count = try parseCount(a["--count=".len..]);
        } else if (a.len > 2 and std.mem.startsWith(u8, a, "-n")) {
            out.count = try parseCount(a[2..]);
        } else if (std.mem.eql(u8, a, "-f") or std.mem.eql(u8, a, "--file")) {
            out.file = try takeValue(argv, &i, a);
        } else if (std.mem.startsWith(u8, a, "--file=")) {
            out.file = a["--file=".len..];
        } else if (a.len > 2 and std.mem.startsWith(u8, a, "-f")) {
            out.file = a[2..];
        } else if (std.mem.eql(u8, a, "-C") or std.mem.eql(u8, a, "--directory")) {
            out.directory = try takeValue(argv, &i, a);
        } else if (std.mem.startsWith(u8, a, "--directory=")) {
            out.directory = a["--directory=".len..];
        } else if (a.len > 2 and std.mem.startsWith(u8, a, "-C")) {
            out.directory = a[2..];
        } else if (std.mem.eql(u8, a, "-o") or std.mem.eql(u8, a, "--output")) {
            out.output = try takeValue(argv, &i, a);
        } else if (std.mem.startsWith(u8, a, "--output=")) {
            out.output = a["--output=".len..];
        } else if (a.len > 2 and std.mem.startsWith(u8, a, "-o")) {
            out.output = a[2..];
        } else {
            try errLine("Error: No such option: {s}", .{a});
            return error.BadUsage;
        }
    }
}

fn takeValue(argv: []const []const u8, i: *usize, opt: []const u8) ![]const u8 {
    if (i.* + 1 >= argv.len) {
        try errLine("Error: Option '{s}' requires an argument.", .{opt});
        return error.BadUsage;
    }
    i.* += 1;
    return argv[i.*];
}

fn parseCount(s: []const u8) !i64 {
    return std.fmt.parseInt(i64, s, 10) catch {
        try errLine("Error: Invalid value for '-n' / '--count': '{s}' is not a valid integer.", .{s});
        return error.BadUsage;
    };
}

// --- path resolution ----------------------------------------------------

/// Resolve the effective ops.log path from `-f/--file` and `-C/--directory`,
/// validating the combination. An absolute `-f` cannot be combined with `-C`
/// (the directory would be meaningless). The containing directory must already
/// exist — opnote never creates directories.
fn resolveTarget(io: Io, arena: std.mem.Allocator, args: Args) ![]const u8 {
    const file = args.file orelse DEFAULT_FILE;

    const path = blk: {
        if (std.fs.path.isAbsolutePosix(file)) {
            if (args.directory) |dir| {
                try stderr(io, try std.fmt.allocPrint(arena,
                    \\Error: -f path '{s}' is absolute and cannot be combined with -C '{s}'
                    \\
                , .{ file, dir }));
                std.process.exit(2);
            }
            break :blk file;
        }
        if (args.directory) |dir| {
            const sep: []const u8 = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
            break :blk try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ dir, sep, file });
        }
        break :blk file;
    };

    // The directory holding the log must exist; we do not create it.
    if (std.fs.path.dirnamePosix(path)) |dir| {
        if (dir.len > 0 and !pathExists(io, dir)) {
            try stderr(io, try std.fmt.allocPrint(arena,
                \\Error: directory '{s}' does not exist
                \\
            , .{dir}));
            std.process.exit(1);
        }
    }

    return path;
}

fn plural(n: usize, one: []const u8, many: []const u8) []const u8 {
    return if (n == 1) one else many;
}

/// Resolve `path` under `-C` when it is relative; absolute paths and paths
/// with no `-C` pass through unchanged.
fn underDir(arena: std.mem.Allocator, dir_opt: ?[]const u8, path: []const u8) ![]const u8 {
    const dir = dir_opt orelse return path;
    if (std.fs.path.isAbsolutePosix(path)) return path;
    const sep: []const u8 = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
    return std.fmt.allocPrint(arena, "{s}{s}{s}", .{ dir, sep, path });
}

// --- ops.log helpers ----------------------------------------------------

fn pathExists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Print the missing-log error, echoing back the user's own `-C`/`-f` flags so
/// the suggested `init` command is copy-pasteable.
fn noLogError(io: Io, arena: std.mem.Allocator, path: []const u8, args: Args) !void {
    const dir_part = if (args.directory) |d| try std.fmt.allocPrint(arena, " -C {s}", .{d}) else "";
    const file_part = if (args.file) |f| try std.fmt.allocPrint(arena, " -f {s}", .{f}) else "";
    try stderr(io, try std.fmt.allocPrint(arena,
        \\Error: no ops.log found at {s}
        \\Run 'opnote{s}{s} init' to create one.
        \\
    , .{ path, dir_part, file_part }));
    std.process.exit(1);
}

/// Render an "exit_code" field, which may be an integer or absent ("?").
fn exitCode(arena: std.mem.Allocator, entry: std.json.Value) []const u8 {
    const v = entry.object.get("exit_code") orelse return "?";
    return switch (v) {
        .integer => |n| std.fmt.allocPrint(arena, "{d}", .{n}) catch "?",
        .string => |s| s,
        else => "?",
    };
}

fn getStr(value: std.json.Value, key: []const u8) ?[]const u8 {
    const v = value.object.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn currentUser(env: *std.process.Environ.Map) []const u8 {
    inline for (.{ "LOGNAME", "USER", "LNAME", "USERNAME" }) |key| {
        if (env.get(key)) |v| {
            if (v.len > 0) return v;
        }
    }
    return "unknown";
}

// --- output helpers -----------------------------------------------------

fn appendFmt(out: *opnote.List, arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    try out.appendSlice(arena, try std.fmt.allocPrint(arena, fmt, args));
}

fn stdout(io: Io, bytes: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, bytes);
}

fn stderr(io: Io, bytes: []const u8) !void {
    try Io.File.stderr().writeStreamingAll(io, bytes);
}

fn errLine(comptime fmt: []const u8, args: anytype) !void {
    var threaded: Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var buf: [512]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    try stderr(io, s);
}

test {
    std.testing.refAllDecls(@This());
}
