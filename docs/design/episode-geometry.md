# Episode geometry — one day, two renderers

The "your day" narrative reads clean while the Map tab shows artefacts:
a walk drawn on a rail track near a station, a confident tube ride
rendered as a raw GPS zigzag, a stay smeared into a cloud of jittered
fixes. The narrative does not have these problems. The reason is
structural, not cosmetic.

⚠ **Its `src/**.ts` paths are HISTORICAL** — they name the TypeScript backend,
deleted whole in #975. The prose is kept as the record of why each decision was
taken; the paths are not a map of the code today. `docs/design/timezone.md`
shows the convention: a "Where these things live now" section mapping each name
to the Rust or Lean symbol that does the work (#919).

## The diagnosis

The narrative and the map are two *projections of the same day*, but
today they are computed from different inputs at different levels of
abstraction:

- The **narrative** (`timeline.component`) renders the `DayState[]`
  sequence — the smoothed, merged, non-overlapping episodes produced by
  `segmentsToDayStates`. Short blips are absorbed; sleep spans its full
  window; modes are mutually exclusive.
- The **map** (`map.component`) renders the *raw* `EnrichedSegment[]`
  with an opportunistic train-only snap (`snappedPath`) bolted on. It
  iterates the unmerged segments and draws each one's raw fixes.

Two sources of truth drift. A platform walk that the day-state layer
folds into its surroundings still appears on the map as its own raw
trace — and if those fixes happen to sit over the track (the person was
on the platform), it reads as "walking on the rails". The map is not
wrong about the GPS; it is telling a *different story* than the
narrative because it renders a different model.

The fix is not to patch the map. It is to give the map the **same
source of truth the narrative already uses**, so the two cannot
disagree by construction.

## The principle

Each episode asks one question: *what is the most truthful spatial
depiction of this episode, given everything we know?* The answer is
governed by a single rule:

> **Snap to structure only when structural knowledge beats the raw
> signal. Keep the raw signal when it is itself the best truth.**

- A **train** ride: GPS is coarse or absent underground, but the
  `<board> → <alight> · line` triple is strong structure. The rail
  geometry is *more* truthful than the fixes (this is the lesson of
  rail-snap, see `rail-snap.md`).
- A **walk** across a park with good GPS: the raw trace *is* the truth.
  Map-matching it to the nearest footpath would move it off where the
  person actually walked → keep raw, clean only the teleport spikes.
- A **stay**: the truth is a venue, not a smear of fixes → collapse to
  a single anchored point.
- A **gap / unknown**: we do not know the path → draw an explicit
  tentative connector (or nothing), never a confident-looking invented
  line.

This is the same value system that makes the narrative good — *honest
low-confidence beats fabricated precision* — applied to pixels.

## The model

`DayState` is already the canonical episode for the narrative. We do not
replace it; we resolve a **display geometry** for each one and let both
views render the same episode sequence. The output is a self-describing
geometry array, one entry per `DayState` (1:1):

```
EpisodeGeometry = {
  startTs: number,         // copied from the state, for ordering
  endTs:   number,
  mode:    DayStateMode,   // for the mode colour
  kind:    "snapped" | "raw" | "anchor" | "tentative" | "matched",
  points:  { lat: number; lon: number; inferred?: true }[],   // may be empty
}
```

`kind` is the *geometry provenance*: solid for `raw`/`matched`, dashed for
`snapped`/`tentative`, a dot for `anchor`. Within a walk, a point's `inferred`
dashes the one edge arriving at it (below, "Backed by the map or the track"). There is deliberately **no** `confidence` field: the
only confidence upstream is `EnrichedSegment.confidence`, which is
*mode-classification* confidence (`Verified/Geo/Segments.lean`), not *geometry* trust.
A `snapped` train can be classified with high confidence while its drawn
line is a guess; styling opacity off classification confidence would
paint a fabricated connector boldly because the *mode* was certain — the
exact "visual certainty exceeds model certainty" failure this design
exists to remove, and a violation of `probabilistic-principles.md` Rule
5. `kind` encodes geometry trust categorically and honestly; that is
enough.

`points` carry no `ts`. The `snappedPath` time-clip (below) is done
backend-side before emitting, and the frontend's live-fix connector uses
only the last drawn vertex — so neither needs per-point time. (A future
"scrub the map to a time of day" feature would need `ts` re-threaded;
noted so it is a deliberate omission, not an accident.)

It is shipped as `VelocityResult.episodes`, alongside the existing
`states` (which the timeline keeps reading). The geometry `points` are
map-only and not present in `states`, so this is not a meaningful
duplication.

> **Naming.** This is the *display* layer. It is deliberately **not**
> called "journey": `TubeJourney` was the HSMM per-minute composition concept
> in the TypeScript, and nothing in the tree spells it today. This layer is
> `EpisodeGeometry`, built by `buildEpisodes` in
> `lean/Verified/Geo/EpisodeGeometry.lean`.

### Resolving geometry for a state

`buildEpisodes(states, segments, points)` is a **pure**, sequence-aware
function (no DB, no side effects). `DayState` carries no geometry and no
back-reference to its segments, so the first step is a **state→segment
re-association**: for each state, find the covering segment(s) by
time-overlap (`seg.startTs < state.endTs && seg.endTs > state.startTs`).
This is the O(states × segments) join the rest of the velocity pipeline
already uses for point bucketing; at single-user scale it is trivial.

| episode kind            | strategy   | geometry                                       |
|-------------------------|------------|------------------------------------------------|
| `train` w/ snappedPath  | `snapped`  | the covering train segment's `snappedPath`, time-clipped to the state window |
| `train` w/o snappedPath | `raw`      | the train segment's own fixes (uncached routes still have real GPS — see grounding), spike-rejected |
| `walking` w/ walkMatchedPath | `matched` | the covering walk segment's `walkMatchedPath` — the pedestrian map-matcher's pavement-snapped line (below) |
| `walking`/`cycling`     | `raw`      | the state-window fixes, spike-rejected **+ speed-plausibility filtered** (below) |
| `driving`/`bus`/`plane` | `raw`      | the state-window fixes, spike-rejected         |
| `stationary`/`sleeping` | `anchor`   | one point — the covering segment's centroid     |
| `unknown`               | `tentative`| capped connector across the gap (below)         |
| no covering segment / no resolvable anchor | empty | empty `points` — the map draws nothing |

Two model constructs need their behaviour stated explicitly, because the
naive "bucket points by window" does not cover them:

- **Synthesized sleeping states are definitionally empty.**
  `segmentsToDayStates` emits a sleeping state from a `SleepWindow` with
  *no covering segment* (`DayState.lean`, the morning-sleep-before-first-
  fix case). There are zero fixes in that window by construction, so the
  episode has empty `points` and the map draws nothing — the same as
  today.
- **A merged moving state has one covering segment per leg.** Adjacent
  same-mode segments merge into one `DayState`, but train legs do *not*
  merge: `mergeAdjacent` only joins states `sameState` deems equal, and
  `sameState` compares `wayName` (`DayState.lean`), so two legs with
  distinct `<board>→<alight>·line` labels stay separate. A `train` state
  therefore maps to exactly one train segment and its `snappedPath` is
  unambiguous. A merged `walking` state is resolved from the union of
  state-window fixes, which is what we want.

### Speed-plausibility filter (the motivating fix)

The "walk drawn on the rail track" is **not** resurfacing GPS scatter,
and it is **not** a `pointCount:0` reconstructed leg — both were
plausible theories, both disproved by replaying a captured fixture (see
grounding). The real cause is a **segmentation boundary that lands ~90 s
too early**: the train→walk boundary puts the train's final *overground*
deceleration into the alighting station (fixes at vehicle speed) inside
the `walking` episode. Drawn raw, those fast fixes trace the rail line —
a green "walking" line at tens of km/h straight down the track. The
genuine walk only begins once speed drops to a few km/h, at the station,
off the rails.

The fix is to drop, from a raw episode's geometry, fixes whose speed
exceeds the **physical ceiling for that episode's mode** — for
`walking`, the 12 km/h ceiling that is already coded as a hard limit in
this system: `V_WALK_MAX_KMH = 12` (`Verified/Hsmm/`, the HSMM
emission constraint) and `MAX_SPEED_FOR_MODE.walking = 12`
(`ModeBiometrics.lean`, the mode-flip gate). `probabilistic-principles.md`
constraint C2 is the formal statement of that already-coded fact. A
60 km/h fix in a walking episode is not slow GPS — it is a
neighbouring fast mode bleeding across the boundary, and it is *not
walking* by the same physics the classifier uses. This is the display
analogue of C2: the geometry layer will not *draw* as walking what
cannot *be* walking.

This is principled, not a magic threshold: the ceilings are the existing
per-mode physical limits (walking ≤12, cycling ≤~40, …), the same
constants the classifier's walking veto uses. It needs **no** station
coordinate, **no** enrichment plumbing, **no** fixture re-capture — it
reads `speed_kmh`, already on every `FilteredPoint`. And it is honest:
the dropped fixes were never the walk; the kept fixes are the real,
slow, on-foot portion. The geometric `rejectSpikes` (detour-ratio)
stays — it catches teleports; the speed filter catches smooth-but-too-
fast boundary bleed that `rejectSpikes` misses precisely because the
bleed is smooth and monotonic along the track.

The train side is unaffected and already correct: the train segment
keeps its 27 real fixes (or its `snappedPath` when the route is cached),
so the ride itself still renders — only the impossible-for-walking tail
stops being mis-coloured green.

### Pavement-matched walks (`walkMatchedPath`)

On a house-lined residential street the raw GPS sits ~10–30 m off the pavement,
clipping the houses. `lean/Verified/Geo/WalkAnnotate.lean` map-matches the walk
onto the OSM **walkable** network (footway / path / pedestrian / residential…)
the same way `RoadMatchAnnotate.lean` matches driving onto roads — both are
thin profiles over the
shared Newson-Krumm core `Verified/Geo/Match.lean`. The walk profile drops the road
turn-prior (`wayContinuityNats: 0` — walkers change ways at every crossing),
tightens the candidate radius (walk GPS is closer to truth) and the length bail
(a 2× detour is a blunder), and widens the gap-bridge (the pedestrian network is
more fragmented). `WalkAnnotate.lean` runs it per walk and attaches
`walkMatchedPath` only when the display gate (`matchImprovesDisplay`, judged on
the drawn chords vs the walkable surface) confirms it both follows the pavement
better than the raw line AND stays faithful to the fixes. `episode-geometry`
prefers it (`kind:"matched"`), falling back to the raw track when the matcher
bails (off-network, or a graph too fragmented to route — the honest `null`).

Two consequences of the matched path worth stating explicitly:

- **A matched walk silently sheds unwalkable fixes.** When a mis-placed
  segment boundary leaves vehicle-paced fixes at a walk's head (see the
  boundary-recurrence note under Grounding), the matcher cannot route them
  on the walkable network and the matched line simply starts at the first
  on-foot fix. That is honest in itself — but it widens the gap the
  frontend bridge then spans (below, #349), and the walk's *duration* and
  step budget still include the shed ride.
- **Graph gaps draw corner-cuts.** Where the pedestrian network is missing
  an edge that exists on the ground (classically a station-forecourt /
  parade passage), the matched line connects the surrounding corridors
  straight through the block — short in-building runs of metres to tens of
  metres (#305 characterised the class; #350 tracks a live station-parade
  case). The referee's `bldg` column measures it per leg. Such an edge is
  unbacked and draws dashed (below).
Measured (`score-walk-match`, off-walkable p90) across the golden corpus: 37
walks improved (e.g. 55 m → 3 m), 0 regressed. This is the pedestrian slice of
map-constrained positioning, shipped as a display layer.

### Reconstructed walks (`walkSmoothedPath`, behind `WALK_RECON`)

A second, evidence-fused walk drawer exists alongside the matcher:
`reconstructWalk` (`WalkSmooth.lean`) computes the walk as the MAP
estimate of one robust energy — redescending Geman–McClure GPS emission
under a deterministic graduated-non-convexity anneal, accuracy as a weak
clamped prior, L2 smoothness, soft walkable attraction, building clearance
field. `WalkAnnotate.lean` swaps it in for a leg **only when the
reconstruction is ≥25 % and ≥150 m shorter** than the matched/raw line —
the signature of a dissolved phantom (an isolated out-and-back spur, or a
coherent reacquire smear collapsed by the independent-evidence factors:
step budget + endpoint anchors) — **and, where the leg's steps are known,
nearer than that line to the distance they walked** (steps × stride). Shorter
alone is also what smoothing a real wander looks like: on the corpus the
matched or raw line agreed with the pedometer to about a tenth on the legs
where the reconstruction drew half to three quarters of it. The segment then carries
`walkSmoothedPath` and `episode-geometry` prefers it as `kind:"smoothed"`,
above `walkMatchedPath`.

The reconstruction has the walk's shape but one vertex a fix, so its edges cut
every bend between them and most of such a line was off the map. Where the
swap fires, the matcher is therefore run once more over the reconstruction's
own vertices, and its line ships as `matched` when it passes the display gate
as a match of them, is shorter than the line the swap threw out and no farther
from the steps. A line shaped this way carries the reconstruction's moments,
not the track's, so the pedometer's bound over uncovered stretches is not asked
of it; its length already answered to the steps. The swap is **on by default**, and ⚠ **THERE IS NO
OFF-SWITCH ANY MORE** — `WALK_RECON=0` was a TypeScript env read that did not
survive the port. Only `WALK_RECON_DEBUG` tracing remains, and `WalkSmooth.lean`
lists the env read itself among the parts deliberately left as shell. If the
reconstructor ever draws badly in production, the mitigation this sentence used
to promise does not exist. Both ways the reconstruction is invoked —
primary draw and conditional swap — are fed the same collapsed fix set
(`rejectSpikes` + `holdImplausibleSpeed`); feeding the swap un-collapsed
fixes let dense indoor jitter reach the solver as consistent evidence and
drew over-budget legs. History and measurements in
`../proposals/geometry-roadmap.md`.

### Backed by the map or the track (`walkUnbacked`)

A stretch of a drawn walk is **backed** when it runs within the corrector's way
tolerance of a mapped walkable way, or a sharp fix lies within reach of it
(`Verified/Geo/WalkBacked.lean`; the constants are there). A stretch that is
neither is the drawing's own: no building check sees it where the map holds no
footprint, and a check of vertices cannot see an edge.

Two things are done about it, both after every accept and reject decision of
the walk pass, so neither feeds one:

- **`backEdges`**, on a matched line: an unbacked edge between two vertices
  that are both on the map is replaced by the shortest walkable route between
  them, when that route is at most a corner longer than the edge and keeps the
  leg within its step budget. The edge was a clean-up pass joining two route
  vertices straight across a block (the spur remover drops a spur's return
  vertex with the spur). A longer route is a choice among paths the track did
  not see, and is not made. A raw line is not repaired: repaired, it would ship
  as matched and take the vetoed route's road names (`DayChain.stateSeg`).
- **`unbackedSpans`**: the time spans over which the line that ships is still
  unbacked — a run of unbacked samples longer than the way tolerance, judged
  across edges so a dense line is held to what a sparse one is. They ride the
  segment (`walkUnbacked`), `buildEpisodes` marks the points (`markUnbacked`),
  and the map draws those edges dashed. A leg drawn from its fixes reads its
  spans off the held fixes, since it ships no line.

A mapped way does not back a stretch he cannot have walked: where the track
does not cover the line (no fix of any accuracy within the matcher's corridor)
for longer than the steps of that time allow — every minute row the stretch
touches, whole, at the stride and slack of the leg's budget — the stretch is
unbacked too (`unwalkedEdges`). That is a ride served inside a walk, or a route
the matcher drew where the fixes were not; a gap the steps do cover stays
solid, as a sparse track's route does. Where the leg's steps are unknown (the
watch has not synced through it) the bound is not asked.

A leg the walk pass never reaches (too few fixes under the walking cap, or no
ways for its ground) has no spans: nothing was measured, and it draws solid.

The walk gate floors the dashed length per walk (`inferredM`), so a change that
leaves more of a walk unbacked is seen. `tests/golden/fits/instruments/walk/
unbacked.py` measures the same definition independently of the fold and reports
what is unbacked yet solid.

### Walls: no solid line through a building he was not in (`walkWalls`)

A walk's line may run through a building only when a stay at either end of the
walk lies inside it (the `WalkEvidence` anchors: a stay's centroid, a station's
track end) or a mapped walkable way enters it (a concourse, an arcade). Every
other outline the leg's buildings read returned is a **wall**
(`Verified/Geo/WalkWalls.lean`). Fixes during the walk are not evidence: along
a pavement they land inside the buildings beside it (corpus 12-19: 3–6 m from
the street line typically, one in ten 10–45 m, whatever accuracy the phone
reports).

The walls are computed per leg from the whole buildings disc and ride the
segment, unserialised. `resolveEpisode` ends every walking episode with
`guardWalls`: an edge that enters a wall (touches one of its sides, or an end
lies inside, exact on the 1e-7° grid) is marked `inferred` and `walled`, and
the map draws it dashed with its own reason. **`resolveEpisode_walls` proves**
that every edge of a walking episode not marked `inferred` enters no wall of
the legs the state covers. The proof is about the outlines OSM holds: a
building with no outline, or a leg whose buildings read was declined, has no
walls.

The display gate's building ground also counts the metres the guard would dash
(`wallDashedM`, on the raw line and on the route as drawn): its own measure
excuses a clip within the way tolerance of a pavement, so a raw line through
roadside buildings read as needing no match. Corpus 12-19: 312 walks matched
for 291, 1.1 km fewer dashed metres, stalling +0.2 km over 20 walks.

The guard runs on whatever line ships and moves no vertex. The drawing itself
still judges buildings by its own sampled rule (inside a footprint and more
than the way tolerance from every way), which is finer than walls inside the
drawing's decisions: handing the walls to the matcher, corrector and display
gate instead lost 2.1 km of on-path drawing on the corpus (12-19).

### Bounding the `unknown` connector

An `unknown` (no-GPS) state between two anchors gets a `tentative`
connector — but a long gap (an unclassified cross-town hop) would
otherwise draw a straight dashed line kilometres across a city, which
still *implies a route*. So the connector is endpoints-only beyond a
capped distance: draw the two anchor markers and no line between them.
The cap is a display constant (like `rejectSpikes`'s existing 500 m
spike bar), documented at its definition — not a classifier threshold.
If **either** endpoint is unresolvable (an interior all-`unknown` run on
a sparse day, with no anchored neighbour on one side), the episode is
empty — draw nothing, as in the inferred-day fallback below.

### Inferred empty-days carry no coordinate

`DayState` has no lat/lon, and an inferred empty-day stay
(`buildInferredStayState`) keeps only the place *name* — the resolved
centroid is dropped. So `buildEpisodes` cannot anchor geometry for a
no-GPS inferred day; it emits an empty episode and the map draws nothing
(unchanged from today). Carrying the inferred centroid forward is a
later, optional refinement.

## Where it runs, and the frontend/backend split

The expensive structural geometry (rail snapping; future road
map-matching) is already precomputed offline and cached (`rail-snap.md`)
and reaches the pipeline as `snappedPath` on the segments.
`buildEpisodes` does only the **cheap per-episode assembly** — the
state→segment join, fix bucketing, spike rejection, the per-mode
speed-plausibility filter, centroid, the `unknown` cap, and `kind`.

It is computed **inside `computeVelocityFromInputs`**, which is the
closure that the route memoises: `routes/velocity.rs` seats the computed day
in `velocity_cache.rs` (5-min per-pod TTL, the policy in
`Verified/VelocityCache.lean`). So the whole
`VelocityResult` including `episodes` is cached as one unit, and
`buildEpisodes` runs once per cache miss — no separate geometry cache.

The split must be explicit, so geometry logic lives in exactly one place
(per `overview.md`'s maximal-normalisation rule):

| Concern | Owner |
|---|---|
| state→segment join, fix bucketing, spike rejection, per-mode speed filter, centroid, `unknown` cap, `kind` | **backend** `buildEpisodes` |
| Leaflet polyline/marker construction; colour per `mode`; dash per `kind`; grouping episodes into consecutive same-mode/same-kind polyline *runs* and bridging run boundaries for visual continuity; view-fit; live-fix marker + connector | **frontend** `map.component` |

`rejectSpikes` and the stationary-centroid computation **move** from
`map.component` to `buildEpisodes` — they are *deleted* from the
frontend, not duplicated. The map's stay-marker block, which currently
re-buckets points to recompute a centroid, instead reads the `anchor`
episode's single point. The frontend keeps no *point-geometry* logic
(no bucketing, spikes, or centroids); it does keep the run-grouping and
cross-run continuity, which are Leaflet-shaped concerns operating over
the resolved `EpisodeGeometry[]` (now bridging adjacent episodes'
endpoints rather than reaching back into a `DisplayPoint` array).

**Known honesty gap in the bridge (#349).** The continuity bridge is
drawn as part of the *following* episode's polyline, in that episode's
mode colour and solid style. When adjacent geometries genuinely abut,
the bridge is invisible. But when they don't — a segment boundary
placed kilometres early, or a matched walk that shed an unwalkable
head — the bridge becomes a long, confident, solid line that renders
exactly the artifact this design exists to remove (a train tail
re-appearing as a "walk" straight down the rail corridor), *without any
episode's `points` containing a single bad coordinate*. The backend
geometry is honest; the join is not. The fix direction tracked in #349:
style a bridge beyond a short cap as tentative, or emit long joins as
explicit `tentative` episodes backend-side so provenance stays visible.

## Invariants (enforced, not hoped)

1. **Narrative-freeze.** `segmentsToDayStates` output is byte-identical
   before and after any geometry work. Already guarded: the corpus gate (`rust/backend/tests/corpus_gate.rs`)
   diffs `normalizeStates(states)` against a frozen baseline, and
   `normalizeStates` reads only state fields, never geometry — so
   geometry work *cannot* perturb the baseline. Geometry is downstream of
   classification and never feeds back.
2. **No fabrication.** A geometry of `kind: snapped`/`matched` must be
   backed by real structure (a cached route, a resolved station). When
   the backing is missing the episode resolves to `tentative` or empty,
   never a confident-looking guess. Inside a walk the same holds per edge:
   one backed by neither a mapped way nor a sharp fix is marked `inferred`,
   and so is one that enters a wall (proved: `resolveEpisode_walls`).
3. **No mis-attributed trace.** No episode draws geometry that belongs to
   a different mode — the speed filter is the walk-side enforcement (a
   60 km/h fix is never drawn as walking). On the train side, a cached
   route renders `snapped`; an un-snapped ride renders `raw` from the
   leg's *own* real fixes (an uncached overground ride still has GPS —
   grounding), and a fully GPS-dark leg draws nothing rather than a guess.
   Phase 2 makes cached coverage a guarantee so confident rides reliably
   snap; until then the raw-own-fixes fallback is honest, not a zigzag of
   someone else's trace. *Scope caveat:* the speed filter guards
   `raw`-kind geometry only — `matched`/`smoothed` walks never contain the
   fast fixes (the matcher sheds them) — so the invariant holds for every
   episode's `points`, but the frontend bridge between episodes can still
   mis-attribute a span (#349, above).
4. **Determinism.** `buildEpisodes` is a pure function of its inputs, so
   replaying a golden fixture reproduces its geometry exactly. *Note:*
   adding *golden geometry baselines* is not free — the corpus gate (`rust/backend/tests/corpus_gate.rs`)
   today diffs only `expected.velocity` states; a geometry baseline needs
   the fixture schema and the diff extended. Phase 1 instead asserts
   geometry **properties** in a unit / real-data test (below); the full
   golden-geometry baseline is deferred.

## Grounding (captured-fixture replay)

The fix mechanism was chosen by **replaying a captured day's fixture
zero-DB** (the golden input closure) and reading the actual segments,
points, and speeds — not by theory. Two attractive theories were both
disproved by the data:

- *"Resurfacing GPS scatter on the rails."* No — the fixes are smooth and
  monotonic along the track, not scattered.
- *"A `pointCount:0` reconstructed leg with no usable fix."* No — the
  train leg has dozens of real overground fixes, `snapped=-` (route
  uncached, but the GPS is present); its last fix sits at the alighting
  station.

The shape of the data (abstract):

```
seg train       … overground fixes, route uncached (no snappedPath)
   walking       spd ~60 km/h  ┐ these "walking" fixes are the train
   walking       spd ~50 km/h  │ decelerating into the alighting station
   walking       spd ~16 km/h  ┘ — not walking
   walking       spd ~1 km/h   ← the genuine walk starts here
   walking       spd 0–8 km/h  ← real on-foot walk to the next stay
seg stationary   the arrival stay
```

The `walking` episode's first few fixes are tens of km/h — impossible for
walking. The boundary lands ~90 s early, so the walk absorbs the train's
fast tail and draws it along the rail line. The speed-plausibility filter
drops every fix over the 12 km/h walking ceiling; what remains is the
real walk at the station, off the track.

### The boundary class recurs at kilometre scale (#348)

A later captured day reproduced the same class, bigger: a ride whose
final overground run is *dense* good-GPS fixes was cut minutes early —
the train leg ends while the fixes are still at ~60 km/h — and the
stranded tail (kilometres, not ~90 s) landed in the following walk.
Replay showed why every layer of defence declined it, each locally
reasonable:

1. **`Verified/Geo/Segments.lean` scores fixed 5-minute windows by *median* speed.** A
   window straddling the alight holds ~1.5 min of ride and ~3.5 min of
   genuine walk; the median is walking pace, so the whole window scores
   `walking` (a vehicle-paced `maxSpeed` only dampens the score — it is
   not a veto). Any fast tail shorter than about half a window is
   invisible to segmentation by construction.
2. **`splitWalksOnVehicleLeg` correctly refuses.** Its alighting-bleed
   guard recognises a fast head butting against a preceding train as
   *that train's* boundary bleeding in, not a separate ride — carving it
   into a phantom drive would be worse. It defers to the rail passes.
3. **`anchorTrainAlightToWalkedStation` assumed a sparse blackout hop.**
   Its settle scan looked for the last single inter-fix step that is both
   long and fast; on a dense fast run every step is fast but each is
   *individually* just around the distance floor, so the last qualifying
   step landed mid-track where there is no station, and the pass bailed
   silently. Fixed (#348): the settle is defined on the *run* — the net
   displacement of contiguous vehicle-paced steps — so one blackout jump
   and a dense deceleration both qualify. Two guards came out of the
   corpus replay: (a) a settled station **equal to the leg's current
   alight label** still extends the boundary (the label is often right
   while the cut is early — "same name" is not "nothing to do"), and
   (b) that same-station extension demands **≥2 consecutive fast steps**:
   a single fast step landing at the labelled alight is the stuck-GPS
   signature (the rider already walks while stale fixes teleport to catch
   up), and extending on it eats a confirmed walk's head. The rename case
   keeps working on single hops — it is anchored by the topology of a
   different station the walk demonstrably reached.

Display-side, the matched walk sheds the unwalkable tail, so no episode
*draws* it — the visible artifact is the frontend bridge spanning the
gap (#349). The depiction fix alone was not sufficient here: the
timeline still reported the ride minutes as walking, and the leg's step
budget was contaminated — hence the boundary fix above.

**The invariant that makes this class countable.** The failure taught a
structural lesson: the cascade has no global physical check on its
output — every kinematic rule lived inside individual passes as scores
or gates, and the seams between passes leak. `worldline-feasibility`
now carries an `impossible-mode-kinematics` invariant (a walking leg
whose fixes sustain a ≥2-step vehicle-paced run over an inter-station
net distance is not walking, whatever produced it), checked in two
places: the golden gate ratchets the standing per-day counts against
`tests/golden/feasibility-baseline.json` (only-shrink, like the journey
floor; the rail invariants stay hard-zero), and `computeVelocityFrom
Inputs` logs `INFEASIBLE` lines for every *served* day — so a leak on
any ordinary day becomes a logged, countable defect instead of a
confident line on the map.

**The class is symmetric — the boarding side (#329/#354).** A ride's
*head* stranded in the preceding segment produces the mirror failures,
and it enters through segment *classification*, not geometry. Two entry
passes were measured manufacturing multi-hour phantom "walks" out of an
office afternoon whose tail held the departure:

- `mergeAdjacentStays`' multipath-phantom bridge swallowed a real
  stepping errand (browse-heavy, so median fix speed reads sub-walking),
  and `correctStationaryWalkThrough` then flipped the polluted merged
  stay wholesale — fixed by a cadence guard on the bridge and a 45-min
  ceiling on the walk-through flip (a walk-through is minutes-scale;
  carving long stays belongs to the split passes).
- `stationaryCoherence` flipped a dwell whose tail held the next ride's
  tunnel-reacquire fixes: the first→last displacement was the ride's,
  not the dwell's — fixed by judging the *pedestrian core* (the largest
  vehicle-step-free fix run; edge-trimming fails because trains dwell at
  platforms, so ride tails read fast/slow/fast) and suppressing the flip
  only for dwell-scale windows whose core pace is below locomotion.
  **Short "stationary" fragments spanning a teleport must keep
  flipping** — the rail absorbers rely on it; suppressing them broke
  reconstructed journeys and moved an alight to the wrong station.

Full rationale and constants live on the pass doc-comments
(`SegmentMerge.lean`, `BiometricLabels.lean`, `Verified/Geo/Segments.lean`). The residual —
the ride's true head (the pre-boarding fixes) staying inside the stay,
so the ride started late and the station walk never drew — is claimed
by `claimRideHeadFromStay` (`StaySplit.lean`, #355): a stay followed by
a train leg is scanned for a departing pedestrian march (the shed
pass's four-signal bar, judged over the march only — the platform wait
would dilute a whole-tail cadence mean), an optional standing wait, and
vehicle-paced reacquire steps that never return to the dwell. The stay
is cut back to the march's departure fix, the march surfaces as a new
walking leg, and the train extends back over the wait + reacquire
fixes. One estimator subtlety earned its own fix: the dwell mass must
be the TIME-weighted median of the stay's fixes — indoor GPS is sparse
(a multi-hour dwell can be four fixes and a two-hour gap) while the
departing tail is dense, so a plain per-fix median lands in the tail
and every distance-from-dwell gate then measures from the wrong place.

**The symmetric invariant + its repair (#356).** The invariant above
only catches ride fixes stranded in a *walking* leg. The mirror — the
user's walk stranded inside a *train* leg — draws as a "train" at
walking pace down a street (raw geometry) or silently omits the walk
(snapped geometry, which draws the inferred corridor and nothing else).
`worldline-feasibility` now also asserts on train legs: a run of fixes
at pedestrian pace (≤9 km/h per step) sustaining ≥90 s and ≥120 m NET
**while the wearer steps at walking cadence (≥60 steps/min)** is not
riding, whatever produced it. All four signals must agree: a seated
signal-crawl has no cadence, a platform dwell has no net distance, a
brief slow patch has no duration; without step data the invariant does
not assert. First measured sweep found six such legs on 29 days — three
tails (the stolen arrival walk), one head behind a reacquire blip, two
mid-leg (hidden interchanges / over-claimed rides).

The repair, `shedVehiclePedestrianEdges` (`StaySplit.lean`, the mirror
of `reassignVehicleArrivalWalk`): when the qualifying run sits at a
train leg's *edge* and an adjacent **walking** segment exists to
receive it, move the boundary — the ride keeps the fix it arrived on /
departs from, the walk is rebuilt from its own extended fixes and
re-enriched. Deliberately narrow: it never invents a segment (no
adjacent walk → the invariant keeps counting) and never consumes the
ride (the run must terminate at a vehicle-paced step and leave ≥2 min
of leg). The stay-buried head — no adjacent walk because the whole
departure is inside the preceding stay — is the one case where a
segment IS invented: `claimRideHeadFromStay` (#355, above). Mid-leg
runs remain counted ceiling debt (the 07-07 Met leg carries one:
a 320 m stepping run mid-ride — a hidden interchange or over-claimed
ride the anchors cannot see).

**The test is cache-independent and needs no station coordinate** — it
reads only `speed_kmh`, which is on every fix:

- Assert the affected `walking` episode's geometry contains **no point
  whose source fix exceeds 12 km/h**, and that it retains the genuine
  slow walk near the following stay's centroid.
- Run it with the fixture's `railRouteCache` **as captured** and
  **emptied** — the decision layer (states, episode windows/kinds, the
  filter's raw-arm output) is identical, since neither classification
  nor the speed filter consults `snappedPath`. The *smoothed* line may
  legitimately shift a few metres: `reconstructWalk`'s endpoint anchors
  deliberately pin walk ends to snapped-rail terminals, so byte-identity
  is asserted only where the cache is genuinely out of scope.

## Phased plan

The architecture is the commitment; the resolvers fill in incrementally,
each justified by a real day that looks wrong.

- **Phase 1 — unify + speed-plausibility filter (the motivating fix).**
  Introduce `EpisodeGeometry` + `buildEpisodes` (state→segment join,
  per-mode speed filter, capped `unknown` connector); compute `episodes`
  inside `computeVelocityFromInputs`; ship it on `VelocityResult`; move
  the map to render `episodes`, deleting `rejectSpikes`/centroid from the
  frontend; style by `kind`; surface an episode summary in `analyze-day`
  (CLI mirrors UI). Tests: `buildEpisodes` units + a cache-independent
  speed-filter assertion over a captured fixture. Narrative-freeze
  guarded by the existing golden harness. No coordinate plumbing, no
  fixture re-capture.
- **Phase 2 — honest train gaps + structural coverage.** Make rail-route
  coverage a guarantee keyed on structural identity
  `(board_id, alight_id, line_id)` rather than the label string, so an
  un-snapped confident ride reliably snaps once cached. (An un-snapped
  ride still renders from its own real fixes meanwhile — see the table.)
- **Phase 3 — road map-matching (only when a real day demands it).** Add
  a `matched` strategy for drive/bus, and for *poor-GPS* walks, computed
  offline and cached like rail. Good-GPS walks stay `raw` — the raw trace
  is the truth.

## Notes and exposure

- **Share-token view.** The public share viewer calls the same
  `/api/velocity`, so `episodes` geometry (home/venue coordinates) ships
  to share recipients — the same privacy surface as the `points` and
  `snappedPath` already exposed, no *new* leak, but noted.

## Rejected alternatives

- **Snap everything to the network.** Map-matching a good-GPS walk to a
  footpath moves it off the truth. Snapping is earned per episode by the
  principle above, not applied blanket.
- **Fix the map renderer in place.** Patching `map.component` to hide
  blips without unifying the model leaves two sources of truth that will
  drift again. The win is the shared model, not the patch.
- **Re-classify: move the train→walk boundary later.** *(Superseded in
  part — a day now needs it; see "The boundary class recurs" under
  Grounding and #348.)* The original reasoning stands for the ~90 s
  case: the display fix required no classification change and the
  narrative read fine. But the kilometre-scale recurrence shows the
  depiction-only defence has a ceiling — when the stranded tail is
  minutes long, the narrative itself is wrong and the boundary must
  move. The division of labour is unchanged: geometry stays downstream
  and never re-decides classification; the boundary fix is a
  classification pass change (#348), not a geometry feedback loop.
- **Anchor a station-egress connector on the alight station coordinate.**
  Designed, then dropped once the data showed the cause was mis-segmented
  *fast train fixes*, not GPS scatter — so there is nothing to connect
  around. It also rested on a coordinate that `NearbyStation` does not
  carry (dropped at the `nearbyStations` query), which would have forced
  enrichment-chain plumbing and a `FIXTURE_FORMAT_VERSION` re-capture for
  no benefit. The speed filter needs none of that.
- **A continuous `confidence` field for styling.** Rejected: the only
  upstream confidence is classification confidence, which is not geometry
  trust. `kind` encodes geometry provenance honestly.
- **Feed a cleaned map back into classification.** Map-matching upstream
  of the classifier can erase the GPS-vs-network mismatch the classifier
  uses as signal. Geometry is strictly downstream: we depict the
  decision, we never let depiction re-decide.

## Where these things live now

⚠ **THE `src/**.ts` PATHS ABOVE ARE HISTORICAL** — see the note at the top. This
is the map from those names to the code that does the work today, BY SYMBOL: a
symbol survives a move, a line number does not (#919, #1205).

| the document says | today |
| --- | --- |
| `src/geo/episode-geometry.ts` — `buildEpisodes` | `lean/Verified/Geo/EpisodeGeometry.lean` — `buildEpisodes` |
| `src/geo/pedestrian-match.ts` — the walk profile | `lean/Verified/Geo/WalkAnnotate.lean` — `annotateWalkMatches` (the pass). The matcher is injected as `Env.matcher` and supplied by `lean/Verified/Geo/WalkMatchAdapt.lean` |
| `src/geo/road-match.ts` — the driving profile | `lean/Verified/Geo/RoadMatchAnnotate.lean`, matcher from `RoadMatchAdapt.lean` — the same shape as the walk side |
| `Verified/Geo/Match.lean` — the shared Newson-Krumm core | `lean/Verified/Geo/Match.lean`, Viterbi pass in `MatchViterbi.lean` |
| `src/routes/velocity-cache.ts` — `getVelocityCached` | `rust/backend/src/velocity_cache.rs`, keyed `(user, date, tz, walkMatch)` |
| `src/hmm/tube-journey-assembler.ts` — `TubeJourney` | ⚠ **NO SUCCESSOR — the name and the concept are both gone.** Nothing in the tree spells `TubeJourney`. The paragraph above cites it only to say what `EpisodeGeometry` is NOT, and that contrast still holds against today's nearest thing, `lean/Verified/Geo/RailJourney.lean` — `assembleRailJourney`. Do not read it as a live module |
