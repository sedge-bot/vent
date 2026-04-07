const std = @import("std");
const vent_mod = @import("vent");

const Store = vent_mod.Store;
const Level = vent_mod.Level;
const Event = vent_mod.Event;

fn writeJsonString(writer: *std.Io.Writer, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{c});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const arena_alloc = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena_alloc);

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;
    defer stdout.flush() catch {};

    if (args.len < 2) {
        printUsage();
        return;
    }

    const cmd = args[1];
    const cmd_args = args[2..];

    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "help")) {
        printUsage();
        return;
    }
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        const want_json = for (cmd_args) |a| {
            if (std.mem.eql(u8, a, "--json")) break true;
        } else false;
        if (want_json) {
            try stdout.print("{{\"name\":\"vent\",\"version\":\"{s}\"}}\n", .{vent_mod.version});
        } else {
            try stdout.print("vent {s}\n", .{vent_mod.version});
        }
        return;
    }

    if (std.mem.eql(u8, cmd, "init")) {
        cmdInit(allocator, io, stdout, cmd_args) catch |err| dieOnError(err);
        return;
    }

    const store_dir = discoverStore(allocator, io, init.environ_map) catch |err| dieOnError(err);
    defer allocator.free(store_dir);

    var store = Store.open(allocator, io, store_dir) catch |err| dieOnError(err);
    defer store.deinit();

    if (std.mem.eql(u8, cmd, "emit")) {
        cmdEmit(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "list") or std.mem.eql(u8, cmd, "ls")) {
        cmdList(allocator, io, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "tail")) {
        cmdTail(allocator, io, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "search")) {
        cmdSearch(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "show")) {
        cmdShow(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else {
        die("unknown command: {s}", .{cmd});
    }
}

fn cmdInit(allocator: std.mem.Allocator, io: std.Io, stdout: *std.Io.Writer, args: []const [:0]const u8) !void {
    var json = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else {
            die("unexpected argument: {s}", .{arg});
        }
    }

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const store_dir = try std.fs.path.join(allocator, &.{ cwd, ".vent" });
    defer allocator.free(store_dir);

    std.Io.Dir.createDirAbsolute(io, store_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    const jsonl_path = try std.fs.path.join(allocator, &.{ store_dir, "events.jsonl" });
    defer allocator.free(jsonl_path);
    if (!fileExists(io, jsonl_path)) {
        const file = try std.Io.Dir.createFileAbsolute(io, jsonl_path, .{});
        file.close(io);
    }

    const gitignore_path = try std.fs.path.join(allocator, &.{ store_dir, ".gitignore" });
    defer allocator.free(gitignore_path);
    if (!fileExists(io, gitignore_path)) {
        const file = try std.Io.Dir.createFileAbsolute(io, gitignore_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "*.db\n*.db-wal\n*.db-shm\n");
    }

    var store = try Store.open(allocator, io, store_dir);
    defer store.deinit();

    if (json) {
        try stdout.print("{{\"store\":\"{s}\"}}\n", .{store_dir});
    } else {
        try stdout.print("initialized {s}\n", .{store_dir});
    }
}

fn cmdEmit(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var source: ?[]const u8 = null;
    var message: ?[]const u8 = null;
    var level: Level = .info;
    var data: ?[]const u8 = null;
    var quiet = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--level") or std.mem.eql(u8, arg, "-l")) {
            i += 1;
            if (i >= args.len) die("--level requires a value", .{});
            level = Level.fromString(args[i]);
            i += 1;
        } else if (std.mem.eql(u8, arg, "--data") or std.mem.eql(u8, arg, "-d")) {
            i += 1;
            if (i >= args.len) die("--data requires a value", .{});
            data = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            quiet = true;
            i += 1;
        } else if (arg.len > 0 and arg[0] != '-') {
            if (source == null) {
                source = arg;
            } else if (message == null) {
                message = arg;
            } else {
                die("unexpected argument: {s}", .{arg});
            }
            i += 1;
        } else {
            die("unknown flag: {s}\nusage: vent emit <source> <message> [--level info|warn|error|debug] [--data '{{...}}']", .{arg});
        }
    }

    if (source == null) die("source required\nusage: vent emit <source> <message> [--level info|warn|error|debug] [--data '{{...}}']", .{});
    if (message == null) die("message required\nusage: vent emit <source> <message> [--level info|warn|error|debug] [--data '{{...}}']", .{});

    const id = try store.emit(source.?, message.?, level, data);
    defer allocator.free(id);

    if (!quiet) {
        try stdout.print("{s}\n", .{id});
    }
}

