# gust — a networked sibling to vent (design sketch)

> Status: **thought experiment, not a plan.** Captured 2026-04-07 during a
> conversation about "what would a version of vent that crosses machines
> look like?" Nothing here commits us to building anything, and nothing
> here should change vent itself. This doc exists so we can come back to
> it later and either flesh it out, shoot it down, or salvage parts.

`vent` is a single-machine tool. Its correctness rests on POSIX `O_APPEND`
atomicity (writes ≤ PIPE_BUF interleave as whole records) and SQLite WAL
(which explicitly does not work over network filesystems). Those
guarantees stop at the machine edge. This doc sketches what a sibling
tool — call it `gust` for now — might look like if we wanted to observe
an event stream across several machines without abandoning the
sprawl/local-first aesthetic.

The working name is `gust` because it's vent with the wind picked up.
Other contenders we liked: `drift`, `flow`, `herald`. Bikeshed later.

## The fundamental shift

What you inevitably lose, no matter how cleverly you build it:

- **Total ordering.** Across N machines with independent clocks, "what
  happened first" is not answerable without coordination (Lamport / HLC /
  Raft). You get per-node order + causal-between-nodes + wall-clock
  best-effort, and you learn to live with it.
- **Single source of truth.** In `vent`, `events.jsonl` is *the* file.
  Across machines the truth is distributed — every node has a partial
  view, and "the stream" is a merge.
- **Synchronous semantics.** `vent emit` returns after the write hits
  local disk. A networked variant still returns after local disk, but
  remote replication is async.

What we want to keep:

- **Local-first.** `emit` never blocks on the network. If the network is
  down, writes go to local disk and replicate when it comes back.
- **JSONL as the wire format.** No new serialization to learn.
- **Tool composability.** Don't fold networking into `vent` itself.
  `vent` stays the single-machine correctness engine; `gust` is a boring
  data mover that sits beside it.

## Shape: vent + a sidecar

`vent` doesn't change. Every machine runs its own local `.vent` exactly
as today. `gust` is a separate binary that only touches the JSONL file.

```
┌─────────────────┐     ┌─────────────────┐
│   machine A     │     │   machine B     │
│                 │     │                 │
│  vent emit ─────┼─────▶  events.jsonl   │
│   (local)       │     │   (local)       │
│       │         │     │       ▲         │
│       ▼         │     │       │         │
│   events.jsonl  │     │   vent list     │
│       │         │     │   (local)       │
│       ▼         │     │                 │
│  gust ship ─────┼─────▶  gust serve     │
│   --follow      │ HTTP │   --port 7823  │
└─────────────────┘     └─────────────────┘
```

Two subcommands carry everything:

```bash
# Long-running: tail local JSONL, POST new lines to a peer.
gust ship --to http://peer:7823 --follow

# HTTP server: receive lines and append to local .vent.
gust serve --port 7823
```

The replication loop:

1. `gust ship` tails `$VENT_STORE/events.jsonl` from a checkpoint offset.
2. For each new line it POSTs the raw JSONL to the peer's `gust serve`
   endpoint.
3. `gust serve` validates, checks the event id against the local store
   for idempotency, and if new, appends to the local JSONL using the
   same `O_APPEND` + PIPE_BUF trick `vent` already uses.
4. The peer's own `vent` (running independently) picks up the new line
   on its next query — it doesn't know or care the line came from
   elsewhere.
5. Shipper advances its checkpoint.

## Design decisions that matter

### 1. Globally unique IDs without coordination

Today vent IDs are ULIDs. For a multi-node world, prefix with a
`node_id`:

```
node_01JAZY.01JB2Q3K7HMEX4F5W6R8Y9P0QZ
 └─ short node id  └─ existing ULID
```

Each `.vent` store picks a `node_id` at `init` time (random or derived
from hostname). Event ids are now globally unique without any central
registry. Idempotent receive is a one-line `INSERT OR IGNORE` on the
primary key.

### 2. Causal annotation, not total order

Add two fields to every JSONL record:

```json
{
  "id": "node_A.01JB…",
  "created_at": 1712509800123,
  "received_at": 1712509800456,
  "path": ["node_A", "node_B"],
  …
}
```

- `created_at` — origin's wall clock, frozen at emission, never rewritten.
- `received_at` — this node's wall clock when the event arrived.
  Lets you sort in local-arrival order for debugging without losing
  the authoritative origin time.
- `path` — list of node_ids the event has traversed. Used to prevent
  forwarding loops in mesh topologies: if node C sees an event whose
  `path` already contains `node_C`, drop it.

Clock skew is now explicit instead of hidden. You can see it in the
data.

### 3. Shipper is stateful; receiver is (almost) not

- **Shipper state:** one cursor file per peer —
  `.vent/gust/peer-B.cursor` = last JSONL byte offset successfully ACKed
  by that peer. Survives crashes. If the peer was down for an hour,
  shipper picks up exactly where it left off.
- **Receiver state:** just the local `.vent` store. Idempotent on
  duplicate ids. You can restart it at any time with no recovery step.

### 4. Backpressure is free because the JSONL *is* the buffer

Shipper falling behind a slow peer? The per-peer cursor just lags.
No separate queue, no memory pressure, no "disk full in the outbox
directory" problem. The shipper never has to decide whether to drop
events — the JSONL is already persistent storage.

### 5. Delivery semantics: at-least-once → effectively exactly-once

