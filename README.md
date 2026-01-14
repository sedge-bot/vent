# vent - Event Stream

A lightweight event logging system for multi-agent orchestration. Unlike `box` (addressed messages between agents), `vent` captures unaddressed system events for observability and debugging.

## Philosophy

**Box** is mail: sender → recipient, with subjects and threading.
**Vent** is a stream: "this happened" with no recipient.

Use `vent` for:
- System events (phase transitions, timeouts, circuit breakers)
- Agent lifecycle (started, stopped, stuck detection)
- Performance data (timing, costs, resource usage)
- Debugging breadcrumbs ("about to call API", "received 3 results")

Don't use `vent` for:
- Agent-to-agent communication (use `box`)
- Things that are already captured in `box` messages

## Usage

```bash
vent init                                    # Create .vent store

# Emit events
vent emit orchestrator "agents launched"
vent emit opus "starting code review"
vent emit orchestrator "phase transition" --data '{"from": "review", "to": "discussion"}'
vent emit monitor "agent stuck" --level warn --data '{"agent": "gpt", "idle_seconds": 120}'

# Query events
vent tail                                    # Watch events in real-time
vent tail --source opus                      # Filter by source
vent list                                    # Recent events (last 100)
vent list --since 5m                         # Events from last 5 minutes
vent list --source orchestrator              # Filter by source
vent list --level warn                       # Filter by level

# Search
vent search "stuck"                          # Full-text search
vent search "phase" --source orchestrator
```

## Data Model

```
Event:
  id: string (evt_ULID)
  source: string              # Who/what emitted this event
  message: string             # Human-readable description
  level: "debug" | "info" | "warn" | "error"  # Default: info
  data: json?                 # Optional structured data
  created_at: ISO8601
```

## Storage

Walk up for `.vent/` directory or use `VENT_STORE` env var.

- `events.jsonl` - Append-only source of truth (git-friendly)
- `events.db` - SQLite with FTS5 index for fast queries

On startup, SQLite is rebuilt from JSONL if needed (same pattern as `tix` and `box`).

## Output Formats

```bash
vent list                      # Human-readable (default)
vent list --json               # Machine-readable JSON
vent list --jsonl              # Streaming JSONL
```

Human-readable format:
```
10:01:15 [info] orchestrator: agents launched
10:02:33 [info] opus: starting code review
10:02:46 [info] orchestrator: phase transition {"from": "review", "to": "discussion"}
10:05:12 [warn] monitor: agent stuck {"agent": "gpt", "idle_seconds": 120}
```

## Integration Patterns

### Orchestrator Event Logging
```bash
vent emit orchestrator "starting review session" --data "{\"pr\": \"$PR_NUM\"}"
# ... launch agents ...
vent emit orchestrator "agents launched" --data "{\"agents\": [\"opus\", \"gpt\", \"gemini\"]}"

# Monitor loop
while true; do
    if stuck_detected; then
        vent emit monitor "agent stuck" --level warn --data "{\"agent\": \"$agent\"}"
    fi
    sleep 15
done
```

### Agent Breadcrumbs
```bash
# In agent prompt: "Use vent emit to record significant actions"
vent emit opus "found 3 potential issues"
vent emit opus "reading file" --data '{"path": "src/auth.ts"}'
vent emit opus "submitting verdict" --data '{"verdict": "MERGE"}'
```

### Debugging Failed Runs
```bash
# What happened in the last 10 minutes?
vent list --since 10m

# What did the orchestrator do?
vent list --source orchestrator

# Any warnings or errors?
vent list --level warn
vent list --level error

# Search for specific issues
vent search "timeout"
vent search "circuit breaker"
```

### Correlation with Box
```bash
# Get timeline of events
vent list --since 30m --json > events.json

# Get messages from same period
box list --since 30m --json > messages.json

# Merge and analyze (or use the TUI viewer)
```

## Environment Variables

- `VENT_STORE` - Path to .vent directory (default: walk up from cwd)

## Exit Codes

- 0: Success
- 1: Error (store not found, invalid args, etc.)

## Design Notes

### Why Not Just Use Box?

Box has sender/recipient semantics. Events like "timeout occurred" or "circuit breaker triggered" don't have a natural recipient. Forcing them into box's model muddies the abstraction.

### Why Not Just Print to Stderr?

You could, but:
- No persistence across sessions
- No structured data
- No querying/filtering
- No correlation with other events

### Relationship to TUI Viewer

`vent` is the agent-facing tool for emitting and querying events. The TUI viewer (separate tool) provides a human-facing dashboard that merges `vent` events, `box` messages, and `tix` tickets into a unified timeline.

## Building

```bash
cd ~/src/hack/vent
zig build -Doptimize=ReleaseFast
```

Binary placed in `./zig-out/bin/vent`.

## Part of sprawl

`vent` is part of [sprawl](https://github.com/fielding/sprawl), a collection of composable tools for multi-agent orchestration.

| Tool | Description |
|------|-------------|
| [tix](https://github.com/fielding/tix) | Lightweight issue tracker |
| [box](https://github.com/fielding/box) | Mailbox messaging for agent-to-agent communication |
| [hold](https://github.com/fielding/hold) | Block until a condition is met |
| [mon](https://github.com/fielding/mon) | TUI monitor for humans |

## License

MIT
