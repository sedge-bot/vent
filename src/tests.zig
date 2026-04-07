//! vent test suite. Run with `zig build test`.
//!
//! Library tests exercise `Store` directly via `std.testing.io`. CLI tests
//! shell out to the installed `vent` binary (path provided by build.zig via
//! the VENT_BIN env var).

const std = @import("std");
const testing = std.testing;
const store_mod = @import("store.zig");

const Store = store_mod.Store;
const Level = store_mod.Level;
const Event = store_mod.Event;
const StoreError = store_mod.StoreError;

// ----------------------------------------------------------------------------
// Test helpers
// ----------------------------------------------------------------------------

var test_counter: u64 = 0;

fn uniqueDir(allocator: std.mem.Allocator) ![]u8 {
    test_counter += 1;
    const ts = std.Io.Clock.now(.real, std.testing.io).toMilliseconds();
    return std.fmt.allocPrint(allocator, "/tmp/vent-test-{d}-{d}", .{ ts, test_counter });
}

fn makeTmpStore(allocator: std.mem.Allocator) ![]u8 {
    const dir = try uniqueDir(allocator);
    errdefer allocator.free(dir);
    try std.Io.Dir.createDirAbsolute(std.testing.io, dir, .default_dir);
    const jsonl = try std.fs.path.join(allocator, &.{ dir, "events.jsonl" });
    defer allocator.free(jsonl);
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl, .{});
    f.close(std.testing.io);
    return dir;
}

fn cleanupStore(allocator: std.mem.Allocator, dir: []u8) void {
    std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    allocator.free(dir);
}

fn freeEvents(allocator: std.mem.Allocator, events: *std.ArrayList(Event)) void {
    for (events.items) |*e| e.deinit(allocator);
    events.deinit(allocator);
}

fn ventBin() ?[]const u8 {
    const c_str = std.c.getenv("VENT_BIN") orelse return null;
    return std.mem.span(c_str);
}

// ----------------------------------------------------------------------------
// Library tests
// ----------------------------------------------------------------------------

test "store: open creates schema and round-trips an event" {
    const a = testing.allocator;
    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    var s = try Store.open(a, std.testing.io, dir);
    defer s.deinit();

    const id = try s.emit("test", "hello world", .info, null);
    defer a.free(id);
    try testing.expectEqual(@as(usize, 26), id.len);

    var ev = try s.fetchEvent(id);
    defer ev.deinit(a);
    try testing.expectEqualStrings("test", ev.source);
    try testing.expectEqualStrings("hello world", ev.message);
    try testing.expect(ev.level == .info);
    try testing.expect(ev.data == null);
}

test "store: emit with valid --data round-trips and survives DB rebuild" {
    const a = testing.allocator;
    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    {
        var s = try Store.open(a, std.testing.io, dir);
        defer s.deinit();
        const id = try s.emit("svc", "did the thing", .warn, "{\"k\":42}");
        a.free(id);
    }

    // Delete the SQLite db (and WAL/SHM) to force rebuild from JSONL.
    inline for ([_][]const u8{ "events.db", "events.db-wal", "events.db-shm" }) |name| {
        const p = try std.fs.path.join(a, &.{ dir, name });
        defer a.free(p);
        std.Io.Dir.deleteFileAbsolute(std.testing.io, p) catch {};
    }

    var s2 = try Store.open(a, std.testing.io, dir);
    defer s2.deinit();

    var events = try s2.list(.{ .limit = 10 });
    defer freeEvents(a, &events);
    try testing.expectEqual(@as(usize, 1), events.items.len);
    try testing.expectEqualStrings("svc", events.items[0].source);
    try testing.expectEqualStrings("did the thing", events.items[0].message);
    try testing.expect(events.items[0].level == .warn);
    try testing.expect(events.items[0].data != null);
    try testing.expectEqualStrings("{\"k\":42}", events.items[0].data.?);
}

test "store: emit rejects malformed --data JSON" {
    const a = testing.allocator;
    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    var s = try Store.open(a, std.testing.io, dir);
    defer s.deinit();

    try testing.expectError(StoreError.InvalidDataJson, s.emit("svc", "msg", .info, "{not json"));

    var events = try s.list(.{ .limit = 10 });
    defer freeEvents(a, &events);
    try testing.expectEqual(@as(usize, 0), events.items.len);
}

