import Verified.Geo.SegmentMerge
import Verified.Geo.RailRuns
import Verified.Geo.TubeHop
import Verified.Geo.LineStoppingPattern
import Verified.Geo.RailAbsorbers
/-!
# Labelling an unnamed train

`labelUnnamedTrains` gives each train segment without a route its own
`board → alight · line` label (the decoder already drew the changes, so nothing
merges). `resolveRideLabel` works through two injected lookups, stations and
lines at a coordinate, recorded in a read trace (`TraceM`) and not memoised:
the stay before a ride is asked only where no station is at the boarding fix,
the mid-ride vote reads every fix between board and alight, and the line retry
reads the boarding node then each alight candidate's until one shares a line. The
leaves are `Verified.Geo.RailRuns`'.

Every decision is exact except the float distance comparisons. UNPROVEN.
-/

namespace Verified.Geo.RailRunAnnotate

open Verified.Geo.RailRuns (Fix expandTubeLineNames findRunBoardingFix findRunAlightFix besideRide)
open Verified.Geo.TubeHop (NearbyStation pickBestStation rankStations stationTier isTrackName)
open Verified.Geo.LineStoppingPattern (RailStopRelation pickLineByStoppingPattern intermediateStopCount
  oneService sameStationName)
open Verified.Geo.RailAbsorbers (parseRailWayName)

/-! ## Shapes -/

/-- The pipeline's segment record. -/
abbrev Seg := Verified.Geo.SegmentMerge.Seg

/-- One OSM read, in the order it was issued. -/
inductive Read where
  | stations (lat lon : Float)
  | lines (lat lon : Float)
  deriving Inhabited, BEq, Repr

/-- The two lookups the caller supplies. In production both are DB queries;
here they are functions of a coordinate. -/
structure Env where
  stationsLookup : Float → Float → Array NearbyStation
  linesLookup : Float → Float → Array String

abbrev TraceM := StateM (Array Read)

def fetchStations (env : Env) (lat lon : Float) : TraceM (Array NearbyStation) := do
  modify (·.push (.stations lat lon))
  return env.stationsLookup lat lon

def fetchLines (env : Env) (lat lon : Float) : TraceM (Array String) := do
  modify (·.push (.lines lat lon))
  return env.linesLookup lat lon

/-! ## Constants -/

/-- Search radius (m) for the endpoint station lookup, read by the shell that
builds it: an overground station's first post-train fix is often 200-300 m off,
the rider having already walked off the platform. -/
def RAIL_RUN_STATION_RADIUS_M : Float := 400

/-! ## Segment-window helpers -/

/-- The fixes in a segment's window, upper bound exclusive: segments lie back to
back, so the boundary fix is the next segment's first. Including it resolved
the boarding to wherever the train was passing. -/
def samplesInWindowExclusiveEnd (points : Array Fix) (s : Seg) : Array Fix :=
  points.filter fun p => p.ts ≥ s.startTs && p.ts < s.endTs

/-! ## Line-name handling -/

/-- Append preserving first-seen order and dropping repeats: every line
collection here is an insertion-ordered set. -/
private def pushUnique (xs : Array String) (x : String) : Array String :=
  if xs.contains x then xs else xs.push x

/-- A raw `linesAtPoint` result as a directionless line set: OSM tags each
direction as its own relation ("Jubilee Line Eastbound"). A track is no line. -/
def canonicalLines (lines : Array String) : Array String :=
  (lines.filter (!isTrackName ·)).foldl (fun acc l => (expandTubeLineNames l).foldl pushUnique acc) #[]

/-- Intersect, keeping the first collection's order — `[...a].filter(l => b.has(l))`. -/
private def intersect (a b : Array String) : Array String := a.filter b.contains

/-- A station's own node coordinates, when the adapter supplied them. Recordings
made before `NearbyStation.lat/lon` existed have none, and the retry that wants
them degrades to the query point rather than inventing one. -/
def stationCoord (s : Option NearbyStation) : Option (Float × Float) :=
  match s with
  | none => none
  | some st => match st.lat, st.lon with
    | some la, some lo => some (la, lo)
    | _, _ => none