fn cmdList(allocator: std.mem.Allocator, io: std.Io, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var source: ?[]const u8 = null;
    var level: ?Level = null;
    var since: ?[]const u8 = null;
    var limit: u32 = 100;
    var json = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--source") or std.mem.eql(u8, arg, "-s")) {
            i += 1;
            if (i >= args.len) die("--source requires a value", .{});
            source = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--level") or std.mem.eql(u8, arg, "-l")) {
            i += 1;
            if (i >= args.len) die("--level requires a value", .{});
            level = Level.fromString(args[i]);
            i += 1;
        } else if (std.mem.eql(u8, arg, "--since")) {
            i += 1;
            if (i >= args.len) die("--since requires a value", .{});
            since = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--limit") or std.mem.eql(u8, arg, "-n")) {
            i += 1;
            if (i >= args.len) die("--limit requires a value", .{});
            limit = std.fmt.parseInt(u32, args[i], 10) catch die("--limit must be a number", .{});
            i += 1;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    var since_ms: ?i64 = null;
    if (since) |s| {
        since_ms = parseDurationAgo(io, s);
    }

    var events = try store.list(.{
        .source = source,
        .level = level,
        .since_ms = since_ms,
        .limit = limit,
    });
    defer {
        for (events.items) |*e| e.deinit(allocator);
        events.deinit(allocator);
    }

    std.mem.reverse(Event, events.items);

    if (json) {
        try stdout.writeByte('[');
        var first = true;
        for (events.items) |event| {
            if (!first) try stdout.writeByte(',');
            first = false;
            try printEventJson(stdout, &event);
        }
        try stdout.writeAll("]\n");
    } else {
        for (events.items) |event| {
            try printEventHuman(stdout, &event);
        }
    }
}

fn cmdTail(allocator: std.mem.Allocator, io: std.Io, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var count: u32 = 20;
    var follow = false;
    var json = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--follow") or std.mem.eql(u8, arg, "-f")) {
            follow = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "-n")) {
            i += 1;
            if (i >= args.len) die("-n requires a value", .{});
            count = std.fmt.parseInt(u32, args[i], 10) catch die("-n must be a number", .{});
            i += 1;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    var events = try store.tail(count, null);
    defer {
        for (events.items) |*e| e.deinit(allocator);
        events.deinit(allocator);
    }

    for (events.items) |event| {
        if (json) {
            try printEventJson(stdout, &event);
            try stdout.writeByte('\n');
        } else {
            try printEventHuman(stdout, &event);
        }
    }

    if (!follow) return;

    var last_id: ?[]u8 = null;
    if (events.items.len > 0) {
        last_id = try allocator.dupe(u8, events.items[events.items.len - 1].id);
    }
    defer if (last_id) |lid| allocator.free(lid);

    while (true) {
        // Sleep 500ms between polls.
        const half_sec = std.Io.Duration.fromMilliseconds(500);
        io.sleep(half_sec, .awake) catch {};

        // Re-open the store so we see other writers' inserts.
        store.deinit();
        const store_dir = try allocator.dupe(u8, store.store_dir);
        defer allocator.free(store_dir);
        store.* = try Store.open(allocator, io, store_dir);

        var new_events = try store.tail(100, last_id);
        defer {
            for (new_events.items) |*e| e.deinit(allocator);
            new_events.deinit(allocator);
        }

        for (new_events.items) |event| {
            if (json) {
                try printEventJson(stdout, &event);
                try stdout.writeByte('\n');
            } else {
                try printEventHuman(stdout, &event);
            }

            if (last_id) |lid| allocator.free(lid);
            last_id = try allocator.dupe(u8, event.id);
        }
    }
}

fn cmdSearch(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var query: ?[]const u8 = null;
    var json = false;
    var limit: u32 = 100;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--limit") or std.mem.eql(u8, arg, "-n")) {
            i += 1;
            if (i >= args.len) die("--limit requires a value", .{});
            limit = std.fmt.parseInt(u32, args[i], 10) catch die("--limit must be a number", .{});
            i += 1;
        } else if (arg.len > 0 and arg[0] != '-') {
            query = arg;
            i += 1;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    if (query == null) die("query required", .{});

    var events = try store.search(query.?, limit);
    defer {
        for (events.items) |*e| e.deinit(allocator);
        events.deinit(allocator);
    }

    std.mem.reverse(Event, events.items);

    if (json) {
        try stdout.writeByte('[');
        var first = true;
        for (events.items) |event| {
            if (!first) try stdout.writeByte(',');
            first = false;
            try printEventJson(stdout, &event);
        }
        try stdout.writeAll("]\n");
    } else {
        for (events.items) |event| {
            try printEventHuman(stdout, &event);
        }
    }
}

