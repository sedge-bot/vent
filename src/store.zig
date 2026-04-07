const std = @import("std");
const sqlite = @import("sqlite.zig");
const ids = @import("ids.zig");

fn writeJsonStringList(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => {
                if (c < 0x20) {
                    try buf.print(allocator, "\\u{x:0>4}", .{c});
                } else {
                    try buf.append(allocator, c);
                }
            },
        }
    }
    try buf.append(allocator, '"');
}

pub const StoreError = error{
    StoreNotFound,
    EventNotFound,
    EventIdAmbiguous,
    DatabaseBusy,
    InvalidDataJson,
    RecordTooLarge,
} || sqlite.Error;

/// Maximum size of a single JSONL record. POSIX guarantees that `write()`s up
/// to PIPE_BUF bytes are atomic on regular files when O_APPEND is set. PIPE_BUF
/// is 512 by POSIX minimum but 4096 on Linux and macOS. We pick 4096 as a
/// conservative cap so concurrent appenders never interleave a record.
pub const MAX_JSONL_RECORD: usize = 4096;

pub const Level = enum {
    debug,
    info,
    warn,
    err,

    pub fn fromString(s: []const u8) Level {
        if (std.mem.eql(u8, s, "debug")) return .debug;
        if (std.mem.eql(u8, s, "warn")) return .warn;
        if (std.mem.eql(u8, s, "error")) return .err;
        return .info;
    }

    pub fn toString(self: Level) []const u8 {
        return switch (self) {
            .debug => "debug",
            .info => "info",
            .warn => "warn",
            .err => "error",
        };
    }
};

pub const Event = struct {
    id: []const u8,
    source: []const u8,
    message: []const u8,
    level: Level,
    data: ?[]const u8,
    created_at: i64,

    pub fn deinit(self: *Event, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.source);
        allocator.free(self.message);
        if (self.data) |d| allocator.free(d);
    }
};

