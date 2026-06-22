# serp-router

A tiny, dependency-light **API key router** for [SerpApi](https://serpapi.com).

You bring a pool of API keys; `serp-router` keeps their live quota in a local
SQLite store and hands out **one key per call** using fair, uniform rotation —
so no single key gets hammered while others sit idle.

```bash
curl -s -G 'https://serpapi.com/account' \
     --data-urlencode "api_key=$(./get_key.sh)"
```

---

## Why

When you have many SerpApi keys (e.g. several free-plan accounts), picking a
usable one at request time normally means querying the API live every time —
slow and wasteful. `serp-router` splits this into two cheap pieces:

1. A **daily refresh** that snapshots each key's real quota into SQLite.
2. An **instant selector** that reads the snapshot and returns one key, without
   touching the network.

## How it works

```
keys.txt ──(daily)──> refresh_keys.sh ──writes──> keys.db ──reads──> get_key.sh ──> 1 key
                          │                                              │
                     hits /account                                 NO network
                    (one call per key)                             (instant, atomic)
```

- **`keys.txt`** — your master list of keys, one per line. The source of truth
  for *which keys exist*. Gitignored.
- **`keys.db`** — SQLite store of *each key's state*. Derived and regenerable;
  delete it and a refresh rebuilds it. Gitignored.

### Selection logic (uniform rotation)

`get_key.sh` picks, in a single atomic transaction:

1. Among **eligible** keys with searches left, the one **served the fewest times**
   since the last refresh (tie-break: least recently served). This spreads load
   evenly across the pool.
2. If none has balance left, it falls back to the least-served eligible key
   (least-bad) so a caller still gets something.
3. The chosen key's local counter is decremented atomically, so parallel callers
   never collide or get the same key by accident.

A key is **eligible** when its account is `Active`. Keys that come back as
`verified email` (restricted — searches don't work) or that fail the API call are
marked ineligible and never handed out.

Each daily refresh resets the local counter to the API's real
`plan_searches_left`, which self-corrects any drift (including consumption by
other tools sharing the same keys).

## Requirements

- `bash`
- `curl`
- `jq`
- `sqlite3`

On Debian/Ubuntu: `sudo apt install curl jq sqlite3`

## Setup

```bash
# 1. Provide your keys (one per line). keys.txt is gitignored.
cp keys.txt.example keys.txt
$EDITOR keys.txt

# 2. Build the store (queries /account for every key, ~0.5s each).
./refresh_keys.sh

# 3. Get a key.
./get_key.sh
```

## Usage

### Get one key

```bash
./get_key.sh
# -> a single 64-char key on stdout (nothing else)
```

Contract — designed to compose in command substitution:

- **stdout** = the raw key only
- **stderr** = logs / errors
- **exit 0** if a key was delivered, **exit 1** if none are available

```bash
curl -s -G 'https://serpapi.com/account' \
     --data-urlencode "api_key=$(./get_key.sh)"
```

### Optional: install a global command

Drop a one-line wrapper anywhere on your `PATH` so you can call it from any
directory (point it at your clone's absolute path):

```bash
mkdir -p ~/.local/bin
cat > ~/.local/bin/serp-key <<'EOF'
#!/bin/bash
exec /absolute/path/to/serp-router/get_key.sh "$@"
EOF
chmod +x ~/.local/bin/serp-key
```

Now `serp-key` works everywhere:

```bash
curl -s -G 'https://serpapi.com/account' --data-urlencode "api_key=$(serp-key)"
```

> A thin wrapper (rather than a symlink) is used on purpose: `get_key.sh`
> resolves `keys.db`/`lib.sh` relative to its own location, which a symlink in a
> `bin` directory would break.

### Refresh daily (cron)

```cron
# Refresh quotas every day at 03:00
0 3 * * * /absolute/path/to/serp-router/refresh_keys.sh >> /absolute/path/to/serp-router/refresh.log 2>&1
```

### Re-validate (read-only report)

`validate_keys.sh` prints a live status report for every key in `keys.txt`
without touching `keys.db` — handy for a quick health check.

```bash
./validate_keys.sh
```

## Files

| File | Purpose |
|------|---------|
| `refresh_keys.sh` | Daily job: query `/account` per key, upsert state into `keys.db`. |
| `get_key.sh` | Selector: return one key via uniform rotation (atomic). |
| `validate_keys.sh` | Read-only live status report from `keys.txt`. |
| `lib.sh` | Shared DB path + schema init (WAL, busy timeout). |
| `keys.txt.example` | Template for your `keys.txt`. |
| `.gitignore` | Excludes `keys.txt`, `keys.db`, logs. |

## Notes & caveats

- **Accounting granularity:** the router assumes roughly **one search per
  `get_key.sh` call**. If a consumer grabs a key once and makes many searches
  with it, the local rotation counter under-counts until the next daily refresh
  re-syncs from the API. For "one search per delivered key" usage it's exact.
- **Concurrency:** selection is a single `BEGIN IMMEDIATE` transaction with WAL
  and a busy timeout, so many parallel callers are safe (tested at 100-way).
- **Secrets:** `keys.txt` and `keys.db` are gitignored and must never be
  committed. Consider `chmod 600 keys.txt keys.db`.

## Disclaimer

For educational and security-research purposes. Use only with API keys you are
authorized to use, and within SerpApi's terms of service.