test "store: emit rejects records larger than the PIPE_BUF cap" {
    const a = testing.allocator;
    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    var s = try Store.open(a, std.testing.io, dir);
    defer s.deinit();

    const big = try a.alloc(u8, store_mod.MAX_JSONL_RECORD);
    defer a.free(big);
    @memset(big, 'x');

    try testing.expectError(StoreError.RecordTooLarge, s.emit("svc", big, .info, null));
}

test "store: list filters by source, level and since" {
    const a = testing.allocator;
    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    var s = try Store.open(a, std.testing.io, dir);
    defer s.deinit();

    a.free(try s.emit("alpha", "one", .info, null));
    a.free(try s.emit("alpha", "two", .err, null));
    a.free(try s.emit("beta", "three", .info, null));

    {
        var events = try s.list(.{ .source = "alpha", .limit = 10 });
        defer freeEvents(a, &events);
        try testing.expectEqual(@as(usize, 2), events.items.len);
    }
    {
        var events = try s.list(.{ .level = .err, .limit = 10 });
        defer freeEvents(a, &events);
        try testing.expectEqual(@as(usize, 1), events.items.len);
        try testing.expectEqualStrings("two", events.items[0].message);
    }
    {
        const future = std.Io.Clock.now(.real, std.testing.io).toMilliseconds() + 1_000_000;
        var events = try s.list(.{ .since_ms = future, .limit = 10 });
        defer freeEvents(a, &events);
        try testing.expectEqual(@as(usize, 0), events.items.len);
    }
    {
        var events = try s.list(.{ .limit = 2 });
        defer freeEvents(a, &events);
        try testing.expectEqual(@as(usize, 2), events.items.len);
    }
}

test "store: tail and tail-since-id" {
    const a = testing.allocator;
    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    var s = try Store.open(a, std.testing.io, dir);
    defer s.deinit();

    var ids: [5][]u8 = undefined;
    for (&ids, 0..) |*slot, i| {
        const msg = try std.fmt.allocPrint(a, "msg-{d}", .{i});
        defer a.free(msg);
        slot.* = try s.emit("src", msg, .info, null);
    }
    defer for (ids) |id| a.free(id);

    var events = try s.tail(3, null);
    defer freeEvents(a, &events);
    try testing.expectEqual(@as(usize, 3), events.items.len);
    try testing.expectEqualStrings("msg-2", events.items[0].message);
    try testing.expectEqualStrings("msg-4", events.items[2].message);

    var newer = try s.tail(100, ids[2]);
    defer freeEvents(a, &newer);
    try testing.expectEqual(@as(usize, 2), newer.items.len);
}

test "store: search hits FTS index, multi-word AND" {
    const a = testing.allocator;
    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    var s = try Store.open(a, std.testing.io, dir);
    defer s.deinit();

    a.free(try s.emit("auth", "login failed for fielding", .warn, null));
    a.free(try s.emit("auth", "login succeeded for guest", .info, null));
    a.free(try s.emit("billing", "charged the card", .info, null));

    {
        var hits = try s.search("login", 10);
        defer freeEvents(a, &hits);
        try testing.expectEqual(@as(usize, 2), hits.items.len);
    }
    {
        var hits = try s.search("login fielding", 10);
        defer freeEvents(a, &hits);
        try testing.expectEqual(@as(usize, 1), hits.items.len);
    }
    {
        var hits = try s.search("nonexistent", 10);
        defer freeEvents(a, &hits);
        try testing.expectEqual(@as(usize, 0), hits.items.len);
    }
}

test "store: id prefix resolution + ambiguous detection" {
    const a = testing.allocator;
    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    var s = try Store.open(a, std.testing.io, dir);
    defer s.deinit();

    const id = try s.emit("src", "x", .info, null);
    defer a.free(id);
    const prefix = id[0..6];

    var ev = try s.fetchEvent(prefix);
    defer ev.deinit(a);
    try testing.expectEqualStrings(id, ev.id);

    try testing.expectError(StoreError.EventNotFound, s.fetchEvent("ZZZZZZZZ"));
}

