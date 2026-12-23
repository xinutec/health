import Verified.Geo.Match
import Verified.Geo.RailAbsorbers
import Verified.Geo.RailSnap
import Verified.Geo.Retrace
import Verified.Geo.WalkMatchAdapt
import Verified.FloatConst

/-!
# `RailMatch` — a route's rides matched on the rail network

The road matcher (`Match.qMatchTrajectory`) over train-carrying ways, one ride's
fixes in time order. Where `RailSnap` routes a weighted shortest path between
two named stations, this weighs each fix's distance to the track against the
route between fixes (the Viterbi's likelihood), and across a gap it keeps only
routes the ride's own fastest step could cover in the time (`boundBySpeed`):
an hour without a fix on a TGV is the high-speed line, not a longer one.

A ride whose match crosses a hole in the network (a step no route joins, which
the road profile bridges by a chord) is refused here: a train's line is drawn
whole or not at all, and a chord in it would read as track.

A car may turn round, so the road profile keeps an out-and-back; a train between
two stations does not, so here it is taken out (`Retrace.unwind`). A ride that
reverses at a terminus on its way loses the platform track it runs both ways.

One track is kept per route and drawn for every ride on it, so it comes from the
fullest ride the network carries whole (`matchRoute`): a stray fix by another
line, which no switch joins to the ride's own, costs that ride and not the route.
-/

namespace Verified.Geo.RailMatch

open Verified.Geo (QPt QWay QMatchProfile ROAD_QPROFILE qMatchTrajectory
  mkQCorridor buildQGraphFast mkQSegIndex qCandidatesForFixFast unwind)
open Verified.Geo.RailAbsorbers (parseRailWayName)
open Verified.Geo.WalkMatchAdapt (toQ fromQ)
open Verified.Geo.RailSnap (RailWay isRailSubtype)

/-- The road profile with no way-switch prior and no corridor penalty. OSM cuts
a line into a way per bridge and switch, and maps each direction of a double
track as its own way, so changing way is not changing track. A train's fixes
can be an hour apart, and the corridor would hold its route to the straight
chord between them; the step's route length against the fixes' distance, and
the ride's own top speed (`boundBySpeed`), already weigh a route.

A train changes track at a switch, where OSM's rails share a node, so no gap is
bridged: a double track's rails lie 3 m apart, and a bridge between them is a
switch that is not there. Then the ride's own track must be a candidate at every
fix, and the nearest few segments can all be other lines', so none is cut. -/
def RAIL_QPROFILE : QMatchProfile :=
  { ROAD_QPROFILE with wayContinuityNats := 0, buildingCrossFactor := 1, corridorMaxPenalty := 1
                       gapBridgeUm := 0, maxCandidatesPerFix := 1000000 }

/-- The train-carrying ways, in the matcher's grid. -/
def railWaysToQ (ways : Array RailWay) : Array QWay :=
  (ways.filter (fun w => isRailSubtype w.subtype)).map fun w =>
    { coords := w.coords.map fun p => toQ p.lat p.lon, name := w.name }

/-- Why `qMatchTrajectory` answers `none` for these fixes under the rail profile
(flat: no corridor grid): its early refusals, checked in its own order, else the chain itself (no run of routes joins the
fixes at the ride's speed, or the path is longer than the fixes allow). Read
only for the rail job's log. -/
def refusal (fixes : Array QPt) (ways : Array QWay) : String := Id.run do
  let P := RAIL_QPROFILE
  if fixes.size < P.minFixes then
    return s!"{fixes.size} fix(es); the match needs {P.minFixes}"
  let co := { mkQCorridor #[] P.corridorNearUm P.corridorFarUm P.corridorMaxPenalty with
    cmin := Verified.Geo.corridorCmin fixes }
  let graph := buildQGraphFast ways co none P.gapBridgeUm
  if graph.segments.size == 0 then return "no track in the fixes' corridor"
  let idx := mkQSegIndex graph P.radiusUm co.cmin
  let near := fixes.foldl (init := 0) fun n f =>
    if (qCandidatesForFixFast f graph idx P.radiusUm P.maxCandidatesPerFix).isEmpty then n else n + 1
  let far := fixes.size - near
  if far * P.maxRoadlessDen > fixes.size * P.maxRoadlessNum || near < P.minFixes then
    return s!"{far} of {fixes.size} fixes lie over {P.radiusUm / 1000000} m from any track"
  return s!"no run of routes joins the fixes at the ride's speed, or the path is over {P.maxLenNum}/{P.maxLenDen} of the fixes' length"

/-- One ride matched: its path as `(lat, lon, ts)`, or why not (too few fixes,
no rails near them, or a hole the match would cross by a chord). -/
def matchRideWhy (fixes : Array (Float × Float × Float)) (ways : Array RailWay) :
    Except String (Array (Float × Float × Float)) :=
  let qWays := railWaysToQ ways
  if qWays.isEmpty then .error "no train-carrying ways near the ride"
  else
    let q := fixes.map fun (la, lo, ts) => toQ la lo ts
    match qMatchTrajectory q qWays #[] RAIL_QPROFILE with
    | none => .error (refusal q qWays)
    | some r =>
      if !r.unbacked.isEmpty then
        let secs := r.unbacked.foldl (init := (0 : Int)) fun s (a, b) => s + (b - a)
        -- Which kind of hole: none left without the speed bound means a route
        -- exists but is longer than the ride's fastest step allows.
        let unbound := qMatchTrajectory q qWays #[] { RAIL_QPROFILE with boundBySpeed := false }
        let kind := match unbound with
          | some r2 => if r2.unbacked.isEmpty then "a route exists, longer than the ride's speed allows"
                       else s!"{r2.unbacked.size} with no route at any speed"
          | none => "no match at any speed"
        .error s!"{r.unbacked.size} step(s) cross a hole in the network ({secs} s; {kind})"
      else
        let path := unwind r.routeDetail.toList
        if path.length < 2 then .error "the matched path is a single point"
        else .ok (path.toArray.map fun q => let p := fromQ q; (p.lat, p.lon, p.ts))

/-- A route's track: the ride it was matched from, by its place among the
route's rides, with its path; and why each fuller ride was not. -/
structure RouteMatch where
  matched : Option (Nat × Array (Float × Float × Float))
  refused : List String

/-- The first of these rides that is matched whole. `refused`, newest first, is
why each before it was not. -/
def firstMatched (rides : Array (Array (Float × Float × Float))) (ways : Array RailWay) :
    List Nat → List String → RouteMatch
  | [], refused => ⟨none, refused.reverse⟩
  | i :: is, refused =>
    match matchRideWhy (rides.getD i #[]) ways with
    | .ok path => ⟨some (i, path), refused.reverse⟩
    | .error why => firstMatched rides ways is (s!"{(rides.getD i #[]).size} fixes: {why}" :: refused)

/-- The track kept under a route's label: its fullest ride matched whole. A
label that names no journey (the decoder's `unknown_rail`) is every ride of its
kind, so no one ride's track may be kept for it. -/
def matchRoute (label : String) (rides : Array (Array (Float × Float × Float)))
    (ways : Array RailWay) : RouteMatch :=
  if (parseRailWayName (some label)).isNone then ⟨none, ["the label names no journey"]⟩
  else
    let size := fun i => (rides.getD i #[]).size
    firstMatched rides ways ((List.range rides.size).mergeSort fun i j => size j ≤ size i) []

theorem firstMatched_sound (rides : Array (Array (Float × Float × Float))) (ways : Array RailWay)
    (is : List Nat) (refused : List String) {i : Nat} {path : Array (Float × Float × Float)}
    (h : (firstMatched rides ways is refused).matched = some (i, path)) :
    i ∈ is ∧ matchRideWhy (rides.getD i #[]) ways = .ok path := by
  induction is generalizing refused with
  | nil => simp [firstMatched] at h
  | cons j is ih =>
    unfold firstMatched at h
    split at h
    · rename_i p hp
      simp only [Option.some.injEq, Prod.mk.injEq] at h
      obtain ⟨rfl, rfl⟩ := h
      exact ⟨List.mem_cons_self, hp⟩
    · exact (ih _ h).imp_left (List.mem_cons_of_mem _)

/-- A route's track is one of its own rides', matched whole. -/
theorem matchRoute_sound (label : String) (rides : Array (Array (Float × Float × Float)))
    (ways : Array RailWay) {i : Nat} {path : Array (Float × Float × Float)}
    (h : (matchRoute label rides ways).matched = some (i, path)) :
    i < rides.size ∧ matchRideWhy (rides.getD i #[]) ways = .ok path := by
  unfold matchRoute at h
  split at h
  · simp at h
  · have := firstMatched_sound _ _ _ _ h
    simpa using this

/-- A label that names no journey gets no track. -/
theorem matchRoute_unnamed (label : String) (rides : Array (Array (Float × Float × Float)))
    (ways : Array RailWay) (h : parseRailWayName (some label) = none) :
    (matchRoute label rides ways).matched = none := by
  simp [matchRoute, h]

/-- `matchRideWhy` without the reason. -/
def matchRide (fixes : Array (Float × Float × Float)) (ways : Array RailWay) :
    Option (Array (Float × Float × Float)) :=
  (matchRideWhy fixes ways).toOption

/-! ## Specs -/

private def LINE_LAT0 : Float := 51.5
private def LINE_STEP : Float := 0.0009
private def LINE_LON : Float := -0.1

/-- A straight north–south line 2 km long at 51.5 N, as one way. -/
private def lineNS : RailWay :=
  { name := some "Main Line", subtype := some "rail"
  , coords := (Array.range 21).map fun i =>
      ⟨LINE_LAT0 + Verified.FloatConst.natToFloat i * LINE_STEP, LINE_LON⟩ }

/-- Fixes 20 m east of the line, 30 s apart. -/
private def ride : Array (Float × Float × Float) :=
  #[(51.5005, -0.0997, 0), (51.5050, -0.0997, 30), (51.5100, -0.0997, 60), (51.5150, -0.0997, 90)]

-- The ride is matched onto the line, whose longitude every vertex carries.
#guard (matchRide ride #[lineNS]).isSome
#guard ((matchRide ride #[lineNS]).getD #[]).all fun (_, lo, _) => (lo - (-0.1)).abs < 1e-6

-- A tram line is not a train's track: nothing to match.
#guard matchRide ride #[{ lineNS with subtype := some "tram" }] == none

-- No rails, no line.
#guard matchRide ride #[] == none

/-- A diagonal line about 80 km long, as one way, and three fixes on it ten
minutes apart (a fast train between two fixes in a tunnel or a dead phone). -/
private def DIAG_LA0 : Float := 51.5
private def DIAG_LO0 : Float := -0.1
private def DIAG_DLA : Float := 0.006
private def DIAG_DLO : Float := 0.009
private def diagonal : RailWay :=
  { name := some "Main Line", subtype := some "rail"
  , coords := (Array.range 101).map fun i =>
      ⟨DIAG_LA0 + Verified.FloatConst.natToFloat i * DIAG_DLA,
       DIAG_LO0 + Verified.FloatConst.natToFloat i * DIAG_DLO⟩ }
private def diagRide : Array (Float × Float × Float) :=
  #[(51.5, -0.1, 0), (51.8, 0.35, 600), (52.1, 0.8, 1200)]

-- Its chords would file more corridor cells than the road profile's budget…
#guard Verified.Geo.corridorEntries (diagRide.map fun (la, lo, ts) => toQ la lo ts)
  RAIL_QPROFILE.corridorFarUm > Verified.Geo.CORRIDOR_MAX_ENTRIES
-- …which the flat rail profile never files: the ride is matched on the line.
#guard (matchRide diagRide #[diagonal]).isSome

-- A refusal says why.
private def whyOf (e : Except String α) : String :=
  match e with
  | .error w => w
  | .ok _ => ""
/-- 1 km east of the line, in degrees of longitude at 51.5 N. -/
private def KM_EAST : Float := 0.0145
-- Fixes 1 km off the line: none within the match's reach of a track.
#guard whyOf (matchRideWhy (ride.map fun (la, _, ts) => (la, LINE_LON + KM_EAST, ts)) #[lineNS])
  == "4 of 4 fixes lie over 50 m from any track"
#guard whyOf (matchRideWhy ride #[]) == "no train-carrying ways near the ride"
#guard whyOf (matchRideWhy (ride.extract 0 2) #[lineNS]) == "2 fix(es); the match needs 3"
#guard whyOf (matchRideWhy ride #[lineNS]) == ""
#guard (matchRoute "A → B" #[ride] #[lineNS]).matched.isSome
#guard (matchRoute "unknown_rail" #[ride] #[lineNS]).refused == ["the label names no journey"]

/-- A line 900 m north, then 1 km east. -/
private def bend : RailWay :=
  { name := some "Main Line", subtype := some "rail"
  , coords := ((Array.range 11).map fun i =>
        ⟨LINE_LAT0 + Verified.FloatConst.natToFloat i * LINE_STEP, LINE_LON⟩) ++
      ((Array.range 11).map fun i =>
        ⟨LINE_LAT0 + 10 * LINE_STEP, LINE_LON + Verified.FloatConst.natToFloat i * (KM_EAST / 10)⟩) }
/-- Round the bend, a fix back before it, and on; its first step the fastest. -/
private def jitter : Array (Float × Float × Float) :=
  #[(51.5000, LINE_LON, 0), (51.5045, LINE_LON, 10), (51.5090, -0.0965, 40),
    (51.5068, LINE_LON, 70), (51.5090, -0.0870, 100)]
/-- Along `bend` neither coordinate ever falls. -/
private def onward (path : Array (Float × Float)) : Bool :=
  (Array.range (path.size - 1)).all fun i => path[i]!.1 ≤ path[i + 1]!.1 && path[i]!.2 ≤ path[i + 1]!.2
-- The matcher runs back to the third fix, and the track does not.
#guard !onward (((qMatchTrajectory (jitter.map fun (la, lo, ts) => toQ la lo ts) (railWaysToQ #[bend]) #[]
  RAIL_QPROFILE).map (·.path.map fun q => ((fromQ q).lat, (fromQ q).lon))).getD #[])
#guard (matchRide jitter #[bend]).isSome
#guard onward (((matchRide jitter #[bend]).getD #[]).map fun (la, lo, _) => (la, lo))

/-- `lineNS` again, `m` metres to its east. -/
private def eastOf (m : Float) (name : String := "Main Line") : RailWay :=
  { lineNS with name := some name, coords := lineNS.coords.map fun p => ⟨p.lat, p.lon + m * (KM_EAST / 1000)⟩ }
/-- Fixes in the middle of the line's 100 m steps, east of it by these metres. -/
private def beside (ms : Array Float) : Array (Float × Float × Float) :=
  ms.mapIdx fun i m => (LINE_LAT0 + (4 * Verified.FloatConst.natToFloat i + 0.5) * LINE_STEP,
    LINE_LON + m * (KM_EAST / 1000), 30 * Verified.FloatConst.natToFloat i)
private def lons (path : Array (Float × Float)) : List Float := (path.toList.map (·.2)).eraseDups
private def under (P : QMatchProfile) (fixes : Array (Float × Float × Float)) (ways : Array RailWay) :
    Array (Float × Float) :=
  (((qMatchTrajectory (fixes.map fun (la, lo, ts) => toQ la lo ts) (railWaysToQ ways) #[] P).filter
    (·.unbacked.isEmpty)).map (·.path.map fun q => ((fromQ q).lat, (fromQ q).lon))).getD #[]

-- A double track, 3 m apart and joined nowhere, the fixes now on its one side
-- and now on its other: the ride keeps to one track, where the road profile's
-- bridges have it change over.
private def double : Array RailWay := #[lineNS, eastOf 3]
#guard (lons (under RAIL_QPROFILE (beside #[-20, 23, -20, 23]) double)).length == 1
#guard (lons (under { RAIL_QPROFILE with gapBridgeUm := ROAD_QPROFILE.gapBridgeUm }
  (beside #[-20, 23, -20, 23]) double)).length == 2

-- Six double tracks: the five nearest a fix on one side and on the other have
-- none in common, and the ride is on one of the twelve.
private def fan : Array RailWay := (Array.range 12).map fun i => eastOf (3 * Verified.FloatConst.natToFloat i)
#guard (lons (under RAIL_QPROFILE (beside #[0, 33, 0, 33]) fan)).length == 1
#guard (under { RAIL_QPROFILE with maxCandidatesPerFix := ROAD_QPROFILE.maxCandidatesPerFix }
  (beside #[0, 33, 0, 33]) fan).isEmpty

-- The fullest ride has a fix by another line, which nothing joins to its own:
-- the route's track is the next ride's.
private def other : RailWay := eastOf 200 "Other Line"
private def stray : Array (Float × Float × Float) := beside #[0, 0, 200, 0, 0]
#guard whyOf (matchRideWhy stray #[lineNS, other])
  == "2 step(s) cross a hole in the network (60 s; 2 with no route at any speed)"
#guard ((matchRoute "A → B" #[stray, ride] #[lineNS, other]).matched.map (·.1)) == some 1
#guard (matchRoute "A → B" #[stray, ride] #[lineNS, other]).refused
  == ["5 fixes: 2 step(s) cross a hole in the network (60 s; 2 with no route at any speed)"]
#guard ((matchRoute "A → B" #[ride, beside #[0, 0, 0, 0, 0]] #[lineNS]).matched.map (·.1)) == some 1

-- The line broken for 400 m between the third and fourth fix: a hole no speed
-- closes.
private def GAP_FROM : Nat := 13
private def GAP_TO : Nat := 16
private def broken : Array RailWay :=
  #[{ lineNS with coords := lineNS.coords.extract 0 GAP_FROM },
    { lineNS with coords := lineNS.coords.extract GAP_TO lineNS.coords.size }]
#guard (whyOf (matchRideWhy ride broken)).endsWith "with no route at any speed)"

end Verified.Geo.RailMatch