/-- The alight stations a site offers, best first: `pickBestStation`'s pick,
then the other station nodes in its order. Platforms and entrances are dropped:
the sweep tests corridor membership at a coordinate, and a terminus's dozen
platform nodes lie tens of metres off its station node. -/
def alightCandidates (stations : Array NearbyStation) (chosen : NearbyStation) :
    Array NearbyStation :=
  (rankStations stations).foldl (init := #[chosen]) fun out s =>
    if stationTier s ≥ 2 then out
    else if out.any (·.name == s.name) then out
    else out.push s

/-- Whether a station is a railway's, or a metro's or tram's; `none` where the map does
not say. -/
def ofRailway (s : NearbyStation) : Option Bool :=
  if s.subtype == "rail" || s.subtype == "halt" then some true
  else if s.subtype == "subway" || s.subtype == "light_rail" || s.subtype == "tram" then some false
  else none

/-- The pairs of stations a ride may be between, `starts` and `ends` best first: the
nearest the front first. -/
def pairsOf (starts ends : Array NearbyStation) : List (NearbyStation × NearbyStation) :=
  let pairs := starts.toList.zipIdx.flatMap fun (b, i) => ends.toList.zipIdx.map fun (a, k) => (i + k, b, a)
  ((pairs.filter fun (_, b, a) => b.name != a.name).mergeSort fun x y => x.1 ≤ y.1).map (·.2)

/-- Whether both are of one kind, as far as the map says: no intercity leaves from a tram stop. -/
def oneKind (b a : NearbyStation) : Bool := match ofRailway b, ofRailway a with
  | some x, some y => x == y
  | _, _ => true

/-! ## `lineUnderTheTrack` -/

/-- Which candidate line does the ride's own track run along? Lines serving
both endpoints are indistinguishable there, but diverge between interchanges,
so one surfaced mid-ride fix usually decides. Votes via `linesAtPoint`, and only
a clean winner counts; otherwise `none` and a bare station pair, since a missing
line is honest and a guessed one is not. Every mid fix is read, for the trace
guards. -/
def lineUnderTheTrack (env : Env) (candidates : Array String) (points : Array Fix)
    (boardTs alightTs : Int) : TraceM (Option String) := do
  -- Strictly between the board and alight fixes: those sit at interchanges and
  -- carry every candidate, and the run's own end can fall on the one surfaced
  -- mid-ride fix.
  let mid := points.filter fun p => p.ts > boardTs && p.ts < alightTs
  if mid.isEmpty then return none
  let mut votes : Array (String × Nat) := candidates.map (·, 0)
  for p in mid do
    let here := canonicalLines (← fetchLines env p.lat p.lon)
    let supported := candidates.filter here.contains
    -- Only discriminating fixes vote: naming every candidate is shared track,
    -- naming none is off-corridor or unmirrored.
    if supported.isEmpty || supported.size == candidates.size then continue
    votes := votes.map fun (c, n) => if supported.contains c then (c, n + 1) else (c, n)
  -- Descending by votes, stable, so ties keep candidate order.
  let ranked := (votes.toList.mergeSort fun a b => b.2 ≤ a.2).toArray
  match ranked[0]? with
  | none => return none
  | some top =>
    if top.2 == 0 then return none                                -- nothing discriminating
    else if (match ranked[1]? with | some r1 => decide (r1.2 > 0) | none => false) then return none -- the track backs more than one
    else return some top.1

/-! ## `resolveRideLabel` -/

/-- The station of the stay he boarded from, and the stay's last fix: walks back
from the ride through stays and walks only, so the previous journey's destination
is never claimed. -/
private def stayStation (env : Env) (segments : Array Seg) (points : Array Fix) :
    Nat → TraceM (Option (NearbyStation × Fix))
  | 0 => return none
  | i + 1 => do
    let some s := segments[i]? | return none
    if s.mode == "walking" then stayStation env segments points i else
    if s.mode != "stationary" then return none else
    let some last := (samplesInWindowExclusiveEnd points s).back? | return none
    return (pickBestStation (← fetchStations env last.lat last.lon)).map (·, last)

/-- The station he waited at right before the ride, where the decoder names one:
walks between are passed over, as in `stayStation`. -/
private def waitedAt (segments : Array Seg) : Nat → Option String
  | 0 => none
  | i + 1 => do
    let s ← segments[i]?
    if s.mode == "walking" then waitedAt segments i
    else if s.mode == "stationary" && s.placeSource.any (·.rule == "station") then s.place else none

/-- The line suffix for a resolved pair, or the bare pair: the endpoints' line
sets, then the ride's track, then its stopping pattern, each only when the
previous could not decide. -/
private def suffixFor (env : Env) (base : String) (candidates : Array String)
    (points : Array Fix) (boardTs alightTs : Int)
    (board alight : String) (railStops : Array RailStopRelation) : TraceM String := do
  match ← lineUnderTheTrack env candidates points boardTs alightTs with
  | some ridden => return s!"{base} · {ridden}"
  | none =>
    -- The track could not separate them, so they share it (Metropolitan and
    -- Jubilee run on the same rails for kilometres); the speed profile says
    -- which stopping pattern the ride ran.
    let ride := points.map fun p =>
      ({ ts := p.ts, lat := p.lat, lon := p.lon, speedKmh := p.speedKmh, bearing := 0 } :
        Verified.Geo.LineStoppingPattern.FilteredPoint)
    match pickLineByStoppingPattern candidates board alight railStops ride boardTs alightTs with
    | some stopped => return s!"{base} · {stopped}"
    | none => return base

/-- Walk the alight candidates for a pair some line can realise: the first
sharing any line with the boarding station, so membership, not proximity,
decides. At a shared site the nearer node can be a terminus the ride's line does
not reach, which also erases the line and with it the check that would catch
the pair. A nearer candidate is overridden only by a reachable farther one;
otherwise the bare pair stands. -/
private def sweepAlight (env : Env) (startRetry : Array String) (endCanon : Array String)
    (startStation : String) (points : Array Fix) (boardTs alightTs : Int)
    (railStops : Array RailStopRelation) (fallback : String) :
    List NearbyStation → TraceM String
  | [] => return fallback
  | c :: rest =>
    if c.name == startStation then sweepAlight env startRetry endCanon startStation points
      boardTs alightTs railStops fallback rest
    else do
      let endRetry ← match stationCoord (some c) with
        | some (la, lo) => canonicalLines <$> fetchLines env la lo
        | none => pure endCanon
      let retry := intersect startRetry endRetry
      if retry.isEmpty then
        sweepAlight env startRetry endCanon startStation points boardTs alightTs railStops
          fallback rest
      else
        let pair := s!"{startStation} → {c.name}"
        if h1 : retry.size = 1 then
          have h0 : 0 < retry.size := by omega
          return s!"{pair} · {retry[0]}"
        else suffixFor env pair retry points boardTs alightTs startStation c.name railStops

/-- The station-pair (and optional line) label for the ride `segments[i]`, or
`none`. A line failure degrades to a bare pair; a station failure returns nothing. -/
def resolveRideLabel (env : Env) (segments : Array Seg) (i : Nat)
    (points : Array Fix) (railStops : Array RailStopRelation) : TraceM (Option String) := do
  let some ride := segments[i]? | return none
  let isRide := fun (s : Seg) => s.mode == "train"
  let before := ((segments.extract 0 i).filter isRide).back?
  let next := (segments.extract (i + 1) segments.size).find? isRide
  let slowBefore := findRunBoardingFix (match before with
    | some b => besideRide points b.endTs ride.startTs
    | none => points) ride.startTs
  let after := findRunAlightFix (match next with
    | some n => besideRide points (ride.endTs + 1) n.startTs
    | none => points) ride.endTs
  match slowBefore, after with
  | some slowBefore, some after => do
    let startStations ← fetchStations env slowBefore.lat slowBefore.lon
    -- No station at the last slow fix: the one the stay he boarded from is at.
    let (start, at_) ← match pickBestStation startStations with
      | some s => pure (some s, slowBefore)
      | none => (fun st? => (st?.map (·.1), (st?.map (·.2)).getD slowBefore)) <$> stayStation env segments points i
    let endStations ← fetchStations env after.lat after.lon
    -- A ride boarded at a tube node alights at one: at a shared site the
    -- mainline node can be nearer and name a terminus the line does not reach.
    -- And one boarded at a railway station alights at one where the decoder knew
    -- no line for it: the town's own station under Den Haag Centraal is nearer.
    let preferEnd := (start.map (·.subtype)).filter fun t => t == "subway" || (t == "rail" && ride.wayName.isNone)
    let bestEnd := pickBestStation endStations preferEnd
    match start, bestEnd with
    | some start, some bestEnd =>
      -- Same station at both ends: probably hanging around one station rather
      -- than riding. Skip the annotation — and do not even fetch lines for it.
      -- So where he waited for the ride at the station it ends at: the last fix
      -- before a wait in the dark is of a station passed long before.
      if start.name == bestEnd.name || (waitedAt segments i).any (sameStationName bestEnd.name) then return none
      else do
        let pairs := pairsOf (alightCandidates startStations start) (alightCandidates endStations bestEnd)
        -- A service of the mirror's that calls at both decides: King's Cross and St Pancras
        -- stand side by side, and the Eurostar knows one.
        let ofKind := fun (s : NearbyStation) (r : RailStopRelation) => (ofRailway s).all (· == (r.routeType == "train"))
        let (start, bestEnd) := (pairs.find? fun (b, a) =>
          oneService b.name a.name (railStops.filter fun r => ofKind b r && ofKind a r)).getD (start, bestEnd)
        let startStation := start.name
        let endCandidates := alightCandidates endStations bestEnd
        let base := s!"{startStation} → {bestEnd.name}"
        let startCanon := canonicalLines (← fetchLines env at_.lat at_.lon)
        let endCanon := canonicalLines (← fetchLines env after.lat after.lon)
        let inter := intersect startCanon endCanon
        if h1 : inter.size = 1 then
          have h0 : 0 < inter.size := by omega
          return some s!"{base} · {inter[0]}"
        else if inter.size > 1 then
          return some (← suffixFor env base inter points slowBefore.ts after.ts
            startStation bestEnd.name railStops)
        else do
          -- The endpoints yielded nothing: a lookup point can be off-corridor
          -- (a street reacquire, a stay centroid), which loses the line and so
          -- the route-cache key. Retry at the resolved stations' own nodes.
          -- Only when empty: an ambiguous primary must not collapse to a
          -- confident singleton from the less trustworthy node lookup. The
          -- boarding side keeps the single-node retry, being anchored where the
          -- rider stood; the alight is a bare lookup at the street reacquire.
          let startRetry ← match stationCoord (some start) with
            | some (la, lo) => canonicalLines <$> fetchLines env la lo
            | none => pure startCanon
          -- With no line in common two stations of two kinds are no ride.
          let bare := if oneKind start bestEnd then base else
            ((pairs.find? fun (b, a) => oneKind b a).map fun (b, a) => s!"{b.name} → {a.name}").getD ""
          let label ← sweepAlight env startRetry endCanon startStation points
            slowBefore.ts after.ts railStops bare endCandidates.toList
          return if label == "" then none else some label
    | _, _ => return none
  | _, _ => return none

/-! ## Entry points -/

/-- A label beside the line the decoder rode: its pair only where that line calls
at both. The fixes either side of a dark ride can lie beyond another one, and name
a station this line never sees ("Victoria → Wembley Park" on the Metropolitan). -/
def onTheLine (line? : Option String) (label : String) (railStops : Array RailStopRelation) : String :=
  match line?.filter (· != ""), parseRailWayName (some label) with
  | some line, some t =>
    if (intermediateStopCount line t.board t.alight railStops).isSome
    then s!"{t.board} → {t.alight} · {line}" else line
  | _, _ => label

/-- Label each train segment that carries no route (`board → alight`), and touch
    nothing else. With the reads it made, in order. -/
def labelUnnamedTrainsTraced (env : Env) (segments : Array Seg) (points : Array Fix)
    (railStops : Array RailStopRelation := #[]) : Array Seg × Array Read :=
  let act : TraceM (Array Seg) := do
    let mut out := segments
    for h : i in [0:segments.size] do
      let s := segments[i]
      if s.mode == "train" && !(s.wayName.getD "").contains '→' then
        if let some lbl ← resolveRideLabel env segments i points railStops then
          out := out.set! i { s with wayName := some (onTheLine s.wayName lbl railStops) }
    return out
  act.run #[]

/-- `labelUnnamedTrainsTraced` without the reads. -/
def labelUnnamedTrains (env : Env) (segments : Array Seg) (points : Array Fix)
    (railStops : Array RailStopRelation := #[]) : Array Seg :=
  (labelUnnamedTrainsTraced env segments points railStops).1

/-! ## Guards

The reference scenarios for the pass, on the segments `labelUnnamedTrains`
takes as they stand: each unrouted train segment is a run of its own, so only
the label and the read set are compared. The lookups replay tables of the
reference stub's answers; a query outside them comes back empty and reads as a
divergence. -/

private def STATION_TABLE : Array (Float × Float × Array NearbyStation) := #[
    (51.5, (-38.1), #[⟨"Ayton", "subway", 0.0, some 51.5, some (-38.1)⟩, ⟨"Ayton Platform 1", "stop_position", 11.119492664825003, some 51.5001, some (-38.1)⟩]),
    (51.54, (-38.1), #[⟨"Ceeford", "subway", 0.0, some 51.54, some (-38.1)⟩, ⟨"Ceeford Main", "rail", 282.1688536506832, some 51.5405, some (-38.096)⟩]),
    (51.515, (-38.1), #[]),
    (51.5135, (-38.1), #[]),
    (51.56, (-38.1), #[⟨"Deeham", "subway", 0.0, some 51.56, some (-38.1)⟩]),
    (51.5404, (-38.0975), #[⟨"Ceeford", "subway", 178.52780583849142, some 51.54, some (-38.1)⟩, ⟨"Ceeford Main", "rail", 104.3327580939171, some 51.5405, some (-38.096)⟩]),
    (51.5395, (-38.1), #[⟨"Ceeford", "subway", 55.59746332254485, some 51.54, some (-38.1)⟩, ⟨"Ceeford Main", "rail", 298.1498558465431, some 51.5405, some (-38.096)⟩]),
    (51.52, (-38.1), #[⟨"Beeston", "subway", 0.0, some 51.52, some (-38.1)⟩]),
    (51.500349, (-38.1), #[⟨"Ayton", "subway", 38.80702939894352, some 51.5, some (-38.1)⟩, ⟨"Ayton Platform 1", "stop_position", 27.68753673411851, some 51.5001, some (-38.1)⟩]),
    (51.57, (-38.1), #[⟨"Effton", "subway", 0.0, some 51.57, some (-38.1)⟩]),
    (51.5, (-38.12), #[⟨"Zedton", "rail", 173.0511733818029, some 51.5, some (-38.1225)⟩, ⟨"Beeston", "rail", 207.6614080537232, some 51.5, some (-38.117)⟩, ⟨"Haldon", "rail", 242.27164272322293, some 51.5, some (-38.1165)⟩]),
    (51.52, (-38.13), #[⟨"Gee Platform 1", "stop_position", 0.0, some 51.52, some (-38.13)⟩, ⟨"Gee Platform 2", "stop_position", 22.238985328859922, some 51.5202, some (-38.13)⟩])]

private def LINE_TABLE : Array (Float × Float × Array String) := #[
    (51.5, (-38.1), #["Alpha Line", "Beta Line"]),
    (51.54, (-38.1), #["Alpha Line", "Gamma Line"]),
    (51.56, (-38.1), #["Alpha Line", "Beta Line", "Gamma Line"]),
    (51.505, (-38.1), #["Alpha Line", "Beta Line"]),
    (51.53, (-38.1), #["Alpha Line"]),
    (51.555, (-38.1), #["Alpha Line", "Gamma Line"]),
    (51.541, (-38.1), #["Alpha Line", "Gamma Line"]),
    (51.543, (-38.1), #["Alpha Line", "Gamma Line"]),
    (51.545, (-38.1), #["Alpha Line", "Gamma Line"]),
    (51.547, (-38.1), #["Alpha Line", "Gamma Line"]),
    (51.55, (-38.1), #["Alpha Line", "Gamma Line"]),
    (51.552, (-38.1), #["Alpha Line", "Gamma Line"]),
    (51.554, (-38.1), #["Alpha Line", "Gamma Line"]),
    (51.556, (-38.1), #["Alpha Line", "Gamma Line"]),
    (51.558, (-38.1), #["Alpha Line", "Beta Line", "Gamma Line"]),
    (51.559, (-38.1), #["Alpha Line", "Beta Line", "Gamma Line"]),
    (51.5595, (-38.1), #["Alpha Line", "Beta Line", "Gamma Line"]),
    (51.5598, (-38.1), #["Alpha Line", "Beta Line", "Gamma Line"]),
    (51.5599, (-38.1), #["Alpha Line", "Beta Line", "Gamma Line"]),
    (51.5404, (-38.0975), #["Delta Line"]),
    (51.5405, (-38.096), #["Delta Line"]),
    (51.5395, (-38.1), #["Alpha Line", "Gamma Line"]),
    (51.52, (-38.1), #["Alpha Line", "Beta Line"]),
    (51.500349, (-38.1), #["Alpha Line", "Beta Line"]),
    (51.57, (-38.1), #["Alpha Line Northbound"]),
    (51.53, (-38.2), #["Epsilon Line"]),
    (51.54, (-38.088), #["Beta Line"]),
    (51.5, (-38.12), #[]),
    (51.5, (-38.1225), #["Zeta Line"]),
    (51.5, (-38.1165), #["Alpha Line", "Beta Line"]),
    (51.515, (-38.1), #["Alpha Line", "Beta Line"]),
    (51.52, (-38.13), #[])]

private def lookIn {α : Type} (table : Array (Float × Float × Array α))
    (lat lon : Float) : Array α :=
  match table.find? (fun e => e.1 == lat && e.2.1 == lon) with
  | some e => e.2.2
  | none => #[]

private def ENV : Env :=
  { stationsLookup := lookIn STATION_TABLE, linesLookup := lookIn LINE_TABLE }

private def RAIL_STOPS : Array RailStopRelation := #[
    { stops := #[⟨some "Ayton", 51.5, (-38.1), 0⟩, ⟨some "Beeston", 51.52, (-38.1), 1⟩, ⟨some "Ceeford", 51.54, (-38.1), 2⟩, ⟨some "Ceedee", 51.55, (-38.1), 3⟩, ⟨some "Deeham", 51.56, (-38.1), 4⟩], lineRef := none, lineName := some "Alpha Line", osmRelationId := 1, routeType := "subway" },
    { stops := #[⟨some "Ceeford", 51.54, (-38.1), 0⟩, ⟨some "Deeham", 51.56, (-38.1), 1⟩], lineRef := none, lineName := some "Gamma Line", osmRelationId := 3, routeType := "subway" }]

-- The decoder's line keeps its own stations, and drops a pair it does not call at.
#guard onTheLine (some "Alpha Line") "Ayton → Ceeford" RAIL_STOPS == "Ayton → Ceeford · Alpha Line"
#guard onTheLine (some "Alpha Line") "Ayton → Ceeford · Beta Line" RAIL_STOPS == "Ayton → Ceeford · Alpha Line"
#guard onTheLine (some "Alpha Line") "Elsewhere → Ceeford" RAIL_STOPS == "Alpha Line"
#guard onTheLine none "Elsewhere → Ceeford" RAIL_STOPS == "Elsewhere → Ceeford"

/-- Each output segment's window and label. -/
private def labelsOf (segs : Array Seg) (fixes : Array Fix)
    (stops : Array RailStopRelation := #[]) : Array (Int × Int × String) :=
  (labelUnnamedTrains ENV segs fixes stops).map fun s => (s.startTs, s.endTs, s.wayName.getD "")

/-- The ordered reads. Neither lookup is memoised, so this is observable
behaviour and not an implementation detail. -/
private def traceOf (segs : Array Seg) (fixes : Array Fix)
    (stops : Array RailStopRelation := #[]) : Array Read :=
  (labelUnnamedTrainsTraced ENV segs fixes stops).2

private def segsS1 : Array Seg := #[
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS1 : Array Fix := #[⟨1000, 51.5, (-38.1), 2.0⟩, ⟨1060, 51.5, (-38.1), 2.0⟩, ⟨1120, 51.505, (-38.1), 45.0⟩, ⟨1180, 51.515, (-38.1), 50.0⟩, ⟨1240, 51.53, (-38.1), 50.0⟩, ⟨1300, 51.5395, (-38.1), 20.0⟩, ⟨1360, 51.54, (-38.1), 2.0⟩, ⟨1420, 51.54, (-38.1), 2.0⟩]
#guard labelsOf segsS1 fixesS1 == #[(1100, 1300, "Ayton → Ceeford · Alpha Line")]
#guard traceOf segsS1 fixesS1 == #[.stations 51.5 (-38.1), .stations 51.54 (-38.1), .lines 51.5 (-38.1), .lines 51.54 (-38.1)]

-- Not rail-like at all — no run, no lookup, segment passes through
-- byte-identical.
private def segsS2 : Array Seg := #[
  { startTs := 1100, endTs := 1300, mode := "walking", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 4.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS2 : Array Fix := #[⟨1000, 51.5, (-38.1), 2.0⟩, ⟨1060, 51.5, (-38.1), 2.0⟩, ⟨1120, 51.505, (-38.1), 45.0⟩, ⟨1180, 51.515, (-38.1), 50.0⟩, ⟨1240, 51.53, (-38.1), 50.0⟩, ⟨1300, 51.5395, (-38.1), 20.0⟩, ⟨1360, 51.54, (-38.1), 2.0⟩, ⟨1420, 51.54, (-38.1), 2.0⟩]
#guard labelsOf segsS2 fixesS2 == #[(1100, 1300, "")]
#guard traceOf segsS2 fixesS2 == #[]

-- Board and alight resolve to the same station: no label, and the line
-- lookups are never made.
private def segsS16 : Array Seg := #[
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS16 : Array Fix := #[⟨1000, 51.5, (-38.1), 2.0⟩, ⟨1120, 51.5005, (-38.1), 45.0⟩, ⟨1360, 51.5, (-38.1), 2.0⟩]
#guard labelsOf segsS16 fixesS16 == #[(1100, 1300, "")]
#guard traceOf segsS16 fixesS16 == #[.stations 51.5 (-38.1), .stations 51.5 (-38.1)]

-- The walk-back stops at a non-walking, non-stationary mode: a preceding
-- driving segment is not walked through, so the previous journey's
-- destination is not claimed as this boarding.
private def segsS19 : Array Seg := #[
  { startTs := 800, endTs := 900, mode := "stationary", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 0.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 },
  { startTs := 900, endTs := 1090, mode := "driving", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 30.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 },
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS19 : Array Fix := #[⟨850, 51.5, (-38.1), 1.0⟩, ⟨1090, 51.5135, (-38.1), 2.0⟩, ⟨1180, 51.53, (-38.1), 50.0⟩, ⟨1360, 51.54, (-38.1), 2.0⟩]
#guard labelsOf segsS19 fixesS19 == #[(800, 900, ""), (900, 1090, ""), (1100, 1300, "")]
#guard traceOf segsS19 fixesS19 == #[.stations 51.5135 (-38.1), .stations 51.54 (-38.1)]

-- Ambiguous endpoints resolved by the track: both lines serve Ayton and
-- Deeham, and the mid-ride fix on the meridian names only Alpha.
private def segsS20 : Array Seg := #[
  { startTs := 1100, endTs := 1500, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS20 : Array Fix := #[⟨1000, 51.5, (-38.1), 2.0⟩, ⟨1120, 51.505, (-38.1), 45.0⟩, ⟨1240, 51.53, (-38.1), 50.0⟩, ⟨1400, 51.555, (-38.1), 20.0⟩, ⟨1560, 51.56, (-38.1), 2.0⟩]
#guard labelsOf segsS20 fixesS20 == #[(1100, 1500, "Ayton → Deeham · Alpha Line")]
#guard traceOf segsS20 fixesS20 == #[.stations 51.5 (-38.1), .stations 51.56 (-38.1), .lines 51.5 (-38.1), .lines 51.56 (-38.1), .lines 51.505 (-38.1), .lines 51.53 (-38.1), .lines 51.555 (-38.1)]

-- Alpha and Gamma share the Ceeford→Deeham track completely, so every
-- mid-ride fix names both and the vote is a tie by construction. With no stop
-- data the honest answer is the bare pair.
private def segsS21 : Array Seg := #[
  { startTs := 1020, endTs := 1290, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS21 : Array Fix := #[⟨1000, 51.54, (-38.1), 2.0⟩, ⟨1020, 51.541, (-38.1), 40.0⟩, ⟨1040, 51.543, (-38.1), 40.0⟩, ⟨1060, 51.545, (-38.1), 40.0⟩, ⟨1080, 51.547, (-38.1), 40.0⟩, ⟨1100, 51.55, (-38.1), 3.0⟩, ⟨1120, 51.55, (-38.1), 3.0⟩, ⟨1140, 51.552, (-38.1), 40.0⟩, ⟨1160, 51.554, (-38.1), 40.0⟩, ⟨1180, 51.556, (-38.1), 40.0⟩, ⟨1200, 51.558, (-38.1), 40.0⟩, ⟨1220, 51.559, (-38.1), 40.0⟩, ⟨1240, 51.5595, (-38.1), 40.0⟩, ⟨1260, 51.5598, (-38.1), 40.0⟩, ⟨1280, 51.5599, (-38.1), 40.0⟩, ⟨1300, 51.56, (-38.1), 2.0⟩]
#guard labelsOf segsS21 fixesS21 == #[(1020, 1290, "Ceeford → Deeham")]
#guard traceOf segsS21 fixesS21 == #[.stations 51.54 (-38.1), .stations 51.56 (-38.1), .lines 51.54 (-38.1), .lines 51.56 (-38.1), .lines 51.541 (-38.1), .lines 51.543 (-38.1), .lines 51.545 (-38.1), .lines 51.547 (-38.1), .lines 51.55 (-38.1), .lines 51.55 (-38.1), .lines 51.552 (-38.1), .lines 51.554 (-38.1), .lines 51.556 (-38.1), .lines 51.558 (-38.1), .lines 51.559 (-38.1), .lines 51.5595 (-38.1), .lines 51.5598 (-38.1), .lines 51.5599 (-38.1)]

-- …and with the stop lists in hand the tie the track could not break is
-- broken by which line calls at Ceedee: one observed dwell inside the running
-- span, and only Alpha's pattern allows exactly one.
private def segsS22 : Array Seg := #[
  { startTs := 1020, endTs := 1290, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS22 : Array Fix := #[⟨1000, 51.54, (-38.1), 2.0⟩, ⟨1020, 51.541, (-38.1), 40.0⟩, ⟨1040, 51.543, (-38.1), 40.0⟩, ⟨1060, 51.545, (-38.1), 40.0⟩, ⟨1080, 51.547, (-38.1), 40.0⟩, ⟨1100, 51.55, (-38.1), 3.0⟩, ⟨1120, 51.55, (-38.1), 3.0⟩, ⟨1140, 51.552, (-38.1), 40.0⟩, ⟨1160, 51.554, (-38.1), 40.0⟩, ⟨1180, 51.556, (-38.1), 40.0⟩, ⟨1200, 51.558, (-38.1), 40.0⟩, ⟨1220, 51.559, (-38.1), 40.0⟩, ⟨1240, 51.5595, (-38.1), 40.0⟩, ⟨1260, 51.5598, (-38.1), 40.0⟩, ⟨1280, 51.5599, (-38.1), 40.0⟩, ⟨1300, 51.56, (-38.1), 2.0⟩]
#guard labelsOf segsS22 fixesS22 RAIL_STOPS == #[(1020, 1290, "Ceeford → Deeham · Alpha Line")]
#guard traceOf segsS22 fixesS22 RAIL_STOPS == #[.stations 51.54 (-38.1), .stations 51.56 (-38.1), .lines 51.54 (-38.1), .lines 51.56 (-38.1), .lines 51.541 (-38.1), .lines 51.543 (-38.1), .lines 51.545 (-38.1), .lines 51.547 (-38.1), .lines 51.55 (-38.1), .lines 51.55 (-38.1), .lines 51.552 (-38.1), .lines 51.554 (-38.1), .lines 51.556 (-38.1), .lines 51.558 (-38.1), .lines 51.559 (-38.1), .lines 51.5595 (-38.1), .lines 51.5598 (-38.1), .lines 51.5599 (-38.1)]

-- The alight reacquire lands nearer a mainline node on a
-- corridor Ayton never touches. The primary intersection empties and the
-- realisable-alight sweep walks past it to the node a line can reach.
private def segsS23 : Array Seg := #[
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS23 : Array Fix := #[⟨1000, 51.5, (-38.1), 2.0⟩, ⟨1060, 51.5, (-38.1), 2.0⟩, ⟨1120, 51.505, (-38.1), 45.0⟩, ⟨1180, 51.515, (-38.1), 50.0⟩, ⟨1240, 51.53, (-38.1), 50.0⟩, ⟨1300, 51.5395, (-38.1), 20.0⟩, ⟨1360, 51.5404, (-38.0975), 2.0⟩, ⟨1420, 51.5404, (-38.0975), 2.0⟩]
#guard labelsOf segsS23 fixesS23 == #[(1100, 1300, "Ayton → Ceeford · Alpha Line")]
-- Boarded at a tube node, the alight prefers one: the sweep still runs (the
-- reacquire fix is off-corridor) but tries Ceeford first and never asks about
-- the mainline node.
#guard traceOf segsS23 fixesS23 == #[.stations 51.5 (-38.1), .stations 51.5404 (-38.0975), .lines 51.5 (-38.1), .lines 51.5404 (-38.0975), .lines 51.5 (-38.1), .lines 51.54 (-38.1)]

-- A run with no fix at or before its start resolves nothing — no boarding
-- fix, no label, and the segment still collapses to train.
private def segsS24 : Array Seg := #[
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS24 : Array Fix := #[⟨1360, 51.54, (-38.1), 2.0⟩, ⟨1420, 51.54, (-38.1), 2.0⟩]
#guard labelsOf segsS24 fixesS24 == #[(1100, 1300, "")]
#guard traceOf segsS24 fixesS24 == #[]

-- Two runs in one day, each labelled independently, with an ordinary walk
-- between them left untouched.
private def segsS27 : Array Seg := #[
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 },
  { startTs := 1300, endTs := 2000, mode := "walking", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 4.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 },
  { startTs := 2100, endTs := 2300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS27 : Array Fix := #[⟨1000, 51.5, (-38.1), 2.0⟩, ⟨1060, 51.5, (-38.1), 2.0⟩, ⟨1120, 51.505, (-38.1), 45.0⟩, ⟨1180, 51.515, (-38.1), 50.0⟩, ⟨1240, 51.53, (-38.1), 50.0⟩, ⟨1300, 51.5395, (-38.1), 20.0⟩, ⟨1360, 51.54, (-38.1), 2.0⟩, ⟨1420, 51.54, (-38.1), 2.0⟩, ⟨2000, 51.54, (-38.1), 2.0⟩, ⟨2120, 51.545, (-38.1), 45.0⟩, ⟨2240, 51.55, (-38.1), 50.0⟩, ⟨2360, 51.56, (-38.1), 2.0⟩]
#guard labelsOf segsS27 fixesS27 == #[(1100, 1300, "Ayton → Ceeford · Alpha Line"), (1300, 2000, ""), (2100, 2300, "Ceeford → Deeham")]
-- Reads compare as a set: the order across runs differs from the reference's.
#guard ((traceOf segsS27 fixesS27).map reprStr).qsort (· < ·) == (((#[.stations 51.5 (-38.1), .stations 51.54 (-38.1), .stations 51.54 (-38.1), .stations 51.56 (-38.1), .lines 51.5 (-38.1), .lines 51.54 (-38.1), .lines 51.54 (-38.1), .lines 51.56 (-38.1), .lines 51.545 (-38.1), .lines 51.55 (-38.1)] : Array Read).map reprStr).qsort (· < ·))

-- A train's fix before the ride's start: the platform before it, at Beeston,
-- is where he boarded.
private def segsS32 : Array Seg := #[
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS32 : Array Fix := #[⟨300, 51.52, (-38.1), 1.0⟩, ⟨360, 51.52, (-38.1), 1.0⟩, ⟨420, 51.52, (-38.1), 40.0⟩, ⟨1080, 51.5, (-38.1), 2.0⟩, ⟨1180, 51.53, (-38.1), 50.0⟩, ⟨1360, 51.54, (-38.1), 2.0⟩]
#guard labelsOf segsS32 fixesS32 == #[(1100, 1300, "Beeston → Ceeford · Alpha Line")]
#guard traceOf segsS32 fixesS32 == #[.stations 51.52 (-38.1), .stations 51.54 (-38.1), .lines 51.52 (-38.1), .lines 51.54 (-38.1)]

-- A directional relation name at one endpoint: 'Alpha Line Northbound' and
-- 'Alpha Line' are one physical line, and a raw string intersection of the
-- two is empty.
private def segsS45 : Array Seg := #[
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS45 : Array Fix := #[⟨1000, 51.57, (-38.1), 2.0⟩, ⟨1120, 51.565, (-38.1), 45.0⟩, ⟨1240, 51.55, (-38.1), 50.0⟩, ⟨1360, 51.54, (-38.1), 2.0⟩, ⟨1420, 51.54, (-38.1), 2.0⟩]
#guard labelsOf segsS45 fixesS45 == #[(1100, 1300, "Effton → Ceeford · Alpha Line")]
#guard traceOf segsS45 fixesS45 == #[.stations 51.57 (-38.1), .stations 51.54 (-38.1), .lines 51.57 (-38.1), .lines 51.54 (-38.1)]

-- A mid-ride fix naming none of the candidates — off-corridor, or outside the
-- mirror's coverage. It must not vote, and it must not be read as evidence
-- against either.
private def segsS46 : Array Seg := #[
  { startTs := 1100, endTs := 1500, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS46 : Array Fix := #[⟨1000, 51.5, (-38.1), 2.0⟩, ⟨1120, 51.505, (-38.1), 45.0⟩, ⟨1200, 51.53, (-38.2), 50.0⟩, ⟨1240, 51.53, (-38.1), 50.0⟩, ⟨1400, 51.555, (-38.1), 20.0⟩, ⟨1560, 51.56, (-38.1), 2.0⟩]
#guard labelsOf segsS46 fixesS46 == #[(1100, 1500, "Ayton → Deeham · Alpha Line")]
#guard traceOf segsS46 fixesS46 == #[.stations 51.5 (-38.1), .stations 51.56 (-38.1), .lines 51.5 (-38.1), .lines 51.56 (-38.1), .lines 51.505 (-38.1), .lines 51.53 (-38.2), .lines 51.53 (-38.1), .lines 51.555 (-38.1)]

-- The track backing more than one candidate: one mid fix names only Alpha,
-- another only Beta. Both have votes, nothing is a clean winner, and a
-- guessed line is worse than none.
private def segsS47 : Array Seg := #[
  { startTs := 1100, endTs := 1500, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS47 : Array Fix := #[⟨1000, 51.5, (-38.1), 2.0⟩, ⟨1120, 51.505, (-38.1), 45.0⟩, ⟨1200, 51.53, (-38.1), 50.0⟩, ⟨1300, 51.54, (-38.088), 50.0⟩, ⟨1400, 51.555, (-38.1), 20.0⟩, ⟨1560, 51.56, (-38.1), 2.0⟩]
#guard labelsOf segsS47 fixesS47 == #[(1100, 1500, "Ayton → Deeham")]
#guard traceOf segsS47 fixesS47 == #[.stations 51.5 (-38.1), .stations 51.56 (-38.1), .lines 51.5 (-38.1), .lines 51.56 (-38.1), .lines 51.505 (-38.1), .lines 51.53 (-38.1), .lines 51.54 (-38.088), .lines 51.555 (-38.1)]

-- The boarding slow-fix arm is a speed test: a transit-speed fix after the
-- platform one would name wherever the train was passing.
private def segsS50 : Array Seg := #[
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS50 : Array Fix := #[⟨900, 51.5, (-38.1), 2.0⟩, ⟨1000, 51.5135, (-38.1), 20.0⟩, ⟨1180, 51.53, (-38.1), 50.0⟩, ⟨1360, 51.54, (-38.1), 2.0⟩]
#guard labelsOf segsS50 fixesS50 == #[(1100, 1300, "Ayton → Ceeford · Alpha Line")]
#guard traceOf segsS50 fixesS50 == #[.stations 51.5 (-38.1), .stations 51.54 (-38.1), .lines 51.5 (-38.1), .lines 51.54 (-38.1)]

-- The sweep skips a candidate carrying the boarding station's own name (no
-- 'Beeston → Beeston'). The one it settles on shares two lines with all fixes on
-- shared track, so the bare pair stands: a two-line retry does not take its first.
private def segsS51 : Array Seg := #[
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS51 : Array Fix := #[⟨1000, 51.52, (-38.1), 2.0⟩, ⟨1120, 51.515, (-38.1), 45.0⟩, ⟨1240, 51.505, (-38.1), 50.0⟩, ⟨1360, 51.5, (-38.12), 2.0⟩, ⟨1420, 51.5, (-38.12), 2.0⟩]
#guard labelsOf segsS51 fixesS51 == #[(1100, 1300, "Beeston → Haldon")]
#guard traceOf segsS51 fixesS51 == #[.stations 51.52 (-38.1), .stations 51.5 (-38.12), .lines 51.52 (-38.1), .lines 51.5 (-38.12), .lines 51.52 (-38.1), .lines 51.5 (-38.1225), .lines 51.5 (-38.1165), .lines 51.515 (-38.1), .lines 51.505 (-38.1)]

-- An alight site of only platforms: every candidate is tier 2, so the sweep's
-- list is just its `#[chosen]` seed.
private def segsS52 : Array Seg := #[
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS52 : Array Fix := #[⟨1000, 51.5, (-38.1), 2.0⟩, ⟨1120, 51.505, (-38.1), 45.0⟩, ⟨1240, 51.51, (-38.1), 50.0⟩, ⟨1360, 51.52, (-38.13), 2.0⟩, ⟨1420, 51.52, (-38.13), 2.0⟩]
#guard labelsOf segsS52 fixesS52 == #[(1100, 1300, "Ayton → Gee Platform 1")]
#guard traceOf segsS52 fixesS52 == #[.stations 51.5 (-38.1), .stations 51.52 (-38.13), .lines 51.5 (-38.1), .lines 51.52 (-38.13), .lines 51.5 (-38.1), .lines 51.52 (-38.13)]

-- No station at the last slow fix: the one the stay before the walk is at.
private def segsS53 : Array Seg := #[
  { startTs := 400, endTs := 600, mode := "stationary", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 0.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 },
  { startTs := 600, endTs := 1090, mode := "walking", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 4.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 },
  { startTs := 1100, endTs := 1300, mode := "train", refinedMode := none, refinedReason := none, refinedKinds := #[], wayName := none, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }]
private def fixesS53 : Array Fix := #[⟨450, 51.5, (-38.1), 1.0⟩, ⟨590, 51.5, (-38.1), 1.0⟩, ⟨1095, 51.515, (-38.1), 2.0⟩, ⟨1180, 51.53, (-38.1), 50.0⟩, ⟨1360, 51.54, (-38.1), 2.0⟩]
#guard labelsOf segsS53 fixesS53 == #[(400, 600, ""), (600, 1090, ""), (1100, 1300, "Ayton → Ceeford · Alpha Line")]
#guard traceOf segsS53 fixesS53 == #[.stations 51.515 (-38.1), .stations 51.5 (-38.1), .stations 51.54 (-38.1), .lines 51.5 (-38.1), .lines 51.54 (-38.1)]

-- Two rides with a change between, each named from the fixes on its own side of
-- the other: the first ends where he changed, the second begins there.
private def rideSeg (startTs endTs : Int) (mode : String := "train") : Seg :=
  { startTs, endTs, mode, confidence := 0.8, confidenceMargin := 2.0, avgSpeed := 40.0, maxSpeed := 60.0, linearity := 0.9, pointCount := 10 }
private def changed : Array Fix := #[⟨1080, 51.5, (-38.1), 2.0⟩, ⟨1180, 51.51, (-38.1), 45.0⟩, ⟨1290, 51.518, (-38.1), 40.0⟩, ⟨1320, 51.52, (-38.1), 2.0⟩, ⟨1380, 51.52, (-38.1), 1.0⟩, ⟨1420, 51.525, (-38.1), 40.0⟩, ⟨1500, 51.535, (-38.1), 50.0⟩, ⟨1660, 51.54, (-38.1), 2.0⟩, ⟨1720, 51.54, (-38.1), 2.0⟩]
#guard labelsOf #[rideSeg 1100 1300, rideSeg 1300 1400 "walking", rideSeg 1400 1600] changed
  == #[(1100, 1300, "Ayton → Beeston"), (1300, 1400, ""), (1400, 1600, "Beeston → Ceeford · Alpha Line")]

end Verified.Geo.RailRunAnnotate