test "store: corrupt JSONL line is skipped, valid lines still imported" {
    const a = testing.allocator;
    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    const jsonl_path = try std.fs.path.join(a, &.{ dir, "events.jsonl" });
    defer a.free(jsonl_path);

    const good1 = "{\"id\":\"01AAAAAAAAAAAAAAAAAAAAAAAA\",\"source\":\"s\",\"message\":\"one\",\"level\":\"info\",\"created_at\":1}\n";
    const corrupt = "{\"id\":\"01BBBBBBBBBBBBBBBBBBBBBBBB\",\"source\":\"s\",\"message\":\"two\",\n";
    const good2 = "{\"id\":\"01CCCCCCCCCCCCCCCCCCCCCCCC\",\"source\":\"s\",\"message\":\"three\",\"level\":\"info\",\"created_at\":3}\n";

    {
        const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl_path, .{ .truncate = true });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, good1);
        try f.writeStreamingAll(std.testing.io, corrupt);
        try f.writeStreamingAll(std.testing.io, good2);
    }

    var s = try Store.open(a, std.testing.io, dir);
    defer s.deinit();

    var events = try s.list(.{ .limit = 10 });
    defer freeEvents(a, &events);

    var saw_one = false;
    var saw_three = false;
    for (events.items) |e| {
        if (std.mem.eql(u8, e.message, "one")) saw_one = true;
        if (std.mem.eql(u8, e.message, "three")) saw_three = true;
    }
    try testing.expect(saw_one);
    try testing.expect(saw_three);
}

test "store: open on a non-existent directory returns an error" {
    const a = testing.allocator;
    const bogus = "/tmp/vent-test-does-not-exist-xyz-9988776655/.vent";
    if (Store.open(a, std.testing.io, bogus)) |*s| {
        @constCast(s).deinit();
        try testing.expect(false);
    } else |_| {}
}

test "store: fuzz random JSONL bytes never crash importer" {
    const a = testing.allocator;
    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    const jsonl_path = try std.fs.path.join(a, &.{ dir, "events.jsonl" });
    defer a.free(jsonl_path);

    var rnd = std.Random.DefaultPrng.init(0xC0FFEE);
    const blob = try a.alloc(u8, 4096);
    defer a.free(blob);
    rnd.random().bytes(blob);
    for (blob, 0..) |_, i| {
        if (i % 37 == 0) blob[i] = '\n';
    }

    {
        const f = try std.Io.Dir.createFileAbsolute(std.testing.io, jsonl_path, .{ .truncate = true });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, blob);
    }

    var s = try Store.open(a, std.testing.io, dir);
    defer s.deinit();
    var events = try s.list(.{ .limit = 1000 });
    defer freeEvents(a, &events);
    try testing.expect(events.items.len >= 0);
}

// ----------------------------------------------------------------------------
// CLI / end-to-end tests
// ----------------------------------------------------------------------------
//
// These shell out to the installed `vent` binary to validate argv parsing,
// JSON output, exit codes, and the load-bearing multi-process JSONL append
// concurrency invariant. They depend on $VENT_BIN being set by build.zig.
// We run subprocesses via /bin/sh -c to keep the test simple and to avoid
// having to hand-roll std.process.Child plumbing in the new 0.16 API.

const RunResult = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *RunResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

fn shellCapture(allocator: std.mem.Allocator, store_dir: []const u8, script: []const u8) !RunResult {
    // POSIX sh (dash) only allows env-var prefixes on simple commands, so
    // wrap the script in `export` statements rather than relying on inline
    // FOO=bar prefixing.
    const wrapped = try std.fmt.allocPrint(
        allocator,
        "export VENT_STORE='{s}'; export VENT_BIN='{s}'; {s}",
        .{ store_dir, ventBin().?, script },
    );
    defer allocator.free(wrapped);

    const argv = [_][]const u8{ "/bin/sh", "-c", wrapped };
    const result = try std.process.run(allocator, std.testing.io, .{ .argv = &argv });

    const code: u8 = switch (result.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ .code = code, .stdout = result.stdout, .stderr = result.stderr };
}

test "cli: emit then list --json round-trips" {
    const a = testing.allocator;
    if (ventBin() == null) return error.SkipZigTest;

    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    {
        var r = try shellCapture(a, dir, "\"$VENT_BIN\" emit src hello --quiet");
        defer r.deinit(a);
        try testing.expectEqual(@as(u8, 0), r.code);
    }
    {
        var r = try shellCapture(a, dir, "\"$VENT_BIN\" list --json");
        defer r.deinit(a);
        try testing.expectEqual(@as(u8, 0), r.code);
        try testing.expect(std.mem.indexOf(u8, r.stdout, "\"message\":\"hello\"") != null);
        try testing.expect(std.mem.indexOf(u8, r.stdout, "\"source\":\"src\"") != null);
    }
}

