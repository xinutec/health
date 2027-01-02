# Rail-snap — drawing train journeys on the rail track

On the Map tab a train ride otherwise renders as a wild GPS zigzag:
underground and in cuttings the phone falls back to cell-tower
positioning and the fixes scatter hundreds of metres off the track.
Rail-snap replaces that zigzag, for a confidently-classified train
segment, with the journey drawn on the actual OSM rail line.

⚠ **Its `src/**.ts` paths are HISTORICAL** — they name the TypeScript backend,
deleted whole in #975. The prose is kept as the record of why each decision was
taken; the paths are not a map of the code today. `docs/design/timezone.md`
shows the convention: a "Where these things live now" section mapping each name
to the Rust or Lean symbol that does the work (#919).

## Likelihood match first

`refresh-rail-routes` first matches the route's rides on the rail ways along
them (`lean/Verified/Geo/RailMatch.lean`, the road matcher's Viterbi with no
way-switch prior): each fix weighs where the track goes, so of two parallel
lines the one the fixes follow is drawn, where the station-anchored snap below
takes the shortest path between the stations. The match refuses a ride rather
than guess: under three fixes, over two fifths of them more than 50 m from any
track (the scatter below), or a step no route joins. The route's track is its
fullest ride's that is not refused, so a stray fix by another line costs that
ride and not the route; when every ride is refused, with its reasons in the
job's log, the snap draws it.

The rail profile differs from the road one where a train does:

- **No corridor penalty.** Fixes an hour apart would hold the route to the
  straight chord between them, and filing those chords grew with the square of
  the gap (it refused every long ride on 12-17).
- **Real switches only.** The road profile bridges gaps of 8 m between ways. A
  double track's rails lie 3 m apart, so on rails each bridge was a switch that
  is not there, and a path could change over and run back beside itself.
- **Every track in reach is a candidate.** The five nearest segments can all be
  another line's, and with real switches the ride's own track has to be among
  them at every fix.
- **No turning round.** A noisy fix behind the last one has the match run back to
  it and out again. `Retrace.unwind` takes every such out-and-back out of the
  path (`unwind_forward`: no move of the result runs back over the one before).
- **On its own line.** Two lines side by side lie nearer to each other than a fix
  to either, so a ride is matched on the rails of the line its label names, and on
  any only where those do not carry it.
- **From station to station.** A ride's fixes begin when its train is out of the
  tunnel, and end before it is in the next. `RailEnds.atStations` joins the track
  on to its stations over the line's own rails, and cuts it where it runs past
  them: OSM has a platform's stop as a node of its track. A track no rails lead to
  both its stations is refused, for it would be drawn short on every ride.

The fixes are the cleaned raw ones (`rawFixes`), not the Kalman `points`: its
constant-velocity model overshoots a curve at 300 km/h, a median 43–94 m off the
fixes and up to 839 m.

A track is kept per label and drawn for every ride on it. `unknown_rail`, the
decoder's name for a train whose line it cannot tell, is many journeys, so it
gets none: `matchRoute` gives it no track (`matchRoute_unnamed`), and
`cachedTrack` reads no row for it (`cachedTrack_unnamed`).

## Station-anchored algorithm

The snapper never looks at fix positions. Real train-run GPS cannot
trace the journey — a platform dwell-clump, fixes that report good
accuracy but sit a kilometre off, and coarse cell-tower scatter each
defeat a different route-fit metric. What *is* reliable for a confident
train run is its `<board> → <alight>` station-pair label.

`lean/Verified/Geo/RailSnap.lean` (`snapTrainSegment`, pure) therefore:

1. parses the boarding and alighting station names from the label;
2. resolves their coordinates from the local OSM station mirror;
3. builds a graph of the rail network from `osm_lines` geometry, with
   gap-bridging so ways that fail to share a node still connect;
4. runs Dijkstra between the two stations;
5. interpolates the segment's time window linearly along that path.

Because fix positions are never load-bearing, the three GPS
pathologies above cannot corrupt the result. A segment that cannot be
snapped — unknown station, geometry disconnected in the mirror — yields
no path, and the map falls back to the raw track.

## Precompute architecture

Reading the rail corridor (`queryRailCorridor`) is a heavy spatial
scan of the ~1M-row `osm_lines` mirror — far too slow for the dashboard
request path. So the geometry is computed offline:

- **`rail_route_cache`** table — the snapped polyline keyed by the
  run's `<board> → <alight>` route label. A route's drawn geometry is
  the same every time it is travelled, so the work is reused across
  every day that route appears. It is a pure cache: recomputable, no
  incremental accumulator.
- **`refresh-rail-routes`** CLI — walks a recent window of days
  (default 21), resolves each distinct route's geometry, and upserts
  them transactionally. Runs daily in the `health-rail-refresh`
  CronJob. The window is short on purpose: each of its days is folded.
  An older day has its turn once in fourteen nights
  (`rail_route::older_days`) and gives only the rides without a track:
  a new decoder version named them anew, or their rails came into the
  mirror since.
- **Corridor** (`rail_route::network`) — the rails are read from the
  label's boarding station, through the ride's fixes, to its alighting
  one: on a two-fix tube ride no fix comes near either, and one all under
  ground has none, and is drawn by its stations and its line. Between two
  fixes the read reaches half their distance to either side, as far as a
  line that turns a right angle between them can run. An area the mirror
  does not hold is a hole in the network that is not on the ground: it is
  queued for `extract-osm`, and the route is tried again the next night, an
  older day's with its next turn.
- **Request path** — `annotateSnappedPaths` in the velocity pipeline
  does one indexed lookup into `rail_route_cache` and interpolates the
  segment's time window onto the cached geometry. A route not yet
  cached draws raw until the fill behind it (`rail_route::offer`) has
  snapped it from the day's own fixes; one too long for the server's
  memory (`FILL_WAYS_MAX`), until the nightly job has.

Because the cache key is the full `wayName` string, the *label* is
load-bearing for geometry: a run that loses its `· <line>` suffix keys
a different route than the same journey labelled with it, and a
labelling failure downgrades the drawn line to raw GPS — whose
alight-side reacquire tail can cut across buildings at street level.
One measured cause: `resolveRideLabel`'s line intersection used the
raw endpoint fixes, and an off-corridor street-reacquire fix returns no
lines at all, emptying the intersection. The labeller now retries the
intersection at the *resolved stations' own node coordinates*
(`NearbyStation.lat/lon`) when the fix-point intersection is empty or
ambiguous — the stations are the physical endpoints being asked about;
the fixes were only ever a proxy for them. Fallback-only, so runs the
fix-point intersection already resolves are untouched, and fixture
recordings that predate the coordinate fields skip the retry.

The frontend renders a `snappedPath` as a distinct dashed polyline so
it reads as inferred, not measured.

The shortest-path core is `lean/Verified/Rail/`, with a certified checker
(`dijkstraC_correct`): a returned path attains the oracle minimum, and a
certification failure is an honest `none`.

## Testing

`rust/backend/tests/rail_gate.rs` replays the nightly job's routes
(`tests/golden/rail/`: real rides and the rails along them, never in this repo)
and grades each track against `rail-baseline.json`: how it was found, its
length, the metres it covers twice, how far its fixes lie from it, and how far it
ends from its stations. Each route is replayed once more with its rides cut
short at both ends, as a tunnel does.
`refresh-rail-routes --dry-run --dump <dir>` writes the routes; `RAIL_BLESS=1`
rewrites the baseline.

`rust/backend/tests/rail_snap.rs` runs the snapper against a captured
real-day fixture (`tests/fixtures/railsnap/`, gitignored — real
coordinates) and asserts outcome properties a synthetic test cannot:
the path spans the journey, sits on the rail network, is monotonic,
and is a sane length. It is `skipIf`-absent, so CI without the fixture
skips it; locally it is the verdict. ⚠ The capture tool went with the
TypeScript, so the fixture cannot be regenerated (see the table below).

## Rejected approaches

- **Per-fix map-matching.** The first attempt projected each raw GPS
  fix onto a route polyline. It shipped and was reverted three times —
  no route-fit metric survived the GPS pathologies above, and the
  snapped path collapsed to a degenerate blob.
- **Corridor query on the request path.** Running `queryRailCorridor`
  inside `computeVelocity` blew a rail-day computation out to minutes.
  Hence the offline precompute + cache.
- **`osm_way_routes` route-relation mirror.** Mirroring way → route
  membership was intended to disambiguate parallel lines. Its Overpass
  fetches and bulk inserts created DB write contention that crippled
  the corridor query, and nothing consumed the data. It was dropped;
  the table remains inert. If line disambiguation is built later it
  needs route membership, but populated by a deliberate, throttled,
  non-request-path job.

## Where these things live now

⚠ **THE `src/**.ts` PATHS ABOVE ARE HISTORICAL** — see the note at the top. This
is the map from those names to the code that does the work today, BY SYMBOL: a
symbol survives a move, a line number does not (#919, #1205).

| the document says | today |
| --- | --- |
| `src/geo/rail-snap.ts` — `snapTrainSegment` | `lean/Verified/Geo/RailSnap.lean` — `snapTrainSegment`, plus `snapTrainSegmentOnLine` for the single-line fallback. Its production caller is `lean::rail_snap`, the `railsnap` serve mode |
| `tests/railsnap-e2e.test.ts` — the end-to-end check | `rust/backend/tests/suite/rail_snap.rs` |
| `src/cli/capture-railsnap-fixture.ts` — the capture tool | ⚠ **NO SUCCESSOR, and the fixture under `tests/fixtures/railsnap/` therefore cannot be regenerated.** The tool went with `src/` (#975) and nothing replaced it, so the captured file is the only copy and a lost or stale one cannot be rebuilt from this repo |