Shipper retries on HTTP failure. Receiver deduplicates by id. Net
effect: every event lands in every destination exactly once
(eventually), no matter how many times the shipper crashed mid-POST.

### 6. Topology is configuration, not code

`gust` doesn't choose a topology. You compose one by running shippers
and servers in the right arrangement:

- **Star** — every node runs `gust ship --to http://hub:7823`. Hub runs
  `gust serve`. Simple, one network hop, hub is a SPOF for replication
  (not for emission — everyone still has a full local store).
- **Mesh** — every node ships to every other node. Full redundancy,
  highest bandwidth cost.
- **Tree** — edge nodes ship to regional aggregators ship to root. For
  bigger fleets.
- **Unix-pipe** — `gust ship --to ssh://host 'gust serve --stdin'`. Zero
  HTTP server. Nice for one-off debugging sessions.

## How it differs from vent in one paragraph

`vent` is a single-machine tool whose correctness rests on POSIX
`O_APPEND` atomicity and a SQLite WAL that doesn't cross filesystem
boundaries. `gust` acknowledges that those guarantees stop at the
machine edge and replaces them with: node-prefixed ids, idempotent
receive, per-peer cursor checkpoints, explicit
`created_at`/`received_at`/`path` annotations on every event, and a
long-running shipper process per peer relationship. `vent` knows nothing
about networks. `gust` knows nothing about how events are emitted — it
just ships JSONL.

## Open questions / things to think about more

1. **Authentication.** Shared secret in an `Authorization:` header is
   the minimum. Real deployments want TLS and per-peer certs, and that's
   where "boring data mover" starts growing. Probably fine to punt to
   `caddy` / `stunnel` / `wireguard` in front of `gust serve` rather
   than building auth into `gust` itself.

2. **Backfill on join.** When a new node joins, does it want full
   history from peers or just from-now? If full: shipper streams from
   offset 0. If from-now: offset = current file length. Flag on
   `gust ship`.

3. **Compaction.** Over months/years the JSONL grows unbounded. `vent`
   doesn't solve this either. Eventually we want `vent rotate` (seal
   current JSONL, start a new one, convention for querying across
   segments). Orthogonal to networking but related — any compaction
   scheme has to keep cursor offsets meaningful across rotations.

4. **Write amplification in a mesh.** Full mesh of N nodes ships every
   event N-1 times. Fine for N < 10, painful for N > 100. Star fixes
   it; a proper gossip protocol (anti-entropy, merkle trees) fixes it
   more cleverly but costs a lot of complexity. Punt until we feel the
   pain.

5. **Is this a thing people want?** For "ship logs between machines"
   most people reach for syslog / journald / vector / fluent-bit /
   vector. Those work and are mature. The reason to build `gust` is the
   same reason to build `vent`: those tools are heavy, not
   file-backed-first, and don't compose with shell pipelines the way
   sprawl tools do. If you're debugging a multi-agent system across a
   few laptops and you want `gust ship --to http://my-mac:7823 --follow`
   running in a tmux pane, none of them fit. If you're running a
   production log-shipping pipeline, `gust` is not what you want.

6. **What we probably shouldn't build in.** Aggregation/rollups,
   alerting, dashboards, cross-node queries without ingest-first. Those
   are `mon`-shaped problems, not `gust`-shaped ones. `gust` just moves
   bytes.

7. **Does `gust serve` append via `vent` as a library, or does it write
   directly to the JSONL?** Direct write is simpler but duplicates the
   atomic-append logic. Library call is cleaner but couples the two
   binaries. Probably: `gust` vendors the same append helper from
   `store.zig`.

8. **Ordering guarantees on the receive side.** Two events from the
   same source node, shipped sequentially — does `gust serve` preserve
   their order? Yes if the shipper serializes POSTs (which it should).
   If we ever parallelize POSTs for throughput, we'd need per-source
   sequence numbers to detect reordering, and that's a whole new mess.
   Start serial.

## Minimal MVP if we ever build it

Dead-simple first cut:

- `gust serve --port N` — HTTP server, one POST endpoint accepting a
  single JSONL line. Appends to `$VENT_STORE/events.jsonl` via the same
  atomic-append code vent uses. Returns 200 on accept, 409 on duplicate
  id, 400 on bad line.
- `gust ship --to URL` — reads a cursor file, `tail -f`-style streams
  new lines, POSTs one at a time, updates cursor on ACK.
- `vent init` gains a `node_id` at store creation and stamps it into
  every emitted event id. (This is the one change that would touch
  vent, and we'd do it in a backward-compatible way: a new store has a
  node prefix; an old store without one still reads fine.)
- No auth, no TLS, no mesh magic. Just two loops and a cursor file.

That's probably ~500 lines of Zig and a weekend. Everything else
(authentication, HLCs, compaction, gossip) is extensions on top.

## The reason to like this shape

`vent` stays laser-focused on being correct on one machine. `gust` stays
laser-focused on moving bytes between machines. Neither has to know
about the other's internals — they share the JSONL format, which is
already the contract. That's the sprawl way: small tools, file formats
as APIs, and if you want more, you stack another tool on top rather
than growing a single tool sideways.

---

*If we do pick this up, start by validating assumption #5: actually
try using `vent` on one machine plus `scp` on a cron job to a second
machine, and see whether that janky setup is good enough for the
use case. If it is, `gust` is premature. If it isn't, the friction
points will tell you which of the above questions matter most.*