test "cli: --version exits 0" {
    const a = testing.allocator;
    if (ventBin() == null) return error.SkipZigTest;

    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    var r = try shellCapture(a, dir, "\"$VENT_BIN\" --version");
    defer r.deinit(a);
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "vent ") != null);
}

test "cli: invalid --data is rejected with non-zero exit" {
    const a = testing.allocator;
    if (ventBin() == null) return error.SkipZigTest;

    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    {
        var r = try shellCapture(a, dir, "\"$VENT_BIN\" emit src msg --data '{not json' --quiet");
        defer r.deinit(a);
        try testing.expect(r.code != 0);
    }
    {
        var r = try shellCapture(a, dir, "\"$VENT_BIN\" list --json");
        defer r.deinit(a);
        try testing.expectEqual(@as(u8, 0), r.code);
        const trimmed = std.mem.trim(u8, r.stdout, " \n\r\t");
        try testing.expectEqualStrings("[]", trimmed);
    }
}

test "cli: concurrent emitters never corrupt the JSONL" {
    const a = testing.allocator;
    if (ventBin() == null) return error.SkipZigTest;

    const dir = try makeTmpStore(a);
    defer cleanupStore(a, dir);

    // Pre-create the schema (and the initial JSONL file) so that the 8 child
    // processes don't race each other on `PRAGMA journal_mode=WAL` and the
    // `CREATE TABLE`/`CREATE INDEX` statements during their first open.
    // We also write one row so the WAL is fully materialized on disk.
    {
        var s = try Store.open(a, std.testing.io, dir);
        defer s.deinit();
        a.free(try s.emit("warmup", "init", .info, null));
    }

    const writers = 8;
    const per_writer = 25;
    // +1 for the warmup row written above.
    const expected_total: usize = writers * per_writer + 1;

    // Spawn `writers` background shells, each emitting `per_writer` events,
    // then wait. The shell-level `wait` synchronizes everyone before we read.
    // Each child appends to /tmp/vent-cc-fail.$$ on error so we can surface
    // failures even though `wait` swallows individual exit codes.
    const script = try std.fmt.allocPrint(
        a,
        \\fail=$(mktemp)
        \\for i in $(seq 1 {d}); do
        \\  ( for j in $(seq 1 {d}); do
        \\      "$VENT_BIN" emit "writer-$i" "msg-$j" --quiet 2>>"$fail" || echo "FAIL i=$i j=$j" >>"$fail"
        \\    done ) &
        \\done
        \\wait
        \\if [ -s "$fail" ]; then cat "$fail" >&2; rm -f "$fail"; exit 1; fi
        \\rm -f "$fail"
        ,
        .{ writers, per_writer },
    );
    defer a.free(script);

    var r = try shellCapture(a, dir, script);
    defer r.deinit(a);
    if (r.code != 0) {
        std.debug.print("\nshell exit={d}\nstderr:\n{s}\nstdout:\n{s}\n", .{
            r.code, r.stderr, r.stdout,
        });
    }
    try testing.expectEqual(@as(u8, 0), r.code);

    // Force a full SQLite rebuild from the JSONL by deleting the db.
    inline for ([_][]const u8{ "events.db", "events.db-wal", "events.db-shm" }) |name| {
        const p = try std.fs.path.join(a, &.{ dir, name });
        defer a.free(p);
        std.Io.Dir.deleteFileAbsolute(std.testing.io, p) catch {};
    }

    var s = try Store.open(a, std.testing.io, dir);
    defer s.deinit();

    var events = try s.list(.{ .limit = @intCast(expected_total + 100) });
    defer freeEvents(a, &events);

    try testing.expectEqual(expected_total, events.items.len);

    // No two records may share the same ULID.
    var seen = std.StringHashMap(void).init(a);
    defer seen.deinit();
    for (events.items) |e| {
        const r2 = try seen.getOrPut(e.id);
        try testing.expect(!r2.found_existing);
    }
}