pub const ListOptions = struct {
    source: ?[]const u8 = null,
    level: ?Level = null,
    since_ms: ?i64 = null,
    limit: u32 = 100,
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.c.sqlite3,
    store_dir: []const u8,
    jsonl_path: []const u8,
    ulid: ids.Generator,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, store_dir: []const u8) !Store {
        const db_path = try std.fs.path.join(allocator, &.{ store_dir, "events.db" });
        defer allocator.free(db_path);
        const jsonl_path = try std.fs.path.join(allocator, &.{ store_dir, "events.jsonl" });
        errdefer allocator.free(jsonl_path);

        const db_path_z = try allocator.dupeZ(u8, db_path);
        defer allocator.free(db_path_z);

        const db = try sqlite.open(db_path_z);
        errdefer sqlite.close(db);

        var store = Store{
            .allocator = allocator,
            .io = io,
            .db = db,
            .store_dir = try allocator.dupe(u8, store_dir),
            .jsonl_path = jsonl_path,
            .ulid = ids.Generator.init(ids.seedFromTime(io)),
        };
        errdefer allocator.free(store.store_dir);

        try store.setPragmas();
        try store.ensureSchema();
        try store.importIfNeeded();
        return store;
    }

    pub fn deinit(self: *Store) void {
        sqlite.close(self.db);
        self.allocator.free(self.store_dir);
        self.allocator.free(self.jsonl_path);
    }

    fn setPragmas(self: *Store) !void {
        // Set busy_timeout first so every subsequent statement — including
        // PRAGMA journal_mode=WAL, which can contend with concurrent writers
        // when many processes race to open a fresh store — inherits the wait.
        try sqlite.exec(self.db, "PRAGMA busy_timeout=30000;");
        try sqlite.exec(self.db, "PRAGMA journal_mode=WAL;");
        try sqlite.exec(self.db, "PRAGMA synchronous=NORMAL;");
        try sqlite.exec(self.db, "PRAGMA foreign_keys=ON;");
    }

    fn ensureSchema(self: *Store) !void {
        try sqlite.exec(self.db,
            \\CREATE TABLE IF NOT EXISTS events (
            \\  id TEXT PRIMARY KEY,
            \\  source TEXT NOT NULL,
            \\  message TEXT NOT NULL,
            \\  level TEXT NOT NULL DEFAULT 'info',
            \\  data TEXT,
            \\  created_at INTEGER NOT NULL
            \\);
        );

        sqlite.exec(self.db, "CREATE VIRTUAL TABLE IF NOT EXISTS events_fts USING fts5(source, message);") catch {};

        try sqlite.exec(self.db, "CREATE INDEX IF NOT EXISTS idx_events_source ON events(source);");
        try sqlite.exec(self.db, "CREATE INDEX IF NOT EXISTS idx_events_level ON events(level);");
        try sqlite.exec(self.db, "CREATE INDEX IF NOT EXISTS idx_events_created ON events(created_at);");

        try sqlite.exec(self.db, "CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);");
    }

    fn setMeta(self: *Store, key: []const u8, value: []const u8) !void {
        const stmt = try sqlite.prepare(self.db, "INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?);");
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, key);
        try sqlite.bindText(stmt, 2, value);
        _ = try sqlite.step(stmt);
    }

    fn getMeta(self: *Store, key: []const u8) !?[]const u8 {
        const stmt = try sqlite.prepare(self.db, "SELECT value FROM meta WHERE key = ?;");
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, key);
        if (try sqlite.step(stmt)) {
            return try self.allocator.dupe(u8, sqlite.columnText(stmt, 0));
        }
        return null;
    }

    fn getMetaInt(self: *Store, key: []const u8) !?i64 {
        if (try self.getMeta(key)) |val| {
            defer self.allocator.free(val);
            return std.fmt.parseInt(i64, val, 10) catch null;
        }
        return null;
    }

    fn setMetaInt(self: *Store, key: []const u8, value: i64) !void {
        var buf: [32]u8 = undefined;
        const str = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
        try self.setMeta(key, str);
    }

    fn importIfNeeded(self: *Store) !void {
        const file = std.Io.Dir.openFileAbsolute(self.io, self.jsonl_path, .{}) catch return;
        defer file.close(self.io);
        const len = try file.length(self.io);
        const size: i64 = @intCast(len);

        const stored_offset = (try self.getMetaInt("jsonl_offset")) orelse 0;
        if (size == stored_offset) return;
        if (size < stored_offset) {
            try self.fullReimport();
            return;
        }
        try self.importFromOffset(stored_offset);
    }

    fn fullReimport(self: *Store) !void {
        try sqlite.exec(self.db, "DELETE FROM events;");
        try sqlite.exec(self.db, "DELETE FROM events_fts;");
        try self.importFromOffset(0);
    }

    fn importFromOffset(self: *Store, offset: i64) !void {
        const file = std.Io.Dir.openFileAbsolute(self.io, self.jsonl_path, .{}) catch return;
        defer file.close(self.io);

        const size = try file.length(self.io);
        if (size <= @as(u64, @intCast(offset))) return;

        const read_size = size - @as(u64, @intCast(offset));
        const content = try self.allocator.alloc(u8, read_size);
        defer self.allocator.free(content);

        const bytes_read = try file.readPositionalAll(self.io, content, @intCast(offset));
        const actual_content = content[0..bytes_read];

        var lines = std.mem.splitScalar(u8, actual_content, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            self.importLine(line) catch continue;
        }

        try self.setMetaInt("jsonl_offset", @intCast(size));
    }

    fn importLine(self: *Store, line: []const u8) !void {
        // Trim trailing CR for tolerance.
        var trimmed = line;
        if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '\r') trimmed = trimmed[0 .. trimmed.len - 1];
        if (trimmed.len == 0) return;

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{}) catch return;
        defer parsed.deinit();

        if (parsed.value != .object) return;
        const obj = parsed.value.object;

        const id_v = obj.get("id") orelse return;
        const src_v = obj.get("source") orelse return;
        const msg_v = obj.get("message") orelse return;
        if (id_v != .string or src_v != .string or msg_v != .string) return;
        const id = id_v.string;
        const source = src_v.string;
        const message = msg_v.string;
        const level_str = if (obj.get("level")) |v| (if (v == .string) v.string else "info") else "info";

        // Re-serialize the data field if present so we preserve it across rebuild.
        var data_owned: ?[]u8 = null;
        defer if (data_owned) |d| self.allocator.free(d);
        if (obj.get("data")) |dv| {
            data_owned = std.json.Stringify.valueAlloc(self.allocator, dv, .{}) catch return;
        }
        const data: ?[]const u8 = if (data_owned) |d| d else null;

        const created_val = obj.get("created_at") orelse return;
        const created: i64 = if (created_val == .integer) created_val.integer else 0;

        const stmt = try sqlite.prepare(self.db,
            \\INSERT OR REPLACE INTO events(id, source, message, level, data, created_at)
            \\VALUES (?, ?, ?, ?, ?, ?);
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);
        try sqlite.bindText(stmt, 2, source);
        try sqlite.bindText(stmt, 3, message);
        try sqlite.bindText(stmt, 4, level_str);
        if (data) |d| {
            try sqlite.bindText(stmt, 5, d);
        } else {
            try sqlite.bindNull(stmt, 5);
        }
        try sqlite.bindInt64(stmt, 6, created);
        _ = try sqlite.step(stmt);

        const rowid = sqlite.lastInsertRowId(self.db);
        try self.updateFts(rowid, source, message);
    }

    fn updateFts(self: *Store, rowid: i64, source: []const u8, message: []const u8) !void {
        const del = try sqlite.prepare(self.db, "DELETE FROM events_fts WHERE rowid = ?;");
        defer sqlite.finalize(del);
        try sqlite.bindInt64(del, 1, rowid);
        _ = try sqlite.step(del);

        const ins = try sqlite.prepare(self.db, "INSERT INTO events_fts(rowid, source, message) VALUES (?, ?, ?);");
        defer sqlite.finalize(ins);
        try sqlite.bindInt64(ins, 1, rowid);
        try sqlite.bindText(ins, 2, source);
        try sqlite.bindText(ins, 3, message);
        _ = try sqlite.step(ins);
    }

    pub fn emit(self: *Store, source: []const u8, message: []const u8, level: Level, data: ?[]const u8) ![]u8 {
        // Reject malformed JSON in --data up front so the JSONL on disk is
        // always parseable. We validate by attempting a parse and discarding.
        if (data) |d| {
            const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, d, .{}) catch {
                return StoreError.InvalidDataJson;
            };
            parsed.deinit();
        }

        // Under heavy multi-writer contention a few ms of SQLITE_BUSY can slip
        // past PRAGMA busy_timeout (e.g. WAL checkpoint races on fresh stores).
        // A tiny retry loop turns that into a stutter instead of a failure.
        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            return self.emitOnce(source, message, level, data) catch |err| switch (err) {
                sqlite.Error.SqliteBusy => {
                    if (attempt >= 10) return err;
                    // 1ms, 2ms, 4ms, 8ms ... capped.
                    const ms: u64 = @as(u64, 1) << @intCast(@min(attempt, 6));
                    self.io.sleep(std.Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
                    continue;
                },
                else => return err,
            };
        }
    }

    fn emitOnce(self: *Store, source: []const u8, message: []const u8, level: Level, data: ?[]const u8) ![]u8 {
        const now_ms: i64 = std.Io.Clock.now(.real, self.io).toMilliseconds();
        const id = try self.ulid.nextNow(self.io, self.allocator);
        errdefer self.allocator.free(id);

        const stmt = try sqlite.prepare(self.db,
            \\INSERT INTO events(id, source, message, level, data, created_at)
            \\VALUES (?, ?, ?, ?, ?, ?);
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);
        try sqlite.bindText(stmt, 2, source);
        try sqlite.bindText(stmt, 3, message);
        try sqlite.bindText(stmt, 4, level.toString());
        if (data) |d| {
            try sqlite.bindText(stmt, 5, d);
        } else {
            try sqlite.bindNull(stmt, 5);
        }
        try sqlite.bindInt64(stmt, 6, now_ms);
        _ = try sqlite.step(stmt);

        const rowid = sqlite.lastInsertRowId(self.db);
        try self.updateFts(rowid, source, message);

        try self.appendJsonl(id, source, message, level, data, now_ms);

        return id;
    }

    /// Atomically append one record to the JSONL file. We deliberately bypass
    /// `std.Io.Dir`/`writePositionalAll` here because that path is a
    /// length-then-write race that interleaves under concurrent writers.
    /// Instead we open with `O_APPEND`, which makes each `write()` atomically
    /// seek-to-end and write — provided the payload is <= PIPE_BUF.
    fn appendJsonl(self: *Store, id: []const u8, source: []const u8, message: []const u8, level: Level, data: ?[]const u8, created: i64) !void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);

        try buf.appendSlice(self.allocator, "{\"id\":\"");
        try buf.appendSlice(self.allocator, id);
        try buf.appendSlice(self.allocator, "\",\"source\":");
        try writeJsonStringList(&buf, self.allocator, source);
        try buf.appendSlice(self.allocator, ",\"message\":");
        try writeJsonStringList(&buf, self.allocator, message);
        try buf.print(self.allocator, ",\"level\":\"{s}\"", .{level.toString()});
        if (data) |d| {
            try buf.appendSlice(self.allocator, ",\"data\":");
            try buf.appendSlice(self.allocator, d);
        }
        try buf.print(self.allocator, ",\"created_at\":{d}}}\n", .{created});

        if (buf.items.len > MAX_JSONL_RECORD) return StoreError.RecordTooLarge;

        // Open the JSONL with O_APPEND so write() is atomic to end-of-file.
        // The path needs to be sentinel-terminated for the C ABI; openat
        // expects a slice but the underlying call duplicates internally.
        const fd = try std.posix.openat(
            std.posix.AT.FDCWD,
            self.jsonl_path,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true },
            0o644,
        );
        defer _ = std.c.close(fd);

        const n = std.c.write(fd, buf.items.ptr, buf.items.len);
        if (n < 0) return error.WriteFailed;
        if (@as(usize, @intCast(n)) != buf.items.len) return error.ShortWrite;

        // Best-effort offset tracking; safe to skip on failure since
        // importIfNeeded re-INSERT-OR-REPLACEs duplicates on next open.
    }

    pub fn fetchEvent(self: *Store, id_input: []const u8) !Event {
        const id = try self.resolveId(id_input);
        defer self.allocator.free(id);

        const stmt = try sqlite.prepare(self.db,
            \\SELECT id, source, message, level, data, created_at
            \\FROM events WHERE id = ?;
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);

        if (!try sqlite.step(stmt)) return StoreError.EventNotFound;

        const data_text = sqlite.columnText(stmt, 4);
        return Event{
            .id = try self.allocator.dupe(u8, sqlite.columnText(stmt, 0)),
            .source = try self.allocator.dupe(u8, sqlite.columnText(stmt, 1)),
            .message = try self.allocator.dupe(u8, sqlite.columnText(stmt, 2)),
            .level = Level.fromString(sqlite.columnText(stmt, 3)),
            .data = if (data_text.len > 0) try self.allocator.dupe(u8, data_text) else null,
            .created_at = sqlite.columnInt64(stmt, 5),
        };
    }

    pub fn resolveId(self: *Store, input: []const u8) ![]u8 {
        const exact = try sqlite.prepare(self.db, "SELECT id FROM events WHERE id = ?;");
        defer sqlite.finalize(exact);
        try sqlite.bindText(exact, 1, input);
        if (try sqlite.step(exact)) {
            return try self.allocator.dupe(u8, sqlite.columnText(exact, 0));
        }

        const prefix_pattern = try std.fmt.allocPrint(self.allocator, "{s}%", .{input});
        defer self.allocator.free(prefix_pattern);

        const prefix_stmt = try sqlite.prepare(self.db, "SELECT id FROM events WHERE id LIKE ? LIMIT 2;");
        defer sqlite.finalize(prefix_stmt);
        try sqlite.bindText(prefix_stmt, 1, prefix_pattern);

        var matches: std.ArrayList([]u8) = .empty;
        defer {
            for (matches.items) |m| self.allocator.free(m);
            matches.deinit(self.allocator);
        }

        while (try sqlite.step(prefix_stmt)) {
            try matches.append(self.allocator, try self.allocator.dupe(u8, sqlite.columnText(prefix_stmt, 0)));
        }

        if (matches.items.len == 0) return StoreError.EventNotFound;
        if (matches.items.len > 1) return StoreError.EventIdAmbiguous;

        const result = matches.items[0];
        matches.items.len = 0;
        return result;
    }

    pub fn list(self: *Store, opts: ListOptions) !std.ArrayList(Event) {
        var events: std.ArrayList(Event) = .empty;
        errdefer {
            for (events.items) |*e| e.deinit(self.allocator);
            events.deinit(self.allocator);
        }

        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(self.allocator);

        try sql.appendSlice(self.allocator, "SELECT id, source, message, level, data, created_at FROM events WHERE 1=1 ");

        if (opts.source != null) {
            try sql.appendSlice(self.allocator, "AND source = ? ");
        }
        if (opts.level != null) {
            try sql.appendSlice(self.allocator, "AND level = ? ");
        }
        if (opts.since_ms != null) {
            try sql.appendSlice(self.allocator, "AND created_at >= ? ");
        }

        try sql.appendSlice(self.allocator, "ORDER BY created_at DESC ");

        var limit_buf: [32]u8 = undefined;
        const limit_str = std.fmt.bufPrint(&limit_buf, "LIMIT {d};", .{opts.limit}) catch unreachable;
        try sql.appendSlice(self.allocator, limit_str);

        const stmt = try sqlite.prepare(self.db, sql.items);
        defer sqlite.finalize(stmt);

        var bind_idx: c_int = 1;
        if (opts.source) |s| {
            try sqlite.bindText(stmt, bind_idx, s);
            bind_idx += 1;
        }
        if (opts.level) |l| {
            try sqlite.bindText(stmt, bind_idx, l.toString());
            bind_idx += 1;
        }
        if (opts.since_ms) |since| {
            try sqlite.bindInt64(stmt, bind_idx, since);
            bind_idx += 1;
        }

        while (try sqlite.step(stmt)) {
            const data_text = sqlite.columnText(stmt, 4);
            try events.append(self.allocator, Event{
                .id = try self.allocator.dupe(u8, sqlite.columnText(stmt, 0)),
                .source = try self.allocator.dupe(u8, sqlite.columnText(stmt, 1)),
                .message = try self.allocator.dupe(u8, sqlite.columnText(stmt, 2)),
                .level = Level.fromString(sqlite.columnText(stmt, 3)),
                .data = if (data_text.len > 0) try self.allocator.dupe(u8, data_text) else null,
                .created_at = sqlite.columnInt64(stmt, 5),
            });
        }

        return events;
    }

    pub fn search(self: *Store, query: []const u8, limit: u32) !std.ArrayList(Event) {
        var events: std.ArrayList(Event) = .empty;
        errdefer {
            for (events.items) |*e| e.deinit(self.allocator);
            events.deinit(self.allocator);
        }

        const sql =
            \\SELECT e.id, e.source, e.message, e.level, e.data, e.created_at
            \\FROM events e
            \\JOIN events_fts f ON e.rowid = f.rowid
            \\WHERE events_fts MATCH ?
            \\ORDER BY e.created_at DESC
            \\LIMIT ?;
        ;

        const stmt = try sqlite.prepare(self.db, sql);
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, query);
        try sqlite.bindInt(stmt, 2, @intCast(limit));

        while (try sqlite.step(stmt)) {
            const data_text = sqlite.columnText(stmt, 4);
            try events.append(self.allocator, Event{
                .id = try self.allocator.dupe(u8, sqlite.columnText(stmt, 0)),
                .source = try self.allocator.dupe(u8, sqlite.columnText(stmt, 1)),
                .message = try self.allocator.dupe(u8, sqlite.columnText(stmt, 2)),
                .level = Level.fromString(sqlite.columnText(stmt, 3)),
                .data = if (data_text.len > 0) try self.allocator.dupe(u8, data_text) else null,
                .created_at = sqlite.columnInt64(stmt, 5),
            });
        }

        return events;
    }

    pub fn tail(self: *Store, count: u32, since_id: ?[]const u8) !std.ArrayList(Event) {
        var events: std.ArrayList(Event) = .empty;
        errdefer {
            for (events.items) |*e| e.deinit(self.allocator);
            events.deinit(self.allocator);
        }

        if (since_id) |sid| {
            const resolved = self.resolveId(sid) catch return events;
            defer self.allocator.free(resolved);

            const stmt = try sqlite.prepare(self.db,
                \\SELECT id, source, message, level, data, created_at
                \\FROM events WHERE id > ? ORDER BY created_at ASC LIMIT ?;
            );
            defer sqlite.finalize(stmt);
            try sqlite.bindText(stmt, 1, resolved);
            try sqlite.bindInt(stmt, 2, @intCast(count));

            while (try sqlite.step(stmt)) {
                const data_text = sqlite.columnText(stmt, 4);
                try events.append(self.allocator, Event{
                    .id = try self.allocator.dupe(u8, sqlite.columnText(stmt, 0)),
                    .source = try self.allocator.dupe(u8, sqlite.columnText(stmt, 1)),
                    .message = try self.allocator.dupe(u8, sqlite.columnText(stmt, 2)),
                    .level = Level.fromString(sqlite.columnText(stmt, 3)),
                    .data = if (data_text.len > 0) try self.allocator.dupe(u8, data_text) else null,
                    .created_at = sqlite.columnInt64(stmt, 5),
                });
            }
        } else {
            const stmt = try sqlite.prepare(self.db,
                \\SELECT id, source, message, level, data, created_at
                \\FROM events ORDER BY created_at DESC LIMIT ?;
            );
            defer sqlite.finalize(stmt);
            try sqlite.bindInt(stmt, 1, @intCast(count));

            while (try sqlite.step(stmt)) {
                const data_text = sqlite.columnText(stmt, 4);
                try events.append(self.allocator, Event{
                    .id = try self.allocator.dupe(u8, sqlite.columnText(stmt, 0)),
                    .source = try self.allocator.dupe(u8, sqlite.columnText(stmt, 1)),
                    .message = try self.allocator.dupe(u8, sqlite.columnText(stmt, 2)),
                    .level = Level.fromString(sqlite.columnText(stmt, 3)),
                    .data = if (data_text.len > 0) try self.allocator.dupe(u8, data_text) else null,
                    .created_at = sqlite.columnInt64(stmt, 5),
                });
            }

            std.mem.reverse(Event, events.items);
        }

        return events;
    }
};
