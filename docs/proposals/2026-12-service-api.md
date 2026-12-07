# One API for the services that read health

Status: steps 1 and 2 live (health-api, `/internal/v1/position` and `/journeys`; travel pulls, the push is gone). Step 3, coach, next. Task #2186.

## Why

Two services read health today, each its own way:

- **coach** calls `/internal/*` with one shared `X-Service-Token` and names the
  user in `?user=`. Any holder of the token reads anyone's places and recovery.
  The shapes are hand-copied on both sides; a renamed field fails at runtime.
- **travel** is pushed each newest OwnTracks fix by `routes/owntracks.rs`
  (`tell_travel`): a side task of an unrelated handler, with its own URL, its
  own token, and a network policy admitting health into travel.

A third need is coming: travel's weekday morning wants "how long from home
until the train moves", which only health's decoded days know.

## The design

### 1. A token names the caller

Each caller has its own token (`INTERNAL_TOKEN_TRAVEL`, `INTERNAL_TOKEN_COACH`),
all reading `INTERNAL_USER`'s data; which endpoints each may read is
`Verified.InternalAccess`:

| caller | user | may read |
|---|---|---|
| coach | the owner | places, place/current, recovery, recovery/history |
| travel | the owner | position, journeys |

The token is the identity, as fleetwatch's ingest does it: health looks the
token up, and the row says whose data and which endpoints. `?user=` goes; a
caller cannot ask for another user. A token per caller also means one can be
rotated or revoked without touching the other.

### 2. Paths are versioned, types are shared

Routes move to `/internal/v1/…`. The request and response types live in a
small crate in this repo, `health-api`, which coach and travel take as a git
dependency pinned by commit (as the apps pin `ui-harness`). A renamed field
then fails the consumer's build, and a breaking change is a `v2` path served
beside `v1` until both callers have moved.

### 3. travel pulls the position; health pushes nothing

`GET /internal/v1/position` → the newest fix (lat, lon, accuracy, taken at),
or null. The OwnTracks proxy already writes every fix to `motion_log` as it
passes, so the newest row is the answer; no new table. travel's loop already runs once a minute and reads the position at
the tick, so a pull is as fresh as the push was, and:

- `tell_travel`, `TRAVEL_POSITION_URL/TOKEN` and travel's
  `/internal/position` go; the OwnTracks handler goes back to being only a
  proxy;
- the network policy turns round: travel → health, the way coach already
  calls;
- health no longer knows travel exists.

travel keeps the last answer for its own pages (an address search ranked near
the owner); when health is down the answer goes stale, which travel already
treats as "position unknown".

### 4. Summaries, not history

`GET /internal/v1/journeys?from=<lat>,<lon>&to=<lat>,<lon>&days=180` → what
the decoded days say about going from one place to another:

```text
n                 journeys found from `from`'s place to `to`'s place
access            leaving `from` until the first ride moves: n, median, p80, p90 (minutes)
walking           the walking within `access` (no platform wait)
by_first_line[]   per line: n, door-to-door median, p80, p90
```

The caller sends coordinates, not health's place ids: travel keeps its own
home and work (the owner sets them there; an office move counts the day it is
set), and health matches each to its own place within that place's radius.
No match → `n = 0`, not an error.

A journey that stops somewhere health did not name (a detour, up to five
hours in the owner's history) is not a commute: only journeys whose
segments between the two places are rides, walks and station waits count,
and the door-to-door figures come from those alone.

The decisions are Lean's (`docs/design/lean-and-rust.md`): matching a point to
a place, picking a day's journeys out of its segments, and the quantiles (one
percentile rule, the one `RestHr` uses). Rust loads `decoded_days` for the
window and serves the answer. Nothing leaves health but these numbers.

## Steps

1. `health-api` crate; the caller table; `/internal/v1/position` and
   `/internal/v1/journeys` (Lean module `Verified.Journeys`, with `#guard`s on
   a synthetic day).
2. travel moves to the pull and the journeys call; `tell_travel` and its
   config go; netpol flips.
3. coach moves to `/internal/v1/*` and its own token.
4. The unversioned `/internal/*` routes and the shared `SERVICE_TOKEN` go.

Each step deploys alone; old and new paths overlap until the caller has moved.

## Not in this

- Inferring travel's home or work from health's places: travel is told.
- Line choice ("Met or Jubilee"): travel's, from the timetable; `by_first_line`
  is the evidence it checks itself against as journeys accrue.
