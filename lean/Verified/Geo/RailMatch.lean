import Verified.Geo.Match
import Verified.Geo.RailSnap
import Verified.Geo.WalkMatchAdapt
import Verified.FloatConst

/-!
# `RailMatch` — one train ride matched on the rail network

The road matcher (`Match.qMatchTrajectory`) over train-carrying ways, one ride's
fixes in time order. Where `RailSnap` routes a weighted shortest path between
two named stations, this weighs each fix's distance to the track against the
route between fixes (the Viterbi's likelihood), and across a gap it keeps only
routes the ride's own fastest step could cover in the time (`boundBySpeed`):
an hour without a fix on a TGV is the high-speed line, not a longer one.

A ride whose match crosses a hole in the network (a step no route joins, which
the road profile bridges by a chord) is refused here: a train's line is drawn
whole or not at all, and a chord in it would read as track.
-/

namespace Verified.Geo.RailMatch

open Verified.Geo (QPt QWay QMatchProfile ROAD_QPROFILE qMatchTrajectory)
open Verified.Geo.WalkMatchAdapt (toQ fromQ)
open Verified.Geo.RailSnap (RailWay isRailSubtype)

/-- The road profile with no way-switch prior: OSM cuts a line into a way per
bridge and switch, and maps each direction of a double track as its own way,
so changing way is not changing track. -/
def RAIL_QPROFILE : QMatchProfile :=
  { ROAD_QPROFILE with wayContinuityNats := 0, buildingCrossFactor := 1 }

/-- The train-carrying ways, in the matcher's grid. -/
def railWaysToQ (ways : Array RailWay) : Array QWay :=
  (ways.filter (fun w => isRailSubtype w.subtype)).map fun w =>
    { coords := w.coords.map fun p => toQ p.lat p.lon, name := w.name }

/-- One ride matched: its path as `(lat, lon, ts)`, or `none` (too few fixes,
no rails near them, or a hole the match would cross by a chord). -/
def matchRide (fixes : Array (Float × Float × Float)) (ways : Array RailWay) :
    Option (Array (Float × Float × Float)) :=
  let qWays := railWaysToQ ways
  if qWays.isEmpty then none
  else
    match qMatchTrajectory (fixes.map fun (la, lo, ts) => toQ la lo ts) qWays #[] RAIL_QPROFILE with
    | none => none
    | some r =>
      if !r.unbacked.isEmpty || r.path.size < 2 then none
      else some (r.path.map fun q => let p := fromQ q; (p.lat, p.lon, p.ts))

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

end Verified.Geo.RailMatch