fn cmdShow(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var id_input: ?[]const u8 = null;
    var json = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (arg.len > 0 and arg[0] != '-') {
            id_input = arg;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    if (id_input == null) die("event id required", .{});

    var event = try store.fetchEvent(id_input.?);
    defer event.deinit(allocator);

    if (json) {
        try printEventJson(stdout, &event);
        try stdout.writeByte('\n');
    } else {
        try stdout.print("ID: {s}\n", .{event.id});
        try stdout.print("Source: {s}\n", .{event.source});
        try stdout.print("Level: {s}\n", .{event.level.toString()});
        try stdout.print("Time: {d}\n", .{event.created_at});
        try stdout.print("Message: {s}\n", .{event.message});
        if (event.data) |d| {
            try stdout.print("Data: {s}\n", .{d});
        }
    }
}

fn printEventJson(stdout: *std.Io.Writer, event: *const Event) !void {
    try stdout.print("{{\"id\":\"{s}\",\"source\":", .{event.id});
    try writeJsonString(stdout, event.source);
    try stdout.writeAll(",\"message\":");
    try writeJsonString(stdout, event.message);
    try stdout.print(",\"level\":\"{s}\"", .{event.level.toString()});
    if (event.data) |d| {
        try stdout.writeAll(",\"data\":");
        try stdout.writeAll(d);
    }
    try stdout.print(",\"created_at\":{d}}}", .{event.created_at});
}

fn printEventHuman(stdout: *std.Io.Writer, event: *const Event) !void {
    const secs: u64 = @intCast(@divFloor(event.created_at, 1000));
    const time_of_day = secs % 86400;
    const hours = time_of_day / 3600;
    const minutes = (time_of_day % 3600) / 60;
    const seconds = time_of_day % 60;

    const level_str = switch (event.level) {
        .debug => "debug",
        .info => "info ",
        .warn => "warn ",
        .err => "error",
    };

    try stdout.print("{d:0>2}:{d:0>2}:{d:0>2} [{s}] {s}: {s}", .{
        hours,
        minutes,
        seconds,
        level_str,
        event.source,
        event.message,
    });

    if (event.data) |d| {
        try stdout.print(" {s}", .{d});
    }
    try stdout.writeByte('\n');
}

fn parseDurationAgo(io: std.Io, s: []const u8) ?i64 {
    const now_ms: i64 = std.Io.Clock.now(.real, io).toMilliseconds();

    if (s.len < 2) return null;

    const unit = s[s.len - 1];
    const num_str = s[0 .. s.len - 1];
    const num = std.fmt.parseInt(i64, num_str, 10) catch return null;

    const ms: i64 = switch (unit) {
        's' => num * 1000,
        'm' => num * 60 * 1000,
        'h' => num * 60 * 60 * 1000,
        'd' => num * 24 * 60 * 60 * 1000,
        else => return null,
    };

    return now_ms - ms;
}

fn discoverStore(allocator: std.mem.Allocator, io: std.Io, environ_map: *std.process.Environ.Map) ![]u8 {
    if (environ_map.get("VENT_STORE")) |env| {
        if (std.fs.path.isAbsolute(env)) {
            return try allocator.dupe(u8, env);
        }
        const cwd = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);
        return try std.fs.path.join(allocator, &.{ cwd, env });
    }

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    var current: []const u8 = cwd;
    while (true) {
        const candidate = try std.fs.path.join(allocator, &.{ current, ".vent" });
        if (dirExists(io, candidate)) return candidate;
        allocator.free(candidate);

        const parent = std.fs.path.dirname(current) orelse break;
        if (std.mem.eql(u8, parent, current)) break;
        current = parent;
    }

    return vent_mod.StoreError.StoreNotFound;
}

fn dirExists(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(2);
}

/// Stable exit codes. Scripts and downstream tools can match on these.
///   1   generic / uncategorized error
///   2   usage error (bad flags, missing args)
///   3   store not found / not initialized
///   4   event not found
///   5   ambiguous event id prefix
///   6   invalid --data JSON
///   7   record exceeds size limit
///   8   database busy / locked
fn dieOnError(err: anyerror) noreturn {
    switch (err) {
        vent_mod.StoreError.StoreNotFound => exitWith(3, "No .vent store found. Run 'vent init' first."),
        vent_mod.StoreError.EventNotFound => exitWith(4, "Event not found."),
        vent_mod.StoreError.EventIdAmbiguous => exitWith(5, "Ambiguous ID. Use more characters."),
        vent_mod.StoreError.InvalidDataJson => exitWith(6, "--data is not valid JSON."),
        vent_mod.StoreError.RecordTooLarge => exitWith(7, "Record exceeds the maximum atomic-append size."),
        vent_mod.StoreError.DatabaseBusy,
        vent_mod.sqlite.Error.SqliteBusy,
        => exitWith(8, "Database is busy. Try again."),
        else => {
            std.debug.print("error: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        },
    }
}

fn exitWith(code: u8, msg: []const u8) noreturn {
    std.debug.print("{s}\n", .{msg});
    std.process.exit(code);
}

fn printUsage() void {
    std.debug.print(
        \\vent - event stream for orchestration
        \\
        \\Usage: vent <command> [args] [--json]
        \\
        \\Commands:
        \\  init                        Create .vent store
        \\  emit <source> <message> [--level info|warn|error|debug] [--data '{{...}}']
        \\                              Emit an event
        \\  list [--source s] [--level l] [--since 5m] [--limit n]
        \\                              List events
        \\  tail [-n 20] [--follow]     Show recent events (optionally follow)
        \\  search <query>              Full-text search
        \\  show <id>                   Show event details
        \\
        \\Options:
        \\  --json      Output JSON
        \\  --quiet/-q  Output ID only (for emit)
        \\
        \\Duration format: 5s, 5m, 1h, 1d
        \\
        \\Store discovery: VENT_STORE env > walk up for .vent
        \\
    , .{});
}
